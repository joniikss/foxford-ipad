import Foundation

/// Решает, когда разбирать экран. Без ReplayKit и сети — поэтому проверяется автотестами (Tests/).
///
/// Правила:
/// • новый экран разбираем, когда он «успокоился» (settleSeconds) — или если анимация идёт дольше 5 с;
/// • уже решённое задание повторно не отправляем;
/// • экран без задачи не повторяем 2 минуты (но если ИИ ошибся — через 2 минуты попробуем снова);
/// • ошибка ИИ — повтор того же экрана с растущей паузой (8, 16, … 60 с), без «сдаюсь навсегда»;
/// • Foxford Scanner на экране — пауза ТОЛЬКО пока приложение само говорит «я на весь экран» (fg=1),
///   и отметка живёт 2,5 с: перестало говорить — пауза снимается сама.
struct ScanGate {
    var settleSeconds: Double = 1.0
    let moveThreshold = 40          // пикселей подписи 160×90: экран «двигается»
    let newThreshold = 70           // ~0,5% кадра: сменился вопрос

    enum Decision: Equatable { case idle, appOnScreen, solve, timeout }
    enum Outcome { case answered, noTask, failed }

    private(set) var latest: [UInt8]?
    private var prev: [UInt8]?
    private(set) var done: [UInt8]?                     // разобранный кадр
    private var recheckDoneAt: Date?                    // экран «без задачи» перечитать ещё раз (вдруг ИИ ошибся)
    private var solved: [[UInt8]] = []                  // задания с ответом
    private var noTaskScreens: [([UInt8], Date)] = []   // экраны без задачи
    private var changedAt = Date.distantPast
    private var movingSince: Date?
    private var forcedAt = Date.distantPast
    private(set) var quietUntil = Date.distantPast
    private(set) var noTask = 0
    private(set) var fails = 0
    private var appUntil = Date.distantPast
    private(set) var busy = false
    private var busySince = Date.distantPast

    static func diff(_ a: [UInt8], _ b: [UInt8]) -> Int {
        guard a.count == b.count else { return Int.max / 2 }
        var n = 0
        for i in 0..<a.count where abs(Int(a[i]) - Int(b[i])) > 14 { n += 1 }
        return n
    }

    // MARK: приложение на экране
    mutating func appVisible(at now: Date) { appUntil = now.addingTimeInterval(2.5) }
    mutating func appHidden() { appUntil = .distantPast }
    func appOnScreen(at now: Date) -> Bool { now < appUntil }

    // MARK: кадры
    mutating func frame(_ sig: [UInt8], at now: Date) {
        if let p = prev {
            if Self.diff(sig, p) > moveThreshold {
                changedAt = now
                if movingSince == nil { movingSince = now }
            } else {
                movingSince = nil
            }
        } else {
            changedAt = now
        }
        prev = sig
        latest = sig
    }

    // MARK: решение
    mutating func decide(at now: Date) -> Decision {
        if busy {
            guard now.timeIntervalSince(busySince) > 180 else { return .idle }
            busy = false                                    // страховка: решатель завис
            done = nil
            return .timeout
        }
        guard let sig = latest else { return .idle }
        if appOnScreen(at: now) { done = nil; return .appOnScreen }
        if now < quietUntil { return .idle }
        if let d = done, Self.diff(sig, d) < newThreshold {
            guard let r = recheckDoneAt, now >= r else { return .idle }
            done = nil                                      // тот же экран 2 минуты «без задачи» — перечитаем
            noTaskScreens.removeAll()
        }
        let settled = now.timeIntervalSince(changedAt) >= settleSeconds
        let moving = movingSince.map { now.timeIntervalSince($0) } ?? 0
        let forced = moving > 5 && now.timeIntervalSince(forcedAt) > 30   // бесконечная анимация: раз в 30 с
        guard settled || forced else { return .idle }
        if forced && !settled { forcedAt = now }
        if solved.contains(where: { Self.diff(sig, $0) < newThreshold }) { done = sig; return .idle }
        noTaskScreens.removeAll { now.timeIntervalSince($0.1) > 120 }
        if noTaskScreens.contains(where: { Self.diff(sig, $0.0) < newThreshold }) { done = sig; return .idle }
        busy = true
        busySince = now
        done = sig
        recheckDoneAt = nil
        return .solve
    }

    mutating func finished(_ sig: [UInt8], _ outcome: Outcome, at now: Date) {
        busy = false
        switch outcome {
        case .answered:
            fails = 0; noTask = 0
            solved.append(sig)
            if solved.count > 40 { solved.removeFirst() }
            quietUntil = now.addingTimeInterval(2)
        case .noTask:
            fails = 0; noTask += 1
            noTaskScreens.append((sig, now))
            if noTaskScreens.count > 20 { noTaskScreens.removeFirst() }
            quietUntil = now.addingTimeInterval(min(30, 2 * pow(2, Double(noTask))))   // 4, 8, 16, 30 с
            recheckDoneAt = now.addingTimeInterval(120)
        case .failed:
            fails += 1
            done = nil                                      // этот же экран попробуем ещё раз
            quietUntil = now.addingTimeInterval(min(60, 8 * Double(fails)))
        }
    }
}
