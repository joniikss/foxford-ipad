import Foundation
import Network

/// Локальный канал между приложением и расширением трансляции на 127.0.0.1.
/// Работает при любой подписи: расширение слушает порт, приложение (пока открыто)
/// отдаёт ему настройки и забирает статус и новые ответы.
enum LocalLink {
    static let port: UInt16 = 47_811

    struct Snapshot: Codable {
        var status: String
        var history: [Solved]
        var hasSettings: Bool
        var log: [String]? = nil      // последние события расширения (для экрана «Диагностика»)
        var frames: Int? = nil        // сколько кадров пришло с начала трансляции
        var limits: [LimitRow]? = nil // остаток лимитов по каждой нейросети
    }
}

/// Строка экрана «Лимиты»: одна нейросеть.
struct LimitRow: Codable, Identifiable, Equatable {
    var id: String            // префикс провайдера, например "gq:"
    var name: String
    var state: Int            // 0 работает, 1 пауза (лимит), 2 нет ключа / выключено, 3 ошибка
    var main: String          // главное: сколько осталось
    var detail: String        // модель, сброс, паузы
    var used: Int             // запросов сегодня
    var fraction: Double?     // доля оставшегося 0…1, если известна
}

/// Сервер внутри расширения.
final class LinkServer {
    private var listener: NWListener?
    private let q = DispatchQueue(label: "foxford.link")
    var onSettings: ((Settings) -> Void)?
    /// Приложение опросило трансляцию; fg = оно сейчас открыто на весь экран.
    var onPoll: ((Bool) -> Void)?
    var snapshot: () -> LocalLink.Snapshot = { .init(status: "", history: [], hasSettings: false) }

    func start() {
        guard listener == nil, let port = NWEndpoint.Port(rawValue: LocalLink.port) else { return }
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = NWEndpoint.hostPort(host: "127.0.0.1", port: port)
        params.allowLocalEndpointReuse = true
        guard let l = try? NWListener(using: params) else { return }
        l.newConnectionHandler = { [weak self] c in self?.handle(c) }
        l.start(queue: q)
        listener = l
    }

    func stop() { listener?.cancel(); listener = nil }

    private func handle(_ c: NWConnection) {
        c.start(queue: q)
        var buf = Data()
        func readMore() {
            c.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, done, err in
                if let data { buf.append(data) }
                if let req = Self.parse(buf) {
                    self?.respond(c, req.method, req.path, req.body)
                } else if done || err != nil || buf.count > 1_000_000 {
                    c.cancel()
                } else {
                    readMore()
                }
            }
        }
        readMore()
    }

    /// Возвращает запрос, когда пришли заголовки и всё тело.
    private static func parse(_ d: Data) -> (method: String, path: String, body: Data)? {
        guard let sep = d.range(of: Data("\r\n\r\n".utf8)),
              let head = String(data: d[..<sep.lowerBound], encoding: .utf8) else { return nil }
        let lines = head.components(separatedBy: "\r\n")
        let first = (lines.first ?? "").split(separator: " ")
        guard first.count >= 2 else { return nil }
        var length = 0
        for l in lines.dropFirst() {
            let p = l.split(separator: ":", maxSplits: 1)
            if p.count == 2, p[0].lowercased() == "content-length" { length = Int(p[1].trimmingCharacters(in: .whitespaces)) ?? 0 }
        }
        let body = d[sep.upperBound...]
        guard body.count >= length else { return nil }
        return (String(first[0]), String(first[1]), Data(body.prefix(length)))
    }

    private func respond(_ c: NWConnection, _ method: String, _ path: String, _ body: Data) {
        var out = Data("{}".utf8)
        if method == "POST", path == "/settings", let s = try? JSONDecoder().decode(Settings.self, from: body) {
            onSettings?(s)
        } else if path.hasPrefix("/state") {
            onPoll?(path.contains("fg=1"))
            if let d = try? JSONEncoder().encode(snapshot()) { out = d }
        }
        var head = "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nConnection: close\r\n"
        head += "Content-Length: \(out.count)\r\n\r\n"
        c.send(content: Data(head.utf8) + out, completion: .contentProcessed { _ in c.cancel() })
    }
}

/// Клиент в приложении.
enum LinkClient {
    private static let session: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.timeoutIntervalForRequest = 1.5
        return URLSession(configuration: c)
    }()
    private static var base: String { "http://127.0.0.1:\(LocalLink.port)" }

    static func push(_ s: Settings) async {
        guard let url = URL(string: base + "/settings"), let body = try? JSONEncoder().encode(s) else { return }
        var r = URLRequest(url: url)
        r.httpMethod = "POST"
        r.httpBody = body
        r.setValue("application/json", forHTTPHeaderField: "Content-Type")
        _ = try? await session.data(for: r)
    }

    /// fg: приложение сейчас активно и занимает весь экран (тогда трансляция не тратит лимиты на него самого).
    static func state(fg: Bool) async -> LocalLink.Snapshot? {
        guard let url = URL(string: base + "/state?fg=" + (fg ? "1" : "0")),
              let res = try? await session.data(from: url) else { return nil }
        return try? JSONDecoder().decode(LocalLink.Snapshot.self, from: res.0)
    }
}
