import XCTest
import UIKit

// Автотесты Foxford Scanner (файл в корне репозитория). Запускаются в Codemagic на симуляторе iPad (шаг «Tests»).
// Строки «LIVE:» — живая проверка бесплатных нейросетей; их видно в журнале сборки.

private func sig(_ base: UInt8, mark: Int = 0) -> [UInt8] {
    var a = [UInt8](repeating: base, count: 160 * 90)
    for i in 0..<min(mark, a.count) { a[i] = base &+ 120 }     // «другой вопрос»: изменилось mark пикселей
    return a
}

final class ScanGateTests: XCTestCase {
    let t0 = Date(timeIntervalSince1970: 1_000_000)

    func testSolvesWhenScreenSettles() {
        var g = ScanGate()
        g.frame(sig(10), at: t0)
        XCTAssertEqual(g.decide(at: t0 + 0.5), .idle)
        XCTAssertEqual(g.decide(at: t0 + 1.1), .solve)
        XCTAssertEqual(g.decide(at: t0 + 1.6), .idle, "пока решается — второй раз не отправляем")
    }

    func testSameTaskNotSentTwiceButNextTaskIs() {
        var g = ScanGate()
        g.frame(sig(10), at: t0)
        XCTAssertEqual(g.decide(at: t0 + 1.1), .solve)
        g.finished(sig(10), .answered, at: t0 + 10)
        XCTAssertEqual(g.decide(at: t0 + 20), .idle)
        g.frame(sig(10, mark: 300), at: t0 + 21)            // следующий вопрос
        XCTAssertEqual(g.decide(at: t0 + 21.5), .idle)
        XCTAssertEqual(g.decide(at: t0 + 22.2), .solve)
    }

    func testOwnAppPausesOnlyWhileItSaysSo() {
        var g = ScanGate()
        g.frame(sig(10), at: t0)
        g.appVisible(at: t0 + 1)
        XCTAssertEqual(g.decide(at: t0 + 1.2), .appOnScreen)
        g.appHidden()                                       // ушли в Фоксфорд
        XCTAssertEqual(g.decide(at: t0 + 1.3), .solve)
    }

    func testStaleAppMarkExpires() {
        var g = ScanGate()
        g.frame(sig(10), at: t0)
        g.appVisible(at: t0)                                // последний опрос приложения
        XCTAssertEqual(g.decide(at: t0 + 2), .appOnScreen)
        XCTAssertEqual(g.decide(at: t0 + 3), .solve, "без новых сообщений от приложения пауза снимается через 2,5 с")
    }

    /// Сценарий из жалобы: несколько заданий подряд, между ними заглядываем в приложение.
    func testManyTasksWithAppVisitsNeverStuck() {
        var g = ScanGate()
        var t = t0
        for n in 0..<8 {
            let screen = sig(UInt8(10 + n * 20), mark: 0)
            g.frame(screen, at: t)
            t += 1.2
            XCTAssertEqual(g.decide(at: t), .solve, "задание \(n + 1) не отправлено")
            t += 15
            g.finished(screen, .answered, at: t)
            for _ in 0..<5 { t += 1; g.appVisible(at: t); XCTAssertEqual(g.decide(at: t), .appOnScreen) }   // смотрим ответ в приложении
            g.appHidden()
            t += 3
        }
    }

    func testFailureRetriesWithBackoff() {
        var g = ScanGate()
        g.frame(sig(10), at: t0)
        XCTAssertEqual(g.decide(at: t0 + 1.1), .solve)
        g.finished(sig(10), .failed, at: t0 + 5)
        XCTAssertEqual(g.decide(at: t0 + 8), .idle)
        XCTAssertEqual(g.decide(at: t0 + 13.5), .solve, "после ошибки тот же экран пробуем снова")
        for k in 2...12 { g.finished(sig(10), .failed, at: t0 + Double(k) * 100); XCTAssertEqual(g.decide(at: t0 + Double(k) * 100 + 61), .solve) }
    }

    func testNoTaskScreenRecheckedAfterTwoMinutes() {
        var g = ScanGate()
        g.frame(sig(10), at: t0)
        XCTAssertEqual(g.decide(at: t0 + 1.1), .solve)
        g.finished(sig(10), .noTask, at: t0 + 5)
        XCTAssertEqual(g.decide(at: t0 + 60), .idle, "видео/меню не дёргаем каждую секунду")
        XCTAssertEqual(g.decide(at: t0 + 126), .solve, "вдруг ИИ ошибся — через 2 минуты перечитываем")
    }

