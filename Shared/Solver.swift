import Foundation

/// Разбор задачи — та же схема, что в Foxford Soft на ноутбуке:
/// 1) qwen (видит картинки) только переписывает условие и находит поля;
/// 2) два «думающих» решателя из Groq решают параллельно;
/// 3) разошлись — третий получает оба варианта и выбирает верный; все разные — четвёртая сверка.
struct SolveResult {
    var task: Bool
    var subject = ""
    var statement = ""
    var key = ""
    var answers: [String] = []
    var checked = false
}

enum SolverError: LocalizedError {
    case noKey, http(Int, String), badReply, limit(Double), allBusy, offline(String)
    var errorDescription: String? {
        switch self {
        case .noKey: return "Нет ни одного ИИ: вставьте ключ Groq или включите «GPT без ключа»"
        case .http(let c, let m): return "ИИ: ошибка \(c) \(m)"
        case .badReply: return "ИИ ответил не по формату"
        case .limit(let w): return "Лимит ИИ, повтор через \(Int(w)) с"
        case .allBusy: return "Все ИИ сейчас заняты или на лимите — попробую снова"
        case .offline(let p): return "\(p) не отвечает (нет интернета или нужен VPN)"
        }
    }
}

final class Solver {
    let s: Settings
    /// Что сейчас делает решатель — показывается в статусе приложения.
    var progress: ((String) -> Void)?
    /// Провайдер недоступен по сети (обычно нужен VPN) — для уведомления.
    var onOffline: ((String) -> Void)?
    private var deadline = Date.distantFuture
    init(settings: Settings) { s = settings }
    private func step(_ t: String) { progress?(t) }
    private var timeLeft: Double { deadline.timeIntervalSinceNow }
    private var groqKey: String { s.groqKey.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var orKey: String { s.openRouterKey.trimmingCharacters(in: .whitespacesAndNewlines) }

    static let readPrompt = """
    Ты внимательно читаешь снимок экрана ученика. Твоя задача — НЕ решать, а точно переписать задание. Определи, видна ли учебная задача. Если задач несколько — возьми ту, что выделена или открыта крупнее всего.
    Ответь строго JSON: {"task": true, "subject": "предмет", "statement": "условие ДОСЛОВНО и полностью: все числа, степени (x^2), дроби (a/b), корни (sqrt), знаки, единицы, варианты ответа и все вопросы", "key": "суть условия одной строкой", "difficulty": "easy|medium|hard", "fields": ["что спрашивают в поле 1 и в каком виде вписать", "поле 2"]}.
    ПОЛЯ: найди ВСЕ места для ответа — строки ввода, клетки, пары клеток ( ; ), выпадающие списки, варианты. По одному элементу fields на каждый вопрос, сверху вниз; пару клеток опиши как «x и y — две клетки (x; y)».
    Если задачи нет (меню, видео, пустая страница) — {"task": false}. Ничего не придумывай.
    """

    static let solvePrompt = """
    Ты сильнейший решатель школьных задач (математика, физика, химия, информатика, география и др.). Реши задачу сам, очень внимательно, затем ПРОВЕРЬ каждый ответ подстановкой и пересчётом. Следи, что спрашивают в каждом поле: наименьшее/наибольшее, количество решений, единицы, округление, порядок значений.
    Ответь строго JSON: {"answers": ["ответ поля 1", "ответ поля 2"]} — ровно столько ответов и в том же порядке, сколько полей. Только значения, без слов; пары через точку с запятой ("-1; 3"); десятичные дроби через запятую.
    """

    // MARK: сеть
    private let session: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.timeoutIntervalForRequest = 30
        c.timeoutIntervalForResource = 45
        c.waitsForConnectivity = false
        return URLSession(configuration: c)
    }()
    private var limitedUntil: [String: Date] = [:]
    private let lock = NSLock()

    private func blocked(_ m: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return (limitedUntil[m] ?? .distantPast) > Date()
    }
    private static func providerName(_ m: String) -> String {
        m.hasPrefix("gq:") ? "Groq" : m.hasPrefix("or:") ? "OpenRouter" : "GPT без ключа"
    }
    /// Сеть до провайдера не работает — не тратим время на остальные его модели.
    private func blockProvider(_ prefix: String, for s: Double) {
        lock.lock(); limitedUntil[prefix] = Date().addingTimeInterval(s); lock.unlock()
    }
    private func providerBlocked(_ m: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return (limitedUntil[String(m.prefix(3))] ?? .distantPast) > Date()
    }
    private func block(_ m: String, for s: Double) {
        lock.lock(); limitedUntil[m] = Date().addingTimeInterval(s); lock.unlock()
    }

