import ReplayKit
import CoreImage
import ImageIO
import UIKit
import UserNotifications

/// Расширение «трансляция экрана»: получает кадры всего экрана iPad, замечает новое задание и разбирает его.
///
/// Важно:
/// • ReplayKit присылает кадры только когда экран МЕНЯЕТСЯ. Поэтому каждый кадр запоминается сразу
///   (иначе последним мог остаться кадр «страница ещё грузится»), а решение «пора разбирать»
///   принимается по таймеру на последнем кадре.
/// • Пока открыто само приложение Foxford Scanner, экран не разбираем (там анимация — зря тратились бы лимиты ИИ).
/// • Если на экране нет задачи (видео, меню) — паузы растут, пока картинка заметно не сменится.
/// Память расширения ограничена (~50 МБ): держим только один последний кадр и его подпись 160×90.
final class SampleHandler: RPBroadcastSampleHandler {
    private let ci = CIContext(options: [.cacheIntermediates: false, .useSoftwareRenderer: false])
    private let W = 160, H = 90
    private var gate = ScanGate()                   // когда разбирать (логика проверена тестами)
    private var latestPx: CVPixelBuffer?            // последний обработанный кадр
    private var rawPx: CVPixelBuffer?               // самый свежий кадр от ReplayKit (ещё не обработан)
    private var rawSeq = 0, sigSeq = 0
    private var lastSig = Date.distantPast
    private var settings = Settings.load()
    private var solver: Solver?
    private var frames = 0
    private let q = DispatchQueue(label: "foxford.scan")
    private var timer: DispatchSourceTimer?
    private let link = LinkServer()
    private var startedAt = Date()
    private var statusText = ""
    private var recent: [Solved] = []
    private var log: [String] = []
    private var lastAlert = Date.distantPast
    private var offlineAlerted: [String: Date] = [:]
    private var accountsAt = Date.distantPast       // когда спрашивали остаток на аккаунтах

    /// Groq/Gemini/OpenRouter не отвечает — одно уведомление на сервис раз в 10 минут.
    private func offline(_ provider: String) {
        if let t = offlineAlerted[provider], Date().timeIntervalSince(t) < 600 { return }
        offlineAlerted[provider] = Date()
        note("\(provider) недоступен")
        guard !provider.contains("без ключа") else { return }
        let other = settings.keyless || !settings.openRouterKey.isEmpty || !settings.geminiKey.isEmpty
            || !settings.pollinationsKey.isEmpty || !settings.claudeKey.isEmpty || !settings.llm7Key.isEmpty
        alert("\(provider) не отвечает — включите VPN",
              other ? "Пока решаю через запасной ИИ, это медленнее." : "Без VPN ответа не будет. Или включите «ИИ без ключа» в настройках.",
              force: true)
    }

    // MARK: статус, журнал, уведомления

    private func say(_ text: String) {
        guard text != statusText else { return }
        statusText = text
        History.setStatus(text)
        note(text)
    }

    private func note(_ text: String) {
        let f = DateFormatter(); f.dateFormat = "HH:mm:ss"
        log.insert("\(f.string(from: Date()))  \(text)", at: 0)
        if log.count > 60 { log.removeLast() }
    }