    func testEndlessAnimationStillSolved() {
        var g = ScanGate()
        var t = t0, got = 0
        for i in 0..<140 {                                  // 70 с непрерывной анимации
            g.frame(sig(UInt8(i % 2 == 0 ? 10 : 200)), at: t)
            if g.decide(at: t) == .solve { got += 1; g.finished(sig(1), .noTask, at: t) }
            t += 0.5
        }
        XCTAssertGreaterThanOrEqual(got, 1)
        XCTAssertLessThanOrEqual(got, 3, "анимация не должна тратить лимиты постоянно")
    }

    func testHungSolverTimesOut() {
        var g = ScanGate()
        g.frame(sig(10), at: t0)
        XCTAssertEqual(g.decide(at: t0 + 1.1), .solve)
        XCTAssertEqual(g.decide(at: t0 + 100), .idle)
        XCTAssertEqual(g.decide(at: t0 + 182), .timeout)
        XCTAssertEqual(g.decide(at: t0 + 183), .solve)
    }

    func testTinyChangesIgnored() {
        var g = ScanGate()
        g.frame(sig(10), at: t0)
        XCTAssertEqual(g.decide(at: t0 + 1.1), .solve)
        g.finished(sig(10), .answered, at: t0 + 5)
        g.frame(sig(10, mark: 30), at: t0 + 6)              // мигнул курсор / часы
        XCTAssertEqual(g.decide(at: t0 + 8), .idle)
    }
}

final class SolverUnitTests: XCTestCase {
    func testJSONFromMarkdown() {
        XCTAssertEqual(Solver.json("Вот ответ:\n```json\n{\"answers\": [\"4\", \"-1; 3\"]}\n```")?["answers"] as? [String], ["4", "-1; 3"])
        XCTAssertNil(Solver.json("не знаю"))
    }

    func testNorm() {
        XCTAssertEqual(Solver.norm("−1; 3"), Solver.norm("-1;3"))
        XCTAssertEqual(Solver.norm("2.5"), Solver.norm("2,5"))
    }