    // MARK: модели по провайдерам. Префиксы: gq: — Groq, or: — OpenRouter, pl: — Pollinations (без ключа)
    private var orModels: (vision: [String], text: [String])?
    private func openRouterModels() async -> (vision: [String], text: [String]) {
        if let m = orModels { return m }
        guard !orKey.isEmpty, let url = URL(string: "https://openrouter.ai/api/v1/models"),
              let res = try? await session.data(from: url),
              let j = try? JSONSerialization.jsonObject(with: res.0) as? [String: Any],
              let list = j["data"] as? [[String: Any]] else { return ([], []) }
        var vision: [String] = [], text: [String] = []
        let prefer = ["qwen", "llama-4", "gemma-3", "mistral", "deepseek", "gpt-oss", "kimi", "glm"]
        func rank(_ id: String) -> Int { prefer.firstIndex { id.contains($0) } ?? prefer.count }
        for m in list {
            guard let id = m["id"] as? String, id.hasSuffix(":free") else { continue }
            let mods = ((m["architecture"] as? [String: Any])?["input_modalities"] as? [String]) ?? []
            if mods.contains("image") { vision.append("or:" + id) } else { text.append("or:" + id) }
        }
        vision.sort { rank($0) < rank($1) }
        text.sort { rank($0) < rank($1) }
        let r = (Array(vision.prefix(3)), Array((text + vision).prefix(3)))
        orModels = r
        return r
    }

    private func chain(_ groq: [String], vision: Bool) async -> [String] {
        var out: [String] = []
        if !groqKey.isEmpty { out += groq.map { "gq:" + $0 } }
        if !orKey.isEmpty {
            let m = await openRouterModels()
            out += vision ? m.vision : m.text
        }
        if s.keyless { out.append("pl:openai") }
        return out
    }

