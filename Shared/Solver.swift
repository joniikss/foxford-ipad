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
    case noKey, http(Int, String), badReply, limit(Double), allBusy
    var errorDescription: String? {
        switch self {
        case .noKey: return "Нет ни одного ИИ: вставьте ключ Groq или включите «GPT без ключа»"
        case .http(let c, let m): return "ИИ: ошибка \(c) \(m)"
        case .badReply: return "ИИ ответил не по формату"
        case .limit(let w): return "Лимит ИИ, повтор через \(Int(w)) с"
        case .allBusy: return "Все ИИ сейчас заняты или на лимите — попробую снова"
        }
    }
}

final class Solver {
    let s: Settings
    init(settings: Settings) { s = settings }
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
        c.timeoutIntervalForRequest = 90
        return URLSession(configuration: c)
    }()
    private var limitedUntil: [String: Date] = [:]
    private let lock = NSLock()

    private func blocked(_ m: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return (limitedUntil[m] ?? .distantPast) > Date()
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
                body["reasoning_effort"] = effort ?? "none"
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
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("FoxfordScanner/1.1 (iPad)", forHTTPHeaderField: "User-Agent")
        req.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, resp) = try await session.data(for: req)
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

    /// Пробует модели по очереди: лимит у одной — сразу следующая; у всех — короткое ожидание.
    private func callAny(_ models: [String], _ messages: [[String: Any]], effort: String?, maxTokens: Int) async throws -> [String: Any] {
        guard !models.isEmpty else { throw SolverError.noKey }
        var last: Error = SolverError.allBusy
        for round in 0..<3 {
            for m in models where !blocked(m) {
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
                        if c == 404 { block(m, for: 3600) }                       // модели больше нет
                        else if [401, 402, 403].contains(c) { block(m, for: 1800) } // ключ/доступ
                        else if c >= 500 { block(m, for: 60) }
                    }
                }
            }
            if round < 2 { try await Task.sleep(nanoseconds: UInt64((round == 0 ? 8 : 20) * 1_000_000_000)) }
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
        let models = await chain(["qwen/qwen3.8-27b", "qwen/qwen3.6-27b", "meta-llama/llama-4-maverick-17b-128e-instruct"], vision: true)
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
        guard let j = try? await callAny(models, msgs, effort: effort, maxTokens: effort == "high" ? 6500 : 4000),
              let a = j["answers"] as? [Any], a.count == fields.count else { return nil }
        return a.map { "\($0)".trimmingCharacters(in: .whitespacesAndNewlines) }
    }

    func run(jpegBase64: String) async throws -> SolveResult {
        guard s.hasSolver else { throw SolverError.noKey }
        let (first, fields, diff) = try await read(jpegBase64: jpegBase64)
        var r = first
        guard r.task else { return r }
        let effort = diff == "hard" ? "high" : "medium"
        let chainA = await chain(["openai/gpt-oss-120b", "qwen/qwen3.8-27b"], vision: false)
        let chainB = await chain(["openai/gpt-oss-20b", "qwen/qwen3.6-27b", "openai/gpt-oss-120b"], vision: false).reversedKeepingGroqFirst()
        async let a = solve(r, fields, models: chainA, effort: effort)
        async let b = solve(r, fields, models: chainB, effort: effort)
        let (sa, sb) = await (a, b)
        guard sa != nil || sb != nil else { throw SolverError.allBusy }
        guard let x = sa, let y = sb else { r.answers = sa ?? sb!; return r }
        if zip(x, y).allSatisfy({ Self.norm($0) == Self.norm($1) }) { r.answers = x; r.checked = true; return r }

        let hint = "Другие решатели ответили по-разному:\nА: \(x.joined(separator: " | "))\nБ: \(y.joined(separator: " | "))\nРеши заново с нуля, подставь каждый вариант в условие и выбери верный (или дай свой)."
        let arb = await chain(["qwen/qwen3.8-27b", "openai/gpt-oss-120b"], vision: false)
        let z = await solve(r, fields, models: arb, effort: "high", hint: hint)
        var final: [String] = []
        var unsure: [Int] = []
        for i in 0..<x.count {
            if Self.norm(x[i]) == Self.norm(y[i]) { final.append(x[i]); continue }
            if let z, [Self.norm(x[i]), Self.norm(y[i])].contains(Self.norm(z[i])) { final.append(z[i]); continue }
            final.append(z?[i] ?? x[i]); unsure.append(i)
        }
        if !unsure.isEmpty, let z {
            let hint4 = "Решатели дали три разных ответа:\nА: \(x.joined(separator: " | "))\nБ: \(y.joined(separator: " | "))\nВ: \(z.joined(separator: " | "))\nОчень внимательно реши сам, проверь каждый вариант подстановкой и дай один верный ответ."
            let c4 = await chain(["openai/gpt-oss-120b", "qwen/qwen3.8-27b"], vision: false)
            if let d = await solve(r, fields, models: c4, effort: "high", hint: hint4) {
                for i in unsure { final[i] = d[i] }
            }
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