    /// Короткое уведомление на iPad — видно, даже когда открыт Фоксфорд.
    private func alert(_ title: String, _ body: String, force: Bool = false) {
        guard settings.notify || force else { return }
        guard force || Date().timeIntervalSince(lastAlert) > 20 else { return }
        lastAlert = Date()
        let c = UNMutableNotificationContent()
        c.title = title
        c.body = body
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: UUID().uuidString, content: c, trigger: nil))
    }

    private func apply(_ s: Settings) {
        settings = s
        gate.settleSeconds = s.settleSeconds
        let sv = Solver(settings: s)
        sv.onNote = { [weak self] t in self?.q.async { self?.note(t) } }
        sv.progress = { [weak self] text in self?.q.async { self?.statusText = text; History.setStatus(text) } }
        sv.onOffline = { [weak self] name in self?.q.async { self?.offline(name) } }
        solver = sv
        accountsAt = Date()
        Task { await Solver.refreshAccounts(s, force: true) }
    }

    // MARK: жизненный цикл

    override func broadcastStarted(withSetupInfo setupInfo: [String: NSObject]?) {
        startedAt = Date()
        q.sync { apply(Settings.load()) }
        link.onSettings = { [weak self] s in
            self?.q.async {
                guard let self, s != self.settings else { return }
                self.apply(s)
                self.say(self.settings.hasSolver ? "Настройки получены — сканирую" : "Нет ни одного ИИ — включите «ИИ без ключа» или вставьте ключ")
            }
        }
        // приложение само сообщает, на весь ли экран оно открыто (fg=1) — только тогда сканирование ждёт
        link.onPoll = { [weak self] fg in
            self?.q.async {
                guard let self else { return }
                if fg { self.gate.appVisible(at: Date()) } else { self.gate.appHidden() }
            }
        }
        link.snapshot = { [weak self] in
            guard let self else { return LocalLink.Snapshot(status: "", history: [], hasSettings: false) }
            return self.q.sync { () -> LocalLink.Snapshot in
                LocalLink.Snapshot(status: self.statusText, history: self.recent, hasSettings: !self.settings.isEmpty,
                                   log: self.log, frames: self.frames, limits: Solver.limitRows(self.settings))
            }
        }
        link.start()

        let t = DispatchSource.makeTimerSource(queue: q)
        t.schedule(deadline: .now() + 1, repeating: 0.5)
        t.setEventHandler { [weak self] in self?.tick() }
        t.resume()
        timer = t

        q.async {
            self.say(self.settings.isEmpty ? "Жду настройки от приложения (до 15 с)…" : "Сканирую экран")
            self.alert("Foxford Scanner", "Сканирование включено — откройте задание в Фоксфорде", force: true)
        }
    }

    override func broadcastFinished() {
        timer?.cancel(); timer = nil
        link.stop()
        q.sync { latestPx = nil; rawPx = nil }
        History.setStatus("Сканирование остановлено")
    }

    override func processSampleBuffer(_ sb: CMSampleBuffer, with type: RPSampleBufferType) {
        guard type == .video, let px = CMSampleBufferGetImageBuffer(sb) else { return }
        q.async {
            self.rawPx = px                 // каждый кадр запоминаем, даже если обработаем позже
            self.rawSeq += 1
            if Date().timeIntervalSince(self.lastSig) > 0.4 { self.pump() }
        }
    }

    /// Обработать самый свежий кадр, если он ещё не обработан.
    private func pump() {
        guard rawSeq != sigSeq, let px = rawPx else { return }
        sigSeq = rawSeq
        lastSig = Date()
        autoreleasepool {
            frames += 1
            if frames == 1 { note("Первый кадр получен") }
            gate.frame(signature(CIImage(cvPixelBuffer: px)), at: Date())
            latestPx = px
        }
    }

    private func signature(_ img: CIImage) -> [UInt8] {
        let e = img.extent
        let small = img.transformed(by: CGAffineTransform(scaleX: CGFloat(W) / e.width, y: CGFloat(H) / e.height))
        var buf = [UInt8](repeating: 0, count: W * H)
        ci.render(small, toBitmap: &buf, rowBytes: W, bounds: CGRect(x: 0, y: 0, width: W, height: H),
                  format: .L8, colorSpace: nil)
        return buf
    }

    // MARK: решение «пора разбирать» — каждые 0,5 с

    private func tick() {
        pump()                                                         // кадр, пришедший между проверками
        let now = Date()
        if now.timeIntervalSince(accountsAt) > 300 {                   // остаток лимитов раз в 5 минут
            accountsAt = now
            let s = settings
            Task { await Solver.refreshAccounts(s) }
        }
        if settings.isEmpty && now.timeIntervalSince(startedAt) < 15 { return }
        guard settings.hasSolver else {
            if !statusText.hasPrefix("Нет ни одного ИИ") {
                say("Нет ни одного ИИ — включите «ИИ без ключа» или вставьте ключ в настройках")
                alert("Foxford Scanner", "Нет ключа ИИ — откройте приложение и нажмите «Сохранить»", force: true)
            }
            return
        }
        switch gate.decide(at: now) {
        case .appOnScreen:
            if !statusText.hasPrefix("Открыт Foxford Scanner") && !statusText.hasPrefix("Готово") {
                statusText = "Открыт Foxford Scanner — сканирую, когда перейдёте в Фоксфорд"
                History.setStatus(statusText)
            }
        case .timeout:
            say("ИИ не ответил вовремя — пробую ещё раз")
        case .solve:
            if let sig = gate.done, let px = latestPx { solve(px, sig: sig) } else { gate.finished(gate.done ?? [], .failed, at: now) }
        case .idle:
            if statusText.hasPrefix("Открыт Foxford Scanner") { say("Сканирую экран — жду задание") }
        }
    }

    private func solve(_ px: CVPixelBuffer, sig: [UInt8]) {
        var img = CIImage(cvPixelBuffer: px)
        let e = img.extent
        let k = min(1, 1280 / e.width)
        img = img.transformed(by: CGAffineTransform(scaleX: k, y: k))
        guard let solver,
              let cs = CGColorSpace(name: CGColorSpace.sRGB),
              let jpg = ci.jpegRepresentation(of: img, colorSpace: cs,
                                              options: [kCGImageDestinationLossyCompressionQuality as CIImageRepresentationOption: 0.8]) else {
            note("Не удалось подготовить кадр")
            gate.finished(sig, .failed, at: Date())
            return
        }
        say("Разбираю экран…")
        let b64 = jpg.base64EncodedString()
        let started = Date()
        let s = settings
        Task { [weak self] in
            var outcome = ScanGate.Outcome.failed
            do {
                let r = try await solver.run(jpegBase64: b64)
                if r.task && !r.answers.isEmpty {
                    outcome = .answered
                    let item = Solved(subject: r.subject, statement: String(r.statement.prefix(400)), answers: r.answers,
                                      seconds: Date().timeIntervalSince(started), checked: r.checked)
                    History.add(item)
                    self?.q.async {
                        guard let self else { return }
                        self.recent.insert(item, at: 0)
                        if self.recent.count > 30 { self.recent.removeLast() }
                        self.say("Готово за \(Int(Date().timeIntervalSince(started))) с — жду следующее задание")
                    }
                    await Notifier.send(r, settings: s)
                } else {
                    outcome = .noTask
                    self?.q.async { self?.say("На экране нет задачи — жду") }
                }
            } catch {
                let msg = error.localizedDescription
                self?.q.async {
                    self?.say("Ошибка ИИ: \(msg)")
                    self?.alert("Foxford Scanner — ошибка", msg)
                }
            }
            let o = outcome
            self?.q.async { self?.gate.finished(sig, o, at: Date()) }
        }
    }
}
