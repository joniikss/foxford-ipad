import Foundation
import UIKit

/// Общие настройки и история для приложения и расширения трансляции.
/// Каналов три, используется первый работающий:
/// 1) App Group — её точное имя берётся из профиля подписи (Sideloadly/AltStore переименовывают группу);
/// 2) именованный буфер обмена;
/// 3) локальный канал 127.0.0.1 (LocalLink): приложение само передаёт настройки работающему расширению.
enum Shared {
    static var mainBundleID: String {
        let id = Bundle.main.bundleIdentifier ?? "com.foxfordsoft.scanner"
        return id.hasSuffix(".broadcast") ? String(id.dropLast(".broadcast".count)) : id
    }

    /// Группы из embedded.mobileprovision (то, что реально выдала подпись) + запасные имена.
    static let groupIDs: [String] = {
        var out: [String] = []
        if let url = Bundle.main.url(forResource: "embedded", withExtension: "mobileprovision"),
           let raw = try? Data(contentsOf: url),
           let s = String(data: raw, encoding: .isoLatin1),
           let a = s.range(of: "<?xml"), let b = s.range(of: "</plist>"),
           let xml = s[a.lowerBound..<b.upperBound].data(using: .isoLatin1),
           let plist = try? PropertyListSerialization.propertyList(from: xml, format: nil) as? [String: Any],
           let ent = plist["Entitlements"] as? [String: Any],
           let groups = ent["com.apple.security.application-groups"] as? [String] {
            out += groups.filter { !$0.contains("*") }
        }
        for g in ["group." + mainBundleID, "group.com.foxfordsoft.scanner"] where !out.contains(g) { out.append(g) }
        return out
    }()

    static let groupInUse: String? = groupIDs.first {
        FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: $0) != nil
    }

    static var defaults: UserDefaults? { groupInUse.flatMap { UserDefaults(suiteName: $0) } }

    /// Своё хранилище цели — на случай, когда общего канала нет вовсе.
    private static let own = UserDefaults.standard

    private static func board(_ name: String) -> UIPasteboard? {
        UIPasteboard(name: UIPasteboard.Name(mainBundleID + ".fs." + name), create: true)
    }

    static func save(_ key: String, _ data: Data) {
        own.set(data, forKey: key)
        defaults?.set(data, forKey: key)
        board(key)?.setData(data, forPasteboardType: "public.data")
    }

    /// Сначала общий канал, потом буфер обмена, потом своё хранилище.
    static func load(_ key: String) -> Data? {
        if let d = defaults?.data(forKey: key) { return d }
        if let d = board(key)?.data(forPasteboardType: "public.data") { return d }
        return own.data(forKey: key)
    }
}

struct Settings: Codable, Equatable {
    var groqKey = ""
    var openRouterKey = ""
    var geminiKey = ""          // Google AI Studio — бесплатный ключ
    var pollinationsKey = ""    // enter.pollinations.ai — бесплатные ежедневные кредиты на ChatGPT (GPT)
    var claudeKey = ""          // console.anthropic.com — платный, по желанию
    var llm7Key = ""            // token.llm7.io — бесплатный токен (без него LLM7 теперь отвечает 401)
    var keyless = true          // LLM7 и Pollinations: ИИ без ключа как запасной вариант
    var tgToken = ""
    var tgChat = ""
    var ntfyTopic = ""
    var sendTelegram = true
    var sendNtfy = true
    var notify = true
    var settleSeconds = 1.0

    init() {}

    /// Старые сохранённые настройки без новых полей тоже читаются.
    init(from d: Decoder) throws {
        let c = try d.container(keyedBy: CodingKeys.self)
        groqKey = (try? c.decode(String.self, forKey: .groqKey)) ?? ""
        openRouterKey = (try? c.decode(String.self, forKey: .openRouterKey)) ?? ""
        geminiKey = (try? c.decode(String.self, forKey: .geminiKey)) ?? ""
        pollinationsKey = (try? c.decode(String.self, forKey: .pollinationsKey)) ?? ""
        claudeKey = (try? c.decode(String.self, forKey: .claudeKey)) ?? ""
        llm7Key = (try? c.decode(String.self, forKey: .llm7Key)) ?? ""
        keyless = (try? c.decode(Bool.self, forKey: .keyless)) ?? true
        tgToken = (try? c.decode(String.self, forKey: .tgToken)) ?? ""
        tgChat = (try? c.decode(String.self, forKey: .tgChat)) ?? ""
        ntfyTopic = (try? c.decode(String.self, forKey: .ntfyTopic)) ?? ""
        sendTelegram = (try? c.decode(Bool.self, forKey: .sendTelegram)) ?? true
        sendNtfy = (try? c.decode(Bool.self, forKey: .sendNtfy)) ?? true
        notify = (try? c.decode(Bool.self, forKey: .notify)) ?? true
        settleSeconds = (try? c.decode(Double.self, forKey: .settleSeconds)) ?? 1.0
    }

    /// Есть ли хоть один ИИ, которым можно решать.
    var hasSolver: Bool {
        let t = CharacterSet.whitespacesAndNewlines
        return !groqKey.trimmingCharacters(in: t).isEmpty || !openRouterKey.trimmingCharacters(in: t).isEmpty
            || !geminiKey.trimmingCharacters(in: t).isEmpty || !pollinationsKey.trimmingCharacters(in: t).isEmpty
            || !claudeKey.trimmingCharacters(in: t).isEmpty || !llm7Key.trimmingCharacters(in: t).isEmpty || keyless
    }
    /// Есть ли ИИ, который умеет читать снимок экрана. Pollinations без ключа картинки не принимает (лимит 16 000 символов).
    var hasVision: Bool {
        let t = CharacterSet.whitespacesAndNewlines
        return [groqKey, geminiKey, pollinationsKey, openRouterKey, claudeKey, llm7Key]
            .contains { !$0.trimmingCharacters(in: t).isEmpty }
    }
    var isEmpty: Bool { self == Settings() }

    static func load() -> Settings {
        guard let d = Shared.load("settings"), let s = try? JSONDecoder().decode(Settings.self, from: d) else { return Settings() }
        return s
    }
    func save() { if let d = try? JSONEncoder().encode(self) { Shared.save("settings", d) } }
}

struct Solved: Codable, Identifiable, Equatable {
    var id = UUID()
    var date = Date()
    var subject: String
    var statement: String
    var answers: [String]
    var seconds: Double
    var checked: Bool
}

enum History {
    static func load() -> [Solved] {
        guard let d = Shared.load("history"), let h = try? JSONDecoder().decode([Solved].self, from: d) else { return [] }
        return h
    }
    static func save(_ h: [Solved]) {
        if let d = try? JSONEncoder().encode(Array(h.prefix(200))) { Shared.save("history", d) }
    }
    static func add(_ s: Solved) {
        var h = load()
        h.insert(s, at: 0)
        save(h)
    }
    /// Добавляет ответы, пришедшие от расширения по локальному каналу.
    static func merge(_ items: [Solved]) {
        var h = load()
        let have = Set(h.map(\.id))
        let new = items.filter { !have.contains($0.id) }
        guard !new.isEmpty else { return }
        h = (new + h).sorted { $0.date > $1.date }
        save(h)
    }
    static func clear() { Shared.save("history", Data("[]".utf8)) }

    /// Состояние трансляции, которое показывает приложение («идёт сканирование», последняя ошибка).
    static func setStatus(_ text: String) { Shared.save("status", Data(text.utf8)) }
    static func status() -> String { Shared.load("status").flatMap { String(data: $0, encoding: .utf8) } ?? "" }
}
