import Foundation

/// Разбор задачи — та же схема, что в Foxford Soft на ноутбуке:
/// 1) модель, которая видит картинки, только переписывает условие и находит поля;
/// 2) два решателя из РАЗНЫХ семейств решают параллельно;
/// 3) разошлись — арбитр получает оба варианта и выбирает верный.
///
/// Источники (кончился лимит у одного — сразу следующий):
///   gq: Groq (ключ)          gm: Gemini (ключ Google AI Studio)    or: OpenRouter :free (ключ)
///   l7: LLM7 (без ключа)     pl: Pollinations (без ключа, самый слабый — всегда последний)
struct SolveResult {
    var task: Bool
    var subject = ""
    var statement = ""
    var key = ""
    var answers: [String] = []
    var checked = false
}

enum SolverError: LocalizedError {
    case noKey, noVision, http(Int, String), badReply, limit(Double), allBusy, offline(String)
    var errorDescription: String? {
        switch self {
        case .noKey: return "Нет ни одного ИИ: вставьте ключ или включите «ИИ без ключа»"
        case .noVision: return "Чтобы читать экран, нужен ключ Groq, Gemini, Pollinations или токен LLM7 (Настройки)"
        case .http(let c, let m): return "ИИ: ошибка \(c) \(m)"
        case .badReply: return "ИИ ответил не по формату"
        case .limit(let w): return "Лимит ИИ, повтор через \(Int(w)) с"
        case .allBusy: return "У всех ИИ сейчас лимит — попробую позже"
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
    /// Кто дал ответ — пишется в журнал.
    var onNote: ((String) -> Void)?
    private var deadline = Date.distantFuture
    init(settings: Settings) { s = settings }
    private func step(_ t: String) { progress?(t) }
    private var timeLeft: Double { deadline.timeIntervalSinceNow }

    private func clean(_ k: String) -> String { k.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var groqKey: String { clean(s.groqKey) }
    private var orKey: String { clean(s.openRouterKey) }
    private var gemKey: String { clean(s.geminiKey) }
    private var pxKey: String { clean(s.pollinationsKey) }
    private var anKey: String { clean(s.claudeKey) }
    private var l7Key: String { clean(s.llm7Key).isEmpty ? "unused" : clean(s.llm7Key) }

    static let readPrompt = """
    Ты внимательно читаешь снимок экрана ученика. Твоя задача — НЕ решать, а точно переписать задание. Определи, видна ли учебная задача. Если задач несколько — возьми ту, что выделена или открыта крупнее всего.
    Ответь строго JSON: {"task": true, "subject": "предмет", "statement": "условие ДОСЛОВНО и полностью: все числа, степени (x^2), дроби (a/b), корни (sqrt), знаки, единицы, варианты ответа и все вопросы", "key": "суть условия одной строкой", "difficulty": "easy|medium|hard", "fields": ["что спрашивают в поле 1 и в каком виде вписать", "поле 2"]}.
    ПОЛЯ: найди ВСЕ места для ответа — строки ввода, клетки, пары клеток ( ; ), выпадающие списки, варианты. По одному элементу fields на каждый вопрос, сверху вниз; пару клеток опиши как «x и y — две клетки (x; y)».
    Если задачи нет (меню, видео, пустая страница, это приложение Foxford Scanner) — {"task": false}. Ничего не придумывай.
    """

    static let solvePrompt = """
    Ты сильнейший решатель школьных задач (математика, физика, химия, информатика, география и др.). Реши задачу сам, очень внимательно, затем ПРОВЕРЬ каждый ответ подстановкой и пересчётом. Следи, что спрашивают в каждом поле: наименьшее/наибольшее, количество решений, единицы, округление, порядок значений.
    Ответь строго JSON: {"answers": ["ответ поля 1", "ответ поля 2"]} — ровно столько ответов и в том же порядке, сколько полей. Только значения, без слов; пары через точку с запятой ("-1; 3"); десятичные дроби через запятую.
    """

    // MARK: сеть
    private static let session: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.timeoutIntervalForRequest = 35
        c.timeoutIntervalForResource = 50
        c.waitsForConnectivity = false
        return URLSession(configuration: c)
    }()

    /// Общий для всех решателей учёт лимитов: живёт, пока идёт трансляция.
    private static var limitedUntil: [String: Date] = [:]
    private static let lock = NSLock()

    private func blocked(_ m: String) -> Bool {
        Self.lock.lock(); defer { Self.lock.unlock() }
        let now = Date()
        return (Self.limitedUntil[m] ?? .distantPast) > now || (Self.limitedUntil[String(m.prefix(3))] ?? .distantPast) > now
    }
    private func block(_ m: String, for sec: Double) {
        Self.lock.lock(); Self.limitedUntil[m] = Date().addingTimeInterval(sec); Self.lock.unlock()
    }
    private func blockProvider(_ prefix: String, for sec: Double) { block(prefix, for: sec) }

    static func providerName(_ m: String) -> String {
        switch m.prefix(3) {
        case "gq:": return "Groq"
        case "gm:": return "Gemini"
        case "px:": return "ChatGPT (Pollinations)"
        case "an:": return "Claude"
        case "or:": return "OpenRouter"
        case "l7:": return "LLM7"
        default: return "Pollinations (без ключа)"
        }
    }

    // MARK: счётчик лимитов (для экрана «Лимиты»)
    struct Stat {
        var day = ""
        var used = 0                 // успешных запросов сегодня
        var remReq: Int?, limReq: Int?, remTok: Int?, limTok: Int?
        var reset = ""               // когда восстановятся запросы (как прислал сервис)
        var model = ""
        var lastErr = ""
        var cap: Int?                // OpenRouter: дневной лимит бесплатных моделей
        var balance: Double?         // Pollinations: остаток кредитов
    }
    private static var stats: [String: Stat] = [:]
    private static var accountsAt = Date.distantPast

    private static func today() -> String {
        let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd"; return f.string(from: Date())
    }
    /// Вызывать под lock.
    private static func stat(_ p: String) -> Stat {
        let d = today()
        var st = stats[p] ?? Stat()
        if st.day != d {
            st.day = d
            st.used = UserDefaults.standard.integer(forKey: "used.\(p).\(d)")
            st.remReq = nil; st.limReq = nil; st.remTok = nil; st.limTok = nil
        }
        return st
    }

    private static func record(_ model: String, _ http: HTTPURLResponse?, ok: Bool, err: String = "") {
        let p = String(model.prefix(3))
        lock.lock(); defer { lock.unlock() }
        var st = stat(p)
        st.model = String(model.dropFirst(3))
        if ok {
            st.used += 1
            st.lastErr = ""
            UserDefaults.standard.set(st.used, forKey: "used.\(p).\(st.day)")
        } else if !err.isEmpty { st.lastErr = err }
        if let h = http {
            func n(_ k: String) -> Int? {
                guard let v = h.value(forHTTPHeaderField: k) else { return nil }
                return Int(v.trimmingCharacters(in: .whitespaces)) ?? Double(v.trimmingCharacters(in: .whitespaces)).map { Int($0) }
            }
            let rr = n("x-ratelimit-remaining-requests") ?? n("anthropic-ratelimit-requests-remaining")
            let lr = n("x-ratelimit-limit-requests") ?? n("anthropic-ratelimit-requests-limit")
            let rt = n("x-ratelimit-remaining-tokens") ?? n("anthropic-ratelimit-tokens-remaining")
            let lt = n("x-ratelimit-limit-tokens") ?? n("anthropic-ratelimit-tokens-limit")
            if let rr { st.remReq = rr; st.limReq = lr }
            if let rt { st.remTok = rt; st.limTok = lt }
            if let r = h.value(forHTTPHeaderField: "x-ratelimit-reset-requests") { st.reset = r }
        }
        stats[p] = st
    }

    /// Остаток на аккаунтах, где его можно спросить (не чаще раза в 5 минут).
    private static func dueAccounts(_ force: Bool) -> Bool {
        lock.lock(); defer { lock.unlock() }
        if Date().timeIntervalSince(accountsAt) < 300 && !force { return false }
        accountsAt = Date()
        return true
    }
    private static func setAccount(_ p: String, cap: Int? = nil, balance: Double? = nil) {
        lock.lock(); defer { lock.unlock() }
        var st = stat(p)
        if let cap { st.cap = cap }
        if let balance { st.balance = balance }
        stats[p] = st
    }

    static func refreshAccounts(_ s: Settings, force: Bool = false) async {
        guard dueAccounts(force) else { return }
        let t = CharacterSet.whitespacesAndNewlines
        func get(_ url: String, _ key: String) async -> [String: Any]? {
            guard let u = URL(string: url) else { return nil }
            var r = URLRequest(url: u); r.timeoutInterval = 12
            r.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
            guard let res = try? await session.data(for: r), (res.1 as? HTTPURLResponse)?.statusCode == 200 else { return nil }
            return (try? JSONSerialization.jsonObject(with: res.0)) as? [String: Any]
        }
        let or = s.openRouterKey.trimmingCharacters(in: t)
        if !or.isEmpty, let d = (await get("https://openrouter.ai/api/v1/key", or))?["data"] as? [String: Any] {
            let free = (d["is_free_tier"] as? Bool) ?? true
            setAccount("or:", cap: free ? 50 : 1000)
        }
        let px = s.pollinationsKey.trimmingCharacters(in: t)
        if !px.isEmpty, let j = await get("https://gen.pollinations.ai/account/balance", px) {
            let b = (j["balance"] as? Double) ?? (j["pollen"] as? Double)
            setAccount("px:", balance: b)
        }
    }

    /// Таблица для экрана «Лимиты».
    static func limitRows(_ s: Settings) -> [LimitRow] {
        let t = CharacterSet.whitespacesAndNewlines
        func has(_ k: String) -> Bool { !k.trimmingCharacters(in: t).isEmpty }
        let list: [(String, Bool, String)] = [
            ("gq:", has(s.groqKey), "нет ключа"),
            ("gm:", has(s.geminiKey), "нет ключа"),
            ("px:", has(s.pollinationsKey), "нет ключа"),
            ("an:", has(s.claudeKey), "нет ключа (платный)"),
            ("or:", has(s.openRouterKey), "нет ключа"),
            ("l7:", has(s.llm7Key), "нет токена"),
            ("pl:", s.keyless, "выключено"),
        ]
        let f = DateFormatter(); f.dateFormat = "HH:mm"
        let now = Date()
        lock.lock(); defer { lock.unlock() }
        return list.map { item -> LimitRow in
            let (p, on, off) = item
            let st = stat(p)
            var row = LimitRow(id: p, name: providerName(p), state: 0, main: "", detail: "", used: st.used, fraction: nil)
            guard on else { row.state = 2; row.main = off; return row }
            // остаток
            if let r = st.remReq, let l = st.limReq, l > 0 {
                row.main = "Осталось \(r) из \(l) запросов"
                row.fraction = Double(r) / Double(l)
            } else if let r = st.remReq {
                row.main = "Осталось \(r) запросов"
            } else if let cap = st.cap {
                let left = max(0, cap - st.used)
                row.main = "≈ осталось \(left) из \(cap) на сегодня"
                row.fraction = Double(left) / Double(cap)
            } else if let b = st.balance {
                row.main = String(format: "Баланс: %.3f pollen", b)
            } else {
                row.main = st.used == 0 ? "Ещё не использовалась сегодня" : "Сервис не сообщает остаток"
            }
            var det: [String] = []
            if !st.model.isEmpty { det.append(st.model) }
            if let r = st.remTok, let l = st.limTok, l > 0 { det.append("токены: \(r) из \(l) в минуту") }
            if !st.reset.isEmpty, st.remReq != nil { det.append("восстановление через \(st.reset)") }
            // паузы
            if let u = limitedUntil[p], u > now {
                row.state = 1
                row.main = "Пауза до \(f.string(from: u))" + (row.main.hasPrefix("Осталось") ? " · \(row.main)" : "")
            } else {
                let paused = limitedUntil.filter { $0.key.hasPrefix(p) && $0.key != p && $0.value > now }
                if !paused.isEmpty {
                    det.append("на паузе: " + paused.map { "\($0.key.dropFirst(3)) до \(f.string(from: $0.value))" }.joined(separator: ", "))
                }
            }
            if row.state == 0, !st.lastErr.isEmpty { row.state = 3; det.append(st.lastErr) }
            row.detail = det.joined(separator: " · ")
            return row
        }
    }

    // MARK: списки бесплатных моделей (кэш на 30 минут)
    private static var cache: [String: (Date, [String: Any])] = [:]
    private static func cached(_ k: String) -> Any? {
        lock.lock(); defer { lock.unlock() }
        guard let c = cache[k], Date().timeIntervalSince(c.0) < 1800 else { return nil }
        return c.1["d"]
    }
    private static func store(_ k: String, _ v: Any) {
        lock.lock(); cache[k] = (Date(), ["d": v]); lock.unlock()
    }

    private func getJSON(_ url: String, key: String? = nil) async -> Any? {
        guard let u = URL(string: url) else { return nil }
        var req = URLRequest(url: u)
        req.timeoutInterval = 15
        if let key { req.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization") }
        guard let r = try? await Self.session.data(for: req) else { return nil }
        return try? JSONSerialization.jsonObject(with: r.0)
    }

    private func rank(_ id: String, _ pref: [String]) -> Int {
        let l = id.lowercased()
        return pref.firstIndex { l.contains($0) } ?? pref.count
    }

    /// OpenRouter: список «:free» публичный, ключ нужен только для запросов.
    private func openRouterModels(vision: Bool) async -> [String] {
        guard !orKey.isEmpty else { return [] }
        let all: [[String: Any]]
        if let d = Self.cached("or") as? [[String: Any]] { all = d }
        else {
            all = ((await getJSON("https://openrouter.ai/api/v1/models")) as? [String: Any])?["data"] as? [[String: Any]] ?? []
            if !all.isEmpty { Self.store("or", all) }
        }
        let pref = vision ? ["qwen", "gemma", "llama-4", "mistral", "kimi", "glm"]
                          : ["deepseek", "qwen3", "gpt-oss", "kimi", "glm", "llama", "mistral", "gemma"]
        let ids = all.compactMap { m -> String? in
            guard let id = m["id"] as? String, id.hasSuffix(":free") else { return nil }
            let mods = ((m["architecture"] as? [String: Any])?["input_modalities"] as? [String]) ?? []
            return (!vision || mods.contains("image")) ? id : nil
        }
        return ids.sorted { rank($0, pref) < rank($1, pref) }.prefix(3).map { "or:" + $0 }
    }

    /// Gemini: самая новая Flash (быстрая, видит картинки, бесплатная по ключу Google AI Studio).
    private func geminiModel() async -> [String] {
        guard !gemKey.isEmpty else { return [] }
        var ids: [String] = []
        if let d = Self.cached("gm") as? [String] { ids = d }
        else {
            let rows = ((await getJSON("https://generativelanguage.googleapis.com/v1beta/openai/models", key: gemKey)) as? [String: Any])?["data"] as? [[String: Any]] ?? []
            ids = rows.compactMap { ($0["id"] as? String)?.replacingOccurrences(of: "models/", with: "") }
            if !ids.isEmpty { Self.store("gm", ids) }
        }
        let skip = ["image", "tts", "live", "audio", "embed", "native", "exp"]
        let flash = ids.filter { id in
            id.hasPrefix("gemini") && id.contains("flash") && !skip.contains(where: { id.contains($0) })
        }
        func ver(_ i: String) -> Double {
            let parts = i.split(separator: "-")
            return parts.count > 1 ? (Double(parts[1]) ?? 0) : 0
        }
        let best = flash.sorted { a, b in
            if ver(a) != ver(b) { return ver(a) > ver(b) }
            return !a.contains("lite") && b.contains("lite")
        }
        return ["gm:" + (best.first ?? "gemini-flash-latest")]
    }

    /// LLM7: бесплатный токен с token.llm7.io (без него с 2026 г. многие модели отвечают 401). Список моделей меняется.
    private func llm7Models(vision: Bool) async -> [String] {
        guard l7Key != "unused" else { return [] }   // без токена LLM7 отвечает 401
        var ids: [String] = []
        if let d = Self.cached("l7") as? [[String: Any]] {
            ids = Self.l7ids(d, vision: vision)
        } else {
            let j = await getJSON("https://api.llm7.io/v1/models", key: l7Key)
            let rows = ((j as? [String: Any])?["data"] as? [[String: Any]]) ?? (j as? [[String: Any]]) ?? []
            if !rows.isEmpty { Self.store("l7", rows) }
            ids = Self.l7ids(rows, vision: vision)
        }
        if ids.isEmpty { ids = vision ? ["gpt-4.1-nano-2025-04-14"] : ["deepseek-v4-pro", "gpt-oss:120b"] }
        let pref = vision ? ["gpt-6", "gpt-5", "gpt-4.1", "gpt-4o", "qwen3.8", "mimo", "glm", "deepseek", "pixtral", "mistral-small", "llama-4"]
                          : ["gpt-6", "gpt-5", "deepseek-v4-pro", "deepseek", "gpt-oss:120b", "qwen3", "kimi", "glm", "mimo", "mistral", "llama"]
        let small = ["nano", "mini", "lite", "uncensored"]
        func isSmall(_ id: String) -> Bool { let l = id.lowercased(); return small.contains(where: { l.contains($0) }) }
        let sorted = ids.sorted { x, y in
            let rx = rank(x, pref), ry = rank(y, pref)
            if rx != ry { return rx < ry }
            return !isSmall(x) && isSmall(y)
        }
        return sorted.prefix(3).map { "l7:" + $0 }
    }

    /// ChatGPT через ключ Pollinations: берём актуальные GPT из списка моделей аккаунта.
    private func pollinationsModels() async -> [String] {
        guard !pxKey.isEmpty else { return [] }
        var ids: [String] = []
        if let d = Self.cached("px") as? [String] { ids = d }
        else {
            let j = await getJSON("https://gen.pollinations.ai/v1/models", key: pxKey)
            let rows = ((j as? [String: Any])?["data"] as? [[String: Any]]) ?? (j as? [[String: Any]]) ?? []
            ids = rows.compactMap { ($0["id"] as? String) ?? ($0["name"] as? String) }
            if !ids.isEmpty { Self.store("px", ids) }
        }
        let gpt = ids.filter { i in
            let l = i.lowercased()
            return (l.contains("gpt") || l == "openai" || l == "openai-large") && !l.contains("astra") && !l.contains("audio")
                && !l.contains("image") && !l.contains("realtime")
        }
        let pref = ["terra", "luna", "openai-large", "gpt-5", "nano", "openai"]
        let best = gpt.sorted { rank($0, pref) < rank($1, pref) }.prefix(3).map { "px:" + $0 }
        return best.isEmpty ? ["px:openai/gpt-6.1-terra", "px:openai/gpt-5.6-luna", "px:openai"] : Array(best)
    }

    private static func l7ids(_ rows: [[String: Any]], vision: Bool) -> [String] {
        let bad = ["embed", "tts", "whisper", "image", "audio", "moderation", "voxtral", "flux", "krea", "chroma",
                   "claude", "anthropic", "gemini", "z-image", "banana", "codex"]
        return rows.compactMap { m -> String? in
            guard let id = m["id"] as? String else { return nil }
            let l = id.lowercased()
            if bad.contains(where: { l.contains($0) }) { return nil }
            if vision {
                let mods = ((m["modalities"] as? [String: Any])?["input"] as? [String])
                    ?? ((m["architecture"] as? [String: Any])?["input_modalities"] as? [String]) ?? []
                guard mods.contains("image") else { return nil }
            }
            return id
        }
    }

    enum Role { case vision, solverA, solverB, arbiter }

    /// Для автотестов: список моделей роли и один прямой вопрос конкретной модели.
    func models(_ role: Role) async -> [String] { await chain(role) }
    func ask(_ model: String, _ prompt: String, deadline sec: Double = 60) async throws -> String {
        deadline = Date().addingTimeInterval(sec)
        return try await call(model, [["role": "user", "content": prompt]], effort: nil, maxTokens: 800)
    }

    /// Цепочки: сначала сильные модели, потом запасные. Решатели А и Б начинают с разных семейств.
    private func chain(_ role: Role) async -> [String] {
        let gqVision = groqKey.isEmpty ? [] : ["gq:qwen/qwen3.8-27b"]
        let gqBig = groqKey.isEmpty ? [] : ["gq:openai/gpt-oss-120b", "gq:qwen/qwen3.8-27b", "gq:openai/gpt-oss-20b"]
        let gm = await geminiModel()
        let pl = s.keyless ? ["pl:openai"] : []
        // ChatGPT через бесплатный ключ Pollinations (ежедневные кредиты) и Claude по своему ключу
        let px = await pollinationsModels()
        let an = anKey.isEmpty ? [] : ["an:claude-sonnet-5-5", "an:claude-haiku-5-5"]
        var out: [String] = []
        switch role {
        case .vision:
            let orv = await openRouterModels(vision: true)
            let l7v = await llm7Models(vision: true)
            out.append(contentsOf: gqVision); out.append(contentsOf: gm); out.append(contentsOf: px)
            out.append(contentsOf: an); out.append(contentsOf: orv)
            out.append(contentsOf: l7v)          // Pollinations без ключа картинки не принимает (413)
        case .solverA:
            let ort = await openRouterModels(vision: false)
            let l7t = await llm7Models(vision: false)
            out.append(contentsOf: gqBig); out.append(contentsOf: gm); out.append(contentsOf: px)
            out.append(contentsOf: ort); out.append(contentsOf: l7t); out.append(contentsOf: pl)
        case .solverB:
            let ort = await openRouterModels(vision: false)
            let l7t = await llm7Models(vision: false)
            out.append(contentsOf: an); out.append(contentsOf: l7t); out.append(contentsOf: Array(px.reversed()))
            out.append(contentsOf: gm); out.append(contentsOf: ort)
            out.append(contentsOf: Array(gqBig.reversed()))
        case .arbiter:
            let ort = await openRouterModels(vision: false)
            let l7t = await llm7Models(vision: false)
            out.append(contentsOf: an); out.append(contentsOf: Array(gqBig.prefix(1))); out.append(contentsOf: px)
            out.append(contentsOf: gm); out.append(contentsOf: l7t)
            out.append(contentsOf: ort); out.append(contentsOf: Array(gqBig.dropFirst())); out.append(contentsOf: pl)
        }
        var seen = Set<String>()
        return out.filter { seen.insert($0).inserted }
    }

    // MARK: один запрос
    /// bare = только модель и сообщения: повтор, если сервис не принял дополнительные параметры.
    private func call(_ model: String, _ messages: [[String: Any]], effort: String?, maxTokens: Int, bare: Bool = false) async throws -> String {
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
                body["reasoning_effort"] = effort == "none" ? "low" : (effort ?? "medium")
            }
        case "gm:":
            req = URLRequest(url: URL(string: "https://generativelanguage.googleapis.com/v1beta/openai/chat/completions")!)
            req.setValue("Bearer \(gemKey)", forHTTPHeaderField: "Authorization")
            body["max_tokens"] = maxTokens
            body["response_format"] = ["type": "json_object"]
        case "or:":
            req = URLRequest(url: URL(string: "https://openrouter.ai/api/v1/chat/completions")!)
            req.setValue("Bearer \(orKey)", forHTTPHeaderField: "Authorization")
            req.setValue("Foxford Scanner", forHTTPHeaderField: "X-Title")
            body["max_tokens"] = maxTokens
        case "px:":
            // GPT-5/6 не принимают temperature и max_tokens — только max_completion_tokens
            req = URLRequest(url: URL(string: "https://gen.pollinations.ai/v1/chat/completions")!)
            req.setValue("Bearer \(pxKey)", forHTTPHeaderField: "Authorization")
            body["temperature"] = nil
            body["max_completion_tokens"] = min(8000, maxTokens * 2)
        case "an:":
            req = URLRequest(url: URL(string: "https://api.anthropic.com/v1/chat/completions")!)
            req.setValue("Bearer \(anKey)", forHTTPHeaderField: "Authorization")
            req.setValue(anKey, forHTTPHeaderField: "x-api-key")
            req.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
            body["max_tokens"] = maxTokens
        case "l7:":
            req = URLRequest(url: URL(string: "https://api.llm7.io/v1/chat/completions")!)
            req.setValue("Bearer \(l7Key)", forHTTPHeaderField: "Authorization")
            body["max_tokens"] = maxTokens
        default: // pl: — Pollinations, ~1 запрос в 15 с
            req = URLRequest(url: URL(string: "https://text.pollinations.ai/openai")!)
            body["referrer"] = "foxford-scanner"
        }
        if bare {
            body = ["model": name, "messages": messages]
            if provider == "an:" { body["max_tokens"] = maxTokens }   // у Claude обязателен
        }
        req.httpMethod = "POST"
        req.timeoutInterval = max(8, min(maxTokens > 4000 ? 45 : 35, timeLeft))
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("FoxfordScanner/1.8 (iPad)", forHTTPHeaderField: "User-Agent")
        req.httpBody = try JSONSerialization.data(withJSONObject: body)

        let data: Data, resp: URLResponse
        do {
            let r = try await Self.session.data(for: req)
            data = r.0; resp = r.1
        } catch let e as URLError {
            if e.code == .cancelled { throw e }
            if e.code == .timedOut {
                block(model, for: 90)                       // эта модель тормозит — следующая
            } else {
                blockProvider(provider, for: 300)           // сеть до сервиса не работает (часто нужен VPN)
                onOffline?(Self.providerName(model))
            }
            throw SolverError.offline(Self.providerName(model))
        }
        let http = resp as? HTTPURLResponse
        let code = http?.statusCode ?? 0
        let msg = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])
            .flatMap { ($0["error"] as? [String: Any])?["message"] as? String } ?? String(decoding: data.prefix(300), as: UTF8.self)
        if code == 402 && provider == "px:" {                     // бесплатные кредиты на сегодня кончились
            Self.record(model, http, ok: false, err: "кончились кредиты на сегодня")
            blockProvider(provider, for: 3 * 3600)
            onNote?("ChatGPT (Pollinations): кредиты кончились — пауза 3 ч")
            throw SolverError.limit(3 * 3600)
        }
        if code == 429 || (code == 403 && msg.lowercased().contains("quota")) {
            let wait = Self.limitWait(model, http, msg)
            Self.record(model, http, ok: false, err: "лимит")
            block(model, for: wait)
            onNote?("Лимит \(Self.providerName(model)) \(name): ждать \(Int(wait)) с")
            throw SolverError.limit(wait)
        }
        guard code == 200 else {
            Self.record(model, http, ok: false, err: "ошибка \(code)")
            throw SolverError.http(code, String(msg.prefix(140)))
        }
        Self.record(model, http, ok: true)
        guard let j = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let ch = (j["choices"] as? [[String: Any]])?.first,
              let content = (ch["message"] as? [String: Any])?["content"] as? String,
              !content.isEmpty else { throw SolverError.badReply }
        return content
    }

    /// Сколько ждать после лимита: по заголовку, по тексту «try again in 1m2s», суточный — до утра.
    private static func limitWait(_ model: String, _ http: HTTPURLResponse?, _ msg: String) -> Double {
        var wait = Double(http?.value(forHTTPHeaderField: "retry-after") ?? "") ?? 0
        if let r = msg.range(of: #"try again in ((\d+h)?(\d+m)?(\d+(\.\d+)?s)?)"#, options: .regularExpression) {
            wait = max(wait, duration(String(msg[r])))
        }
        let l = msg.lowercased()
        let daily = l.contains("per day") || l.contains("tpd") || l.contains("rpd") || l.contains("daily") || l.contains("quota")
        if daily { wait = max(wait, model.hasPrefix("gq:") ? 1800 : 3 * 3600) }
        if wait <= 0 { wait = model.hasPrefix("pl:") ? 16 : 30 }
        return min(wait, 6 * 3600)
    }

    private static func duration(_ s: String) -> Double {
        var total = 0.0
        let ns = s as NSString
        let re = try? NSRegularExpression(pattern: #"(\d+(?:\.\d+)?)(ms|h|m|s)"#)
        for m in re?.matches(in: s, range: NSRange(location: 0, length: ns.length)) ?? [] {
            let v = Double(ns.substring(with: m.range(at: 1))) ?? 0
            switch ns.substring(with: m.range(at: 2)) {
            case "ms": total += v / 1000
            case "h": total += v * 3600
            case "m": total += v * 60
            default: total += v
            }
        }
        return total
    }

    /// Пробует модели по очереди: лимит или сбой у одной — сразу следующая; у всех — короткое ожидание.
    private func callAny(_ models: [String], _ messages: [[String: Any]], effort: String?, maxTokens: Int) async throws -> ([String: Any], String) {
        guard !models.isEmpty else { throw SolverError.noKey }
        var last: Error = SolverError.allBusy
        for round in 0..<2 {
            for m in models where !blocked(m) {
                if Task.isCancelled { throw CancellationError() }
                if timeLeft < 6 { throw last }
                step("Спрашиваю \(Self.providerName(m))…")
                do {
                    let txt = try await call(m, messages, effort: effort, maxTokens: maxTokens)
                    if let obj = Self.json(txt) { return (obj, m) }
                    last = SolverError.badReply
                    block(m, for: 60)
                } catch SolverError.http(let c, let msg) where c == 400 || c == 422 {
                    // сервис не принял какой-то параметр — повтор с самым простым запросом
                    if let txt = try? await call(m, messages, effort: nil, maxTokens: maxTokens, bare: true), let obj = Self.json(txt) { return (obj, m) }
                    last = SolverError.http(c, msg)
                    block(m, for: 1800)
                } catch {
                    if error is CancellationError || (error as? URLError)?.code == .cancelled { throw error }
                    last = error
                    if case SolverError.http(let c, _) = error {
                        if c == 404 || c == 400 || c == 415 { block(m, for: 3600) }       // модели нет / не принимает такой запрос
                        else if c == 401 { blockProvider(String(m.prefix(3)), for: 3600) } // неверный ключ
                        else if c == 403 {
                            blockProvider(String(m.prefix(3)), for: 1800)
                            onOffline?(Self.providerName(m))                              // страна/доступ — нужен VPN
                        }
                        else if c == 402 { block(m, for: 3 * 3600) }
                        else { block(m, for: 45) }
                    }
                }
            }
            // все заняты: ждём, только если какой-то лимит скоро кончится
            if round == 0, timeLeft > 25 { try await Task.sleep(nanoseconds: 6_000_000_000) } else { break }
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
        step("Читаю задание…")
        let models = await chain(.vision)
        let res = try await callAny(models, msgs, effort: "none", maxTokens: 1500)
        let j = res.0, who = res.1
        onNote?("Условие прочитал: \(who)")
        var r = SolveResult(task: (j["task"] as? Bool) ?? false)
        r.subject = j["subject"] as? String ?? ""
        r.statement = j["statement"] as? String ?? ""
        r.key = j["key"] as? String ?? r.statement
        let fields = (j["fields"] as? [Any])?.map { "\($0)" } ?? ["ответ"]
        if r.statement.isEmpty { r.task = false }
        return (r, fields.isEmpty ? ["ответ"] : fields, j["difficulty"] as? String ?? "medium")
    }

    private func solve(_ r: SolveResult, _ fields: [String], models: [String], effort: String, hint: String = "", tag: String) async -> [String]? {
        let f = fields.enumerated().map { "\($0.offset + 1)) \($0.element)" }.joined(separator: "\n")
        let user = "Предмет: \(r.subject)\nУсловие:\n\(r.statement)\n\nПоля для ответа (\(fields.count)):\n\(f)" + (hint.isEmpty ? "" : "\n\n\(hint)")
        let msgs: [[String: Any]] = [["role": "system", "content": Self.solvePrompt], ["role": "user", "content": user]]
        guard let res = try? await callAny(models, msgs, effort: effort, maxTokens: effort == "high" ? 5000 : 3000) else { return nil }
        let j = res.0, who = res.1
        var a = ((j["answers"] as? [Any]) ?? (j["answer"].map { [$0] } ?? [])).map { "\($0)".trimmingCharacters(in: .whitespacesAndNewlines) }
        if a.count > fields.count { a = Array(a.prefix(fields.count)) }
        guard a.count == fields.count, !a.contains(where: { $0.isEmpty }) else { return nil }
        onNote?("\(tag): \(who) → \(a.joined(separator: " | "))")
        return a
    }

    func run(jpegBase64: String) async throws -> SolveResult {
        guard s.hasSolver else { throw SolverError.noKey }
        guard s.hasVision else { throw SolverError.noVision }
        deadline = Date().addingTimeInterval(120)                // дольше двух минут не ждём
        let (first, fields, diff) = try await read(jpegBase64: jpegBase64)
        var r = first
        guard r.task else { return r }
        let effort = diff == "hard" ? "high" : (diff == "easy" ? "low" : "medium")
        let chainA = await chain(.solverA)
        let chainB = await chain(.solverB)
        step("Решаю…")

        // А и Б параллельно; когда один ответил, второго ждём не дольше 20 с
        var sa: [String]?, sb: [String]?
        let task = r
        await withTaskGroup(of: (Int, [String]?).self) { g in
            g.addTask { (0, await self.solve(task, fields, models: chainA, effort: effort, tag: "Решатель А")) }
            if !chainB.isEmpty {
                g.addTask { (1, await self.solve(task, fields, models: chainB, effort: effort, tag: "Решатель Б")) }
            }
            var waiting = chainB.isEmpty ? 1 : 2
            var timerStarted = false
            while let res = await g.next() {
                let (i, v) = res
                if i == 0 { sa = v; waiting -= 1 } else if i == 1 { sb = v; waiting -= 1 }
                if waiting == 0 || i == 8 { break }
                if v != nil && !timerStarted {
                    timerStarted = true
                    g.addTask { try? await Task.sleep(nanoseconds: 20_000_000_000); return (8, nil) }
                }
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
        let z = await solve(r, fields, models: await chain(.arbiter), effort: "high", hint: hint, tag: "Арбитр")
        var final: [String] = []
        for i in 0..<x.count {
            if Self.norm(x[i]) == Self.norm(y[i]) { final.append(x[i]) } else { final.append(z?[i] ?? x[i]) }
        }
        r.answers = final
        r.checked = z != nil
        return r
    }
}
