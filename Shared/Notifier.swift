import Foundation
import UserNotifications

/// Отправка готового ответа: уведомление на iPad, Telegram, ntfy (приложение на iPhone).
enum Notifier {
    static func text(_ r: SolveResult) -> String {
        r.answers.count > 1 ? r.answers.enumerated().map { "\($0.offset + 1)) \($0.element)" }.joined(separator: "\n")
                            : (r.answers.first ?? "")
    }

    static func send(_ r: SolveResult, settings s: Settings) async {
        let body = text(r)
        let title = (r.checked ? "✅ " : "") + (r.subject.isEmpty ? "Ответ" : r.subject)
        if s.notify {
            let c = UNMutableNotificationContent()
            c.title = title
            c.body = body
            c.sound = .default
            try? await UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: UUID().uuidString, content: c, trigger: nil))
        }
        if s.sendTelegram, !s.tgToken.isEmpty, !s.tgChat.isEmpty,
           let url = URL(string: "https://api.telegram.org/bot\(s.tgToken)/sendMessage") {
            await post(url, ["chat_id": s.tgChat, "text": "\(title)\n\(body)"])
        }
        if s.sendNtfy, !s.ntfyTopic.isEmpty, let url = URL(string: "https://ntfy.sh") {
            await post(url, ["topic": s.ntfyTopic, "title": title, "message": body, "priority": 4])
        }
    }

    static func post(_ url: URL, _ json: [String: Any]) async {
        var req = URLRequest(url: url)
        req.timeoutInterval = 12          // без VPN Telegram может не открываться — не держим ответ
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try? JSONSerialization.data(withJSONObject: json)
        _ = try? await URLSession.shared.data(for: req)
    }
}