    private func call(_ model: String, _ messages: [[String: Any]], effort: String?, maxTokens: Int) async throws -> String {
        let provider = String(model.prefix(3)), name = String(model.dropFirst(3))
        var body: [String: Any] = ["model": name, "messages": messages, "temperature": 0.1]
        var req: URLRequest
        switch provider {
        case "gq:":
            req = URLRequest(url: URL(string: "https://api.groq.com/openai/v1/chat/completions")!)
            req.setValue("Bearer \(groqKey)", forHTTPHeaderField: "Authorization")
            body["max_completion_tokens"] = maxTokens
            body["response_format"] = ["type": "json_object"]
            if name.contains("qwen3") {
                body["reasoning_format"] = "hidden"
                body["reasoning_effort"] = (effort ?? "none") == "none" ? "none" : "default"   // qwen3 знает только none/default
            } else if name.contains("gpt-oss") {
                body["include_reasoning"] = false
                body["reasoning_effort"] = effort ?? "medium"
            }
        case "or:":
            req = URLRequest(url: URL(string: "https://openrouter.ai/api/v1/chat/completions")!)
            req.setValue("Bearer \(orKey)", forHTTPHeaderField: "Authorization")
            req.setValue("Foxford Scanner", forHTTPHeaderField: "X-Title")
            body["max_tokens"] = maxTokens
        default: // pl: — Pollinations, работает без ключа, ~1 запрос в 15 с
            req = URLRequest(url: URL(string: "https://text.pollinations.ai/openai")!)
            body["referrer"] = "foxford-scanner"
        }
        req.httpMethod = "POST"
        req.timeoutInterval = max(8, min(maxTokens > 4500 ? 40 : 30, timeLeft))
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("FoxfordScanner/1.2 (iPad)", forHTTPHeaderField: "User-Agent")
        req.httpBody = try JSONSerialization.data(withJSONObject: body)
        let data: Data, resp: URLResponse
        do {
            let r = try await session.data(for: req)
            data = r.0; resp = r.1
        } catch let e as URLError {
            if e.code == .cancelled { throw e }
            // таймаут, нет сети, сайт заблокирован — этот провайдер пропускаем на 5 минут
            blockProvider(provider, for: e.code == .timedOut ? 120 : 300)
            onOffline?(Self.providerName(model))
            throw SolverError.offline(Self.providerName(model))
        }
        let http = resp as? HTTPURLResponse
        let code = http?.statusCode ?? 0
        if code == 429 {
            let ra = Double(http?.value(forHTTPHeaderField: "retry-after") ?? "") ?? (provider == "pl:" ? 16 : 20)
            block(model, for: ra)
            throw SolverError.limit(ra)
        }
        guard code == 200 else {
            let msg = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])
                .flatMap { ($0["error"] as? [String: Any])?["message"] as? String } ?? ""
            throw SolverError.http(code, String(msg.prefix(120)))
        }
        guard let j = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let ch = (j["choices"] as? [[String: Any]])?.first,
              let content = (ch["message"] as? [String: Any])?["content"] as? String else { throw SolverError.badReply }
        return content
    }

    /// Пробует модели по очереди: лимит или сбой у одной — сразу следующая; у всех — короткое ожидание.
    private func callAny(_ models: [String], _ messages: [[String: Any]], effort: String?, maxTokens: Int) async throws -> [String: Any] {
        guard !models.isEmpty else { throw SolverError.noKey }
        var last: Error = SolverError.allBusy
        for round in 0..<3 {
            for m in models where !blocked(m) && !providerBlocked(m) {
                if Task.isCancelled { throw CancellationError() }
                if timeLeft < 6 { throw last }
                step("Спрашиваю \(Self.providerName(m))…")
                do {
                    let txt = try await call(m, messages, effort: effort, maxTokens: maxTokens)
                    if let obj = Self.json(txt) { return obj }
                    last = SolverError.badReply
                } catch SolverError.http(let c, let msg) where c == 400 && effort != nil && m.hasPrefix("gq:") {
                    // модель не приняла параметр рассуждения — повтор без него
                    if let txt = try? await call(m, messages, effort: nil, maxTokens: maxTokens), let obj = Self.json(txt) { return obj }
                    last = SolverError.http(c, msg)
                } catch {
                    last = error
                    if case SolverError.http(let c, _) = error {
                        if c == 404 { block(m, for: 3600) }                                  // модели больше нет
                        else if c == 401 || c == 403 {                                          // ключ/страна
                            blockProvider(String(m.prefix(3)), for: 1800)
                            if c == 403 { onOffline?(Self.providerName(m)) }
                        }
                        else if c == 402 { block(m, for: 1800) }
                        else { block(m, for: 45) }
                    }
                }
            }
            // ждём только если кто-то из моделей освободится скоро
            let wait = round == 0 ? 4.0 : 10.0
            if round < 2, timeLeft > wait + 10 { try await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000)) } else { break }
        }
        throw last
    }

    static func json(_ s: String) -> [String: Any]? {
        var t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        if let a = t.firstIndex(of: "{"), let b = t.lastIndex(of: "}"), a < b { t = String(t[a...b]) }
        return (try? JSONSerialization.jsonObject(with: Data(t.utf8))) as? [String: Any]
    }

    static func norm(_ s: String) -> String {
        s.lowercased().replacingOccurrences(of: " ", with: "").replacingOccurrences(of: "−", with: "-")
            .replacingOccurrences(of: ".", with: ",").trimmingCharacters(in: CharacterSet(charactersIn: "();,[]{}"))
    }

    // MARK: шаги
    func read(jpegBase64: String) async throws -> (SolveResult, [String], String) {
        let msgs: [[String: Any]] = [
            ["role": "system", "content": Self.readPrompt],
            ["role": "user", "content": [["type": "text", "text": "Снимок экрана ученика."],
                                         ["type": "image_url", "image_url": ["url": "data:image/jpeg;base64,\(jpegBase64)"]]]]]
        let models = await chain(["qwen/qwen3.8-27b"], vision: true)
        step("Читаю задание…")
        let j = try await callAny(models, msgs, effort: "none", maxTokens: 1500)
        var r = SolveResult(task: (j["task"] as? Bool) ?? false)
        r.subject = j["subject"] as? String ?? ""
        r.statement = j["statement"] as? String ?? ""
        r.key = j["key"] as? String ?? r.statement
        let fields = (j["fields"] as? [Any])?.map { "\($0)" } ?? ["ответ"]
        if r.statement.isEmpty { r.task = false }
        return (r, fields.isEmpty ? ["ответ"] : fields, j["difficulty"] as? String ?? "medium")
    }

    private func solve(_ r: SolveResult, _ fields: [String], models: [String], effort: String, hint: String = "") async -> [String]? {
        let f = fields.enumerated().map { "\($0.offset + 1)) \($0.element)" }.joined(separator: "\n")
        let user = "Предмет: \(r.subject)\nУсловие:\n\(r.statement)\n\nПоля для ответа (\(fields.count)):\n\(f)" + (hint.isEmpty ? "" : "\n\n\(hint)")
        let msgs: [[String: Any]] = [["role": "system", "content": Self.solvePrompt], ["role": "user", "content": user]]
        guard let j = try? await callAny(models, msgs, effort: effort, maxTokens: effort == "high" ? 5000 : 3000),
              let a = j["answers"] as? [Any], a.count == fields.count else { return nil }
        return a.map { "\($0)".trimmingCharacters(in: .whitespacesAndNewlines) }
    }

    func run(jpegBase64: String) async throws -> SolveResult {
        guard s.hasSolver else { throw SolverError.noKey }
        deadline = Date().addingTimeInterval(95)                 // дольше полутора минут не ждём
        let (first, fields, diff) = try await read(jpegBase64: jpegBase64)
        var r = first
        guard r.task else { return r }
        let effort = diff == "hard" ? "high" : (diff == "easy" ? "low" : "medium")
        let chainA = await chain(["openai/gpt-oss-120b", "qwen/qwen3.8-27b"], vision: false)
        // второй решатель — только если есть Groq/OpenRouter: «GPT без ключа» даёт 1 запрос в 15 с
        let onlyKeyless = groqKey.isEmpty && orKey.isEmpty
        step("Решаю…")
        if onlyKeyless {
            guard let x = await solve(r, fields, models: chainA, effort: effort) else { throw SolverError.allBusy }
            r.answers = x
            return r
        }
        let chainB = await chain(["openai/gpt-oss-20b", "openai/gpt-oss-120b"], vision: false)
            .filter { !$0.hasPrefix("pl:") }.reversedKeepingGroqFirst()

        // А и Б параллельно; когда один ответил, второго ждём не дольше 15 с
        var sa: [String]?, sb: [String]?
        let task = r
        await withTaskGroup(of: (Int, [String]?).self) { g in
            g.addTask { (0, await self.solve(task, fields, models: chainA, effort: effort)) }
            g.addTask { (1, await self.solve(task, fields, models: chainB, effort: effort)) }
            g.addTask { try? await Task.sleep(nanoseconds: 200_000_000_000); return (9, nil) }   // страховка
            var firstAt: Date?
            while let res = await g.next() {
                let (i, v) = res
                if i == 0 { sa = v } else if i == 1 { sb = v }
                if (sa != nil && sb != nil) || i == 9 { break }
                if v != nil && firstAt == nil {
                    firstAt = Date()
                    g.addTask { try? await Task.sleep(nanoseconds: 15_000_000_000); return (8, nil) }
                }
                if i == 8 { break }
            }
            g.cancelAll()
        }
        guard sa != nil || sb != nil else { throw SolverError.allBusy }
        guard let x = sa, let y = sb else { r.answers = sa ?? sb!; return r }
        if zip(x, y).allSatisfy({ Self.norm($0) == Self.norm($1) }) { r.answers = x; r.checked = true; return r }

        // разошлись — арбитр, если осталось время
        guard timeLeft > 20 else { r.answers = x; return r }
        step("Ответы разошлись — сверяю…")
        let hint = "Другие решатели ответили по-разному:\nА: \(x.joined(separator: " | "))\nБ: \(y.joined(separator: " | "))\nРеши заново с нуля, подставь каждый вариант в условие и выбери верный (или дай свой)."
        let arb = await chain(["openai/gpt-oss-120b", "qwen/qwen3.8-27b"], vision: false)
        let z = await solve(r, fields, models: arb, effort: "high", hint: hint)
        var final: [String] = []
        for i in 0..<x.count {
            if Self.norm(x[i]) == Self.norm(y[i]) { final.append(x[i]) } else { final.append(z?[i] ?? x[i]) }
        }
        r.answers = final
        r.checked = z != nil
        return r
    }
}

private extension Array where Element == String {
    /// Для второго решателя запасные ИИ идут в обратном порядке, чтобы А и Б не упирались в одну модель.
    func reversedKeepingGroqFirst() -> [String] {
        let g = filter { $0.hasPrefix("gq:") }
        return g + filter { !$0.hasPrefix("gq:") }.reversed()
    }
}
