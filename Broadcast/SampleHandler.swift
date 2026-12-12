import ReplayKit
import CoreImage
import ImageIO
import UIKit
import UserNotifications

/// Расширение «трансляция экрана»: получает кадры всего экрана iPad, замечает новое задание и разбирает его.
///
/// Важно: ReplayKit присылает кадры только когда экран МЕНЯЕТСЯ. Если страница с заданием
/// загрузилась и стоит неподвижно, новых кадров нет — поэтому решение «пора разбирать»
/// принимается по таймеру, на последнем сохранённом кадре.
/// Память расширения ограничена (~50 МБ): держим только один последний кадр и его подпись 96×54.
final class SampleHandler: RPBroadcastSampleHandler {
    private let ci = CIContext(options: [.cacheIntermediates: false, .useSoftwareRenderer: false])
    private let W = 96, H = 54
    private var prev: [UInt8]?                      // подпись предыдущего кадра
    private var latestSig: [UInt8]?                 // подпись последнего кадра
    private var latestPx: CVPixelBuffer?            // последний кадр целиком (один)
    private var done: [UInt8]?                      // кадр, который уже разобран
    private var seen: [[UInt8]] = []                // разобранные задания
    private var changedAt = Date()                  // когда экран последний раз заметно менялся
    private var movingSince: Date?                  // с какого момента экран меняется без остановки
    private var lastFrame = Date.distantPast
    private var quietUntil = Date.distantPast
    private var busy = false
    private var busySince = Date.distantPast
    private var settings = Settings.load()
    private var solver: Solver?
    private var fails = 0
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

    /// Groq/OpenRouter не отвечает — одно уведомление на провайдера раз в 10 минут.
    private func offline(_ provider: String) {
        if let t = offlineAlerted[provider], Date().timeIntervalSince(t) < 600 { return }
        offlineAlerted[provider] = Date()
        note("\(provider) недоступен")
        guard provider != "GPT без ключа" else { return }
        let other = settings.keyless || !settings.openRouterKey.isEmpty
        alert("\(provider) не отвечает — включите VPN",
              other ? "Пока решаю через запасной ИИ, это медленнее." : "Без VPN ответа не будет. Или включите «GPT без ключа» в настройках.",
              force: true)
    }

    // MARK: статус, журнал, уведомления

    private func say(_ text: String) {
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
        solver = Solver(settings: s)
    }

    // MARK: жизненный цикл

    override func broadcastStarted(withSetupInfo setupInfo: [String: NSObject]?) {
        startedAt = Date()
        apply(Settings.load())
        link.onSettings = { [weak self] s in
            self?.q.async {
                guard let self, s != self.settings else { return }
                self.apply(s)
                self.say(self.settings.hasSolver ? "Настройки получены — сканирую" : "Нет ни одного ИИ — включите «GPT без ключа» или вставьте ключ")
            }
        }
        link.snapshot = { [weak self] in
            guard let self else { return LocalLink.Snapshot(status: "", history: [], hasSettings: false) }
            return self.q.sync {
                LocalLink.Snapshot(status: self.statusText, history: self.recent, hasSettings: !self.settings.isEmpty,
                                   log: self.log, frames: self.frames)
            }
        }
        link.start()

        let t = DispatchSource.makeTimerSource(queue: q)
        t.schedule(deadline: .now() + 1, repeating: 0.5)
        t.setEventHandler { [weak self] in self?.tick() }
        t.resume()
        timer = t

        q.async {
            if self.settings.isEmpty {
                self.say("Жду настройки от приложения (до 15 с)…")
            } else {
                self.say("Сканирую экран")
            }
            self.alert("Foxford Scanner", "Сканирование включено — откройте задание в Фоксфорде", force: true)
        }
    }

    override func broadcastFinished() {
        timer?.cancel(); timer = nil
        link.stop()
        q.sync { latestPx = nil }
        History.setStatus("Сканирование остановлено")
    }

    override func processSampleBuffer(_ sb: CMSampleBuffer, with type: RPSampleBufferType) {
        guard type == .video, Date().timeIntervalSince(lastFrame) > 0.4,
              let px = CMSampleBufferGetImageBuffer(sb) else { return }
        lastFrame = Date()
        q.sync { autoreleasepool { frame(px) } }
    }

    // MARK: кадры

    private func signature(_ img: CIImage) -> [UInt8] {
        let e = img.extent
        let small = img.transformed(by: CGAffineTransform(scaleX: CGFloat(W) / e.width, y: CGFloat(H) / e.height))
        var buf = [UInt8](repeating: 0, count: W * H)
        ci.render(small, toBitmap: &buf, rowBytes: W, bounds: CGRect(x: 0, y: 0, width: W, height: H),
                  format: .L8, colorSpace: nil)
        return buf
    }