    func testSettingsDecodeOldAndNew() throws {
        let old = try JSONDecoder().decode(Settings.self, from: Data(#"{"groqKey":"x"}"#.utf8))
        XCTAssertEqual(old.groqKey, "x")
        XCTAssertTrue(old.keyless)
        XCTAssertTrue(old.hasSolver)
        var s = Settings(); s.keyless = false
        XCTAssertFalse(s.hasSolver)
        s.pollinationsKey = " sk_test "
        XCTAssertTrue(s.hasSolver)
    }

    func testLimitRows() {
        var s = Settings(); s.keyless = true
        let rows = Solver.limitRows(s)
        XCTAssertEqual(rows.count, 7)
        XCTAssertEqual(rows.first { $0.id == "l7:" }?.state, 2, "без токена LLM7 выключен")
        XCTAssertNotEqual(rows.first { $0.id == "pl:" }?.state, 2)
        XCTAssertEqual(rows.first { $0.id == "gq:" }?.state, 2)
    }

    func testChainsKeylessOnly() async {
        let s = Settings()
        let sv = Solver(settings: s)
        let v = await sv.models(.vision), a = await sv.models(.solverA), b = await sv.models(.solverB)
        print("LIVE: chain vision =", v)
        print("LIVE: chain A =", a)
        print("LIVE: chain B =", b)
        XCTAssertTrue(v.isEmpty, "без ключей экран читать некому"); XCTAssertFalse(a.isEmpty)
    }
}

final class LinkTests: XCTestCase {
    func testAppToBroadcastRoundTrip() async throws {
        let server = LinkServer()
        var polls: [Bool] = []
        var got: Settings?
        let lock = NSLock()
        server.onPoll = { fg in lock.lock(); polls.append(fg); lock.unlock() }
        server.onSettings = { s in lock.lock(); got = s; lock.unlock() }
        server.snapshot = { LocalLink.Snapshot(status: "Сканирую", history: [], hasSettings: true, log: ["a"], frames: 5, limits: []) }
        server.start()
        defer { server.stop() }
        try await Task.sleep(nanoseconds: 500_000_000)
        let st1 = await LinkClient.state(fg: true)
        let st2 = await LinkClient.state(fg: false)
        var s = Settings(); s.groqKey = "k"
        await LinkClient.push(s)
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(st1?.status, "Сканирую")
        XCTAssertEqual(st2?.frames, 5)
        lock.lock(); defer { lock.unlock() }
        XCTAssertEqual(polls, [true, false])
        XCTAssertEqual(got?.groqKey, "k")
    }
}

/// Живая проверка: настоящие бесплатные нейросети и настоящая картинка с задачей.
final class LiveSolverTests: XCTestCase {
    private func picture(_ lines: [String]) -> String {
        let size = CGSize(width: 1280, height: 800)
        let f = UIGraphicsImageRendererFormat(); f.scale = 1
        let img = UIGraphicsImageRenderer(size: size, format: f).image { ctx in
            UIColor.white.setFill(); ctx.fill(CGRect(origin: .zero, size: size))
            UIColor(red: 0.95, green: 0.45, blue: 0.1, alpha: 1).setFill(); ctx.fill(CGRect(x: 0, y: 0, width: 1280, height: 70))
            ("Фоксфорд · Домашнее задание" as NSString).draw(at: CGPoint(x: 40, y: 18), withAttributes: [.font: UIFont.boldSystemFont(ofSize: 30), .foregroundColor: UIColor.white])
            var y: CGFloat = 140
            for l in lines {
                (l as NSString).draw(at: CGPoint(x: 60, y: y), withAttributes: [.font: UIFont.systemFont(ofSize: 38), .foregroundColor: UIColor.black])
                y += 70
            }
            UIColor.gray.setStroke(); ctx.stroke(CGRect(x: 60, y: y + 20, width: 400, height: 64))
        }
        return img.jpegData(compressionQuality: 0.8)!.base64EncodedString()
    }

    /// LLM7 без токена: какие модели ещё отвечают анонимно.
    func testLLM7Anonymous() async {
        guard let u = URL(string: "https://api.llm7.io/v1/models"),
              let res = try? await URLSession.shared.data(from: u),
              let j = try? JSONSerialization.jsonObject(with: res.0) else { print("LIVE: llm7 models FAIL"); return }
        let rows = ((j as? [String: Any])?["data"] as? [[String: Any]]) ?? (j as? [[String: Any]]) ?? []
        let ids = rows.compactMap { $0["id"] as? String }
        print("LIVE: llm7 models (\(ids.count)):", ids.prefix(40).joined(separator: ", "))
        let sv = Solver(settings: Settings())
        for id in ids.filter({ !$0.contains("image") && !$0.contains("tts") && !$0.contains("embed") }).prefix(6) {
            do {
                let r = try await sv.ask("l7:" + id, "2+2=? Ответь JSON {\"answers\":[\"число\"]}", deadline: 30)
                print("LIVE: l7 anon \(id) OK → \(r.prefix(60))")
            } catch { print("LIVE: l7 anon \(id) FAIL → \(error.localizedDescription.prefix(90))") }
        }
    }

    func testEachKeylessProvider() async {
        let sv = Solver(settings: Settings())
        var models = await sv.models(.solverB)
        models += ["pl:openai"]
        for m in Set(models).sorted() where m.hasPrefix("l7:") || m.hasPrefix("pl:") {
            let t = Date()
            do {
                let r = try await sv.ask(m, "Сколько будет 17*23? Ответь строго JSON {\"answers\": [\"число\"]}")
                print("LIVE: \(m) OK \(String(format: "%.1f", Date().timeIntervalSince(t))) с → \(r.prefix(120).replacingOccurrences(of: "\n", with: " "))")
            } catch {
                print("LIVE: \(m) FAIL \(String(format: "%.1f", Date().timeIntervalSince(t))) с → \(error.localizedDescription)")
            }
        }
    }

    func testFullPipelineOnPicture() async throws {
        // Без ключа зрения нет — проверяем, что ошибка понятная, а не «у всех лимит»
        do { _ = try await Solver(settings: Settings()).run(jpegBase64: picture(["Задание", "2 + 2 ="])); XCTFail("должна быть ошибка") }
        catch { XCTAssertEqual(error.localizedDescription, SolverError.noVision.localizedDescription) }
        throw XCTSkip("ключей в CI нет — полный прогон делается на iPad с ключом")
        let cases: [([String], String)] = [
            (["Задание 3", "Решите уравнение 3x − 7 = 11.", "Ответ: x ="], "6"),
            (["Задание 4", "Найдите значение выражения 2,5 · 4 + 18 : 3"], "16"),
        ]
        var ok = 0
        for (lines, want) in cases {
            let sv = Solver(settings: Settings())
            sv.onNote = { print("LIVE: note:", $0) }
            let t = Date()
            do {
                let r = try await sv.run(jpegBase64: picture(lines))
                let pass = r.task && r.answers.contains(where: { Solver.norm($0).hasSuffix(want) })
                if pass { ok += 1 }
                print("LIVE: \(pass ? "PASS" : "WRONG") «\(lines.joined(separator: " "))» → task=\(r.task) answers=\(r.answers) checked=\(r.checked) за \(Int(Date().timeIntervalSince(t))) с")
            } catch {
                print("LIVE: ERROR «\(lines[1])» → \(error.localizedDescription)")
            }
        }
        // «Нет задачи»: пустой экран меню
        let sv = Solver(settings: Settings())
        let r = try? await sv.run(jpegBase64: picture(["Мои курсы", "Расписание", "Профиль"]))
        print("LIVE: экран без задачи → task=\(r?.task ?? false)")
        XCTAssertGreaterThan(ok, 0, "бесплатные нейросети не решили ни одной задачи")
    }
}
