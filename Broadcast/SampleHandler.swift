import ReplayKit
import CoreImage
import ImageIO
import UIKit

/// Расширение «трансляция экрана»: получает кадры всего экрана iPad, замечает новое задание и разбирает его.
/// Память расширения ограничена (~50 МБ), поэтому кадры сразу уменьшаются, а в памяти держится только подпись кадра.
final class SampleHandler: RPBroadcastSampleHandler {
    private let ci = CIContext(options: [.cacheIntermediates: false, .useSoftwareRenderer: false])
    private let W = 96, H = 54                      // подпись кадра: серая картинка 96×54
    private var prev: [UInt8]?                      // предыдущий кадр (для «экран ещё двигается»)
    private var done: [UInt8]?                      // кадр, который уже разобран
    private var seen: [[UInt8]] = []                // разобранные задания (вернулись — не тратим запрос)
    private var changedAt = Date()
    private var lastFrame = Date.distantPast
    private var quietUntil = Date.distantPast
    private var busy = false
    private var settings = Settings.load()
    private var solver: Solver?
    private var fails = 0
    private let q = DispatchQueue(label: "foxford.scan")    // всё состояние меняется только в этой очереди
    private let link = LinkServer()
    private var startedAt = Date()
    private var statusText = ""
    private var recent: [Solved] = []                      // свежие ответы — приложение заберёт их по локальному каналу

    /// Статус и в общее хранилище, и в локальный канал.
    private func say(_ text: String) {
        statusText = text
        History.setStatus(text)
    }

    private func apply(_ s: Settings) {
        settings = s
        solver = Solver(settings: s)
    }

    override func broadcastStarted(withSetupInfo setupInfo: [String: NSObject]?) {
        startedAt = Date()
        apply(Settings.load())
        link.onSettings = { [weak self] s in
            self?.q.async {
                guard let self, s != self.settings else { return }
                self.apply(s)
                self.say(self.settings.hasSolver ? "Настройки получены — идёт сканирование" : "Нет ни одного ИИ — включите «GPT без ключа» или вставьте ключ")
            }
        }
        link.snapshot = { [weak self] in
            guard let self else { return LocalLink.Snapshot(status: "", history: [], hasSettings: false) }
            return self.q.sync { LocalLink.Snapshot(status: self.statusText, history: self.recent, hasSettings: !self.settings.isEmpty) }
        }
        link.start()
        q.async {
            if self.settings.isEmpty {
                self.say("Жду настройки от приложения… Откройте Foxford Scanner на пару секунд")
            } else {
                self.say("Идёт сканирование")
            }
        }
    }

    override func broadcastFinished() {
        link.stop()
        History.setStatus("Сканирование остановлено")
    }

    override func processSampleBuffer(_ sb: CMSampleBuffer, with type: RPSampleBufferType) {
        guard type == .video, Date().timeIntervalSince(lastFrame) > 0.45,
              let px = CMSampleBufferGetImageBuffer(sb) else { return }
        lastFrame = Date()
        q.sync { autoreleasepool { handle(px) } }
    }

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

    private func handle(_ px: CVPixelBuffer) {
        var img = CIImage(cvPixelBuffer: px)
        let sig = signature(img)
        let now = Date()
        if let p = prev, Self.diff(sig, p) > 4 { changedAt = now }
        prev = sig
        if busy { return }
        if settings.isEmpty && now.timeIntervalSince(startedAt) < 25 { return }   // ждём настройки от приложения
        guard settings.hasSolver else { return }
        if now < quietUntil { return }                           // сразу после ответа экран ещё «шевелится» (уведомление)
        let newThreshold = 60                                     // ~1% кадра 96×54
        if let d = done, Self.diff(sig, d) < newThreshold { return }
        if now.timeIntervalSince(changedAt) < settings.settleSeconds { return }   // ждём, пока страница загрузится
        if seen.contains(where: { Self.diff(sig, $0) < newThreshold }) { done = sig; return }

        // кадр для ИИ: ширина до 1280, JPEG
        let e = img.extent
        let k = min(1, 1280 / e.width)
        img = img.transformed(by: CGAffineTransform(scaleX: k, y: k))
        guard let cs = CGColorSpace(name: CGColorSpace.sRGB),
              let jpg = ci.jpegRepresentation(of: img, colorSpace: cs,
                                              options: [kCGImageDestinationLossyCompressionQuality as CIImageRepresentationOption: 0.8]) else { return }
        busy = true
        done = sig
        say("Разбираю задание…")
        let b64 = jpg.base64EncodedString()
        let started = Date()
        let s = settings
        guard let solver else { busy = false; return }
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
                        self?.recent.insert(item, at: 0)
                        if (self?.recent.count ?? 0) > 30 { self?.recent.removeLast() }
                        self?.say("Готово за \(Int(Date().timeIntervalSince(started))) с — жду следующее задание")
                    }
                } else {
                    self?.q.async { self?.say("Задачи на экране не видно — жду") }
                }
            } catch {
                ok = false
                let msg = error.localizedDescription
                self?.q.async { self?.say("Не получилось: \(msg)") }
            }
            self?.q.async {
                guard let self else { return }
                if ok {
                    self.fails = 0
                    self.seen.append(sig)
                    if self.seen.count > 40 { self.seen.removeFirst() }
                    self.quietUntil = Date().addingTimeInterval(4)
                } else {
                    self.fails += 1
                    if self.fails <= 3 { self.done = nil }        // повторим этот же экран (не больше 3 раз)
                    self.quietUntil = Date().addingTimeInterval(Double(6 * self.fails))
                }
                self.busy = false
            }
        }
    }
}