    private static func diff(_ a: [UInt8], _ b: [UInt8]) -> Int {
        var n = 0
        for i in 0..<min(a.count, b.count) where abs(Int(a[i]) - Int(b[i])) > 18 { n += 1 }
        return n
    }

    /// Новый кадр: запомнить и отметить, двигается ли экран.
    private func frame(_ px: CVPixelBuffer) {
        frames += 1
        if frames == 1 { note("Первый кадр получен") }
        let sig = signature(CIImage(cvPixelBuffer: px))
        let now = Date()
        // мелочи (мигающий курсор, часы, индикатор записи) не считаем «страница меняется»
        if let p = prev, Self.diff(sig, p) > 25 {
            changedAt = now
            if movingSince == nil { movingSince = now }
        } else {
            movingSince = nil
        }
        prev = sig
        latestSig = sig
        latestPx = px
        tick()
    }

    /// Решаем, пора ли разбирать экран. Вызывается и на каждый кадр, и по таймеру каждые 0,5 с.
    private func tick() {
        let now = Date()
        if busy && now.timeIntervalSince(busySince) > 150 {          // страховка: решатель завис
            busy = false
            say("ИИ не ответил вовремя — пробую ещё раз")
        }
        guard !busy, let sig = latestSig, let px = latestPx else { return }
        if settings.isEmpty && now.timeIntervalSince(startedAt) < 15 { return }
        guard settings.hasSolver else {
            if statusText.hasPrefix("Нет ни одного ИИ") == false {
                say("Нет ни одного ИИ — включите «GPT без ключа» или вставьте ключ в настройках")
                alert("Foxford Scanner", "Нет ключа ИИ — откройте приложение и нажмите «Сохранить»", force: true)
            }
            return
        }
        if now < quietUntil { return }
        let newThreshold = 60                                           // ~1% кадра
        if let d = done, Self.diff(sig, d) < newThreshold { return }    // это мы уже разобрали
        let settled = now.timeIntervalSince(changedAt) >= settings.settleSeconds
        let animatedTooLong = (movingSince.map { now.timeIntervalSince($0) } ?? 0) > 5   // анимация на странице
        guard settled || animatedTooLong else { return }
        if seen.contains(where: { Self.diff(sig, $0) < newThreshold }) { done = sig; return }
        solve(px, sig: sig)
    }

    private func solve(_ px: CVPixelBuffer, sig: [UInt8]) {
        var img = CIImage(cvPixelBuffer: px)
        let e = img.extent
        let k = min(1, 1280 / e.width)
        img = img.transformed(by: CGAffineTransform(scaleX: k, y: k))
        guard let cs = CGColorSpace(name: CGColorSpace.sRGB),
              let jpg = ci.jpegRepresentation(of: img, colorSpace: cs,
                                              options: [kCGImageDestinationLossyCompressionQuality as CIImageRepresentationOption: 0.8]) else {
            note("Не удалось сжать кадр"); return
        }
        guard let solver else { note("Решатель не готов"); return }
        busy = true
        busySince = Date()
        done = sig
        say("Разбираю экран…")
        solver.progress = { [weak self] text in self?.q.async { self?.statusText = text; History.setStatus(text) } }
        solver.onOffline = { [weak self] name in self?.q.async { self?.offline(name) } }
        let b64 = jpg.base64EncodedString()
        let started = Date()
        let s = settings
        Task { [weak self] in
            var ok = true
            do {
                let r = try await solver.run(jpegBase64: b64)
                if r.task && !r.answers.isEmpty {
                    await Notifier.send(r, settings: s)
                    let item = Solved(subject: r.subject, statement: String(r.statement.prefix(400)), answers: r.answers,
                                      seconds: Date().timeIntervalSince(started), checked: r.checked)
                    History.add(item)
                    self?.q.async {
                        guard let self else { return }
                        self.recent.insert(item, at: 0)
                        if self.recent.count > 30 { self.recent.removeLast() }
                        self.say("Готово за \(Int(Date().timeIntervalSince(started))) с — жду следующее задание")
                    }
                } else {
                    self?.q.async { self?.say("На экране нет задачи — жду") }
                }
            } catch {
                ok = false
                let msg = error.localizedDescription
                self?.q.async {
                    self?.say("Ошибка ИИ: \(msg)")
                    self?.alert("Foxford Scanner — ошибка", msg)
                }
            }
            self?.q.async {
                guard let self else { return }
                if ok {
                    self.fails = 0
                    self.seen.append(sig)
                    if self.seen.count > 40 { self.seen.removeFirst() }
                    self.quietUntil = Date().addingTimeInterval(3)
                } else {
                    self.fails += 1
                    if self.fails <= 3 { self.done = nil }
                    self.quietUntil = Date().addingTimeInterval(Double(6 * self.fails))
                }
                self.busy = false
            }
        }
    }
}
