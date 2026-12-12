import SwiftUI
import ReplayKit

struct ContentView: View {
    var body: some View {
        TabView {
            ScannerView().tabItem { Label("Сканер", systemImage: "viewfinder") }
            HistoryView().tabItem { Label("Ответы", systemImage: "list.bullet.rectangle") }
            SettingsView().tabItem { Label("Настройки", systemImage: "gearshape") }
        }
        .tint(.white)
    }
}

// MARK: - Кнопка системной трансляции экрана (выбирает наше расширение)
struct BroadcastButton: UIViewRepresentable {
    func makeUIView(context: Context) -> RPSystemBroadcastPickerView {
        let v = RPSystemBroadcastPickerView(frame: CGRect(x: 0, y: 0, width: 80, height: 80))
        v.preferredExtension = (Bundle.main.bundleIdentifier ?? "com.foxfordsoft.scanner") + ".broadcast"
        v.showsMicrophoneButton = false
        if let b = v.subviews.compactMap({ $0 as? UIButton }).first {
            b.imageView?.tintColor = .black
            b.setImage(UIImage(systemName: "record.circle", withConfiguration: UIImage.SymbolConfiguration(pointSize: 44, weight: .regular)), for: .normal)
        }
        return v
    }
    func updateUIView(_ uiView: RPSystemBroadcastPickerView, context: Context) {}
}

struct ScannerView: View {
    @State private var status = History.status()
    @State private var last = History.load().first
    @State private var settings = Settings.load()
    @State private var linked = false
    @State private var tick = 0
    private let timer = Timer.publish(every: 1, on: .main, in: .common).autoconnect()

    var body: some View {
        ZStack {
            LinearGradient(colors: [Color(white: 0.16), Color(white: 0.05)], startPoint: .top, endPoint: .bottom).ignoresSafeArea()
            ScrollView {
                VStack(spacing: 22) {
                    Text("Foxford Scanner").font(.system(size: 40, weight: .heavy, design: .rounded)).padding(.top, 30)
                    Text("Включите трансляцию экрана — приложение само заметит новое задание, решит его и пришлёт короткий ответ.")
                        .multilineTextAlignment(.center).foregroundStyle(.secondary).frame(maxWidth: 520)
                    ZStack {
                        Circle().fill(.white).frame(width: 150, height: 150).shadow(color: .white.opacity(0.25), radius: 30)
                        BroadcastButton().frame(width: 150, height: 150)
                    }
                    Text("Нажмите круг → «Начать трансляцию»").font(.headline)
                    if !settings.hasSolver {
                        Label("Вставьте ключ Groq или включите «GPT без ключа» в «Настройках»", systemImage: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                    }
                    if linked {
                        Label("Связь с трансляцией есть", systemImage: "link").font(.caption).foregroundStyle(.green)
                    }
                    if !status.isEmpty {
                        Text(status).font(.callout).padding(.horizontal, 16).padding(.vertical, 10)
                            .background(.white.opacity(0.08), in: Capsule())
                    }
                    if let last { AnswerCard(item: last).frame(maxWidth: 560) }
                    VStack(alignment: .leading, spacing: 8) {
                        Text("Как пользоваться").font(.headline)
                        Text("1. Нажмите белый круг и «Начать трансляцию». Вверху появится красный индикатор.")
                        Text("2. Перейдите в Фоксфорд и откройте задание.")
                        Text("3. Через 10–30 секунд ответ придёт уведомлением, в Telegram и на iPhone (ntfy).")
                        Text("4. Остановить: нажмите на красный индикатор вверху экрана.")
                    }.font(.callout).foregroundStyle(.secondary).frame(maxWidth: 560, alignment: .leading)
                }.padding(24)
            }
        }
        .onReceive(timer) { _ in
            settings = Settings.load()
            let s = settings
            Task {
                // локальный канал: отдаём настройки расширению и забираем статус и ответы
                if let st = await LinkClient.state() {
                    if !st.hasSettings || tick % 5 == 0 { await LinkClient.push(s) }
                    History.merge(st.history)
                    if !st.status.isEmpty { History.setStatus(st.status) }
                    linked = true
                } else {
                    linked = false
                }
                tick += 1
                status = History.status()
                last = History.load().first
            }
        }
    }
}

struct AnswerCard: View {
    let item: Solved
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(item.subject.isEmpty ? "Задача" : item.subject).font(.headline)
                if item.checked { Text("✓ проверено").font(.caption.bold()).foregroundStyle(.green) }
                Spacer()
                Text(item.date, style: .time).font(.caption).foregroundStyle(.secondary)
                Text("· \(Int(item.seconds)) с").font(.caption).foregroundStyle(.secondary)
            }
            Text(item.statement).font(.footnote).foregroundStyle(.secondary).lineLimit(3)
            ForEach(Array(item.answers.enumerated()), id: \.offset) { i, a in
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    if item.answers.count > 1 { Text("\(i + 1))").foregroundStyle(.secondary) }
                    Text(a).font(.system(.title3, design: .rounded).weight(.bold)).textSelection(.enabled)
                }
            }
        }
        .padding(16).frame(maxWidth: .infinity, alignment: .leading)
        .background(.white.opacity(0.07), in: RoundedRectangle(cornerRadius: 18))
    }
}

struct HistoryView: View {
    @State private var items = History.load()
    var body: some View {
        NavigationStack {
            List {
                if items.isEmpty { Text("Пока пусто — включите сканирование").foregroundStyle(.secondary) }
                ForEach(items) { AnswerCard(item: $0).listRowBackground(Color.clear) }
            }
            .navigationTitle("Ответы · \(items.count)")
            .toolbar { Button("Очистить") { History.clear(); items = [] } }
            .refreshable { items = History.load() }
            .onAppear { items = History.load() }
        }
    }
}

struct SettingsView: View {
    @State private var s = Settings.load()
    @State private var note = ""
    var body: some View {
        NavigationStack {
            Form {
                Section {
                    SecureField("gsk_…", text: $s.groqKey).textInputAutocapitalization(.never).autocorrectionDisabled()
                } header: { Text("Ключ Groq") } footer: { Text("Основной ИИ. Бесплатно на console.groq.com/keys (нужен VPN).") }
                Section {
                    Toggle("GPT без ключа (Pollinations)", isOn: $s.keyless)
                    SecureField("Ключ OpenRouter (sk-or-…)", text: $s.openRouterKey).textInputAutocapitalization(.never).autocorrectionDisabled()
                } header: { Text("Запасные ИИ") } footer: { Text("Включаются сами, когда у Groq лимит. OpenRouter — бесплатные модели :free, ключ на openrouter.ai/keys.") }
                Section("Telegram") {
                    Toggle("Отправлять в Telegram", isOn: $s.sendTelegram)
                    SecureField("Токен бота", text: $s.tgToken).textInputAutocapitalization(.never).autocorrectionDisabled()
                    TextField("Chat ID", text: $s.tgChat).keyboardType(.numbersAndPunctuation)
                }
                Section {
                    Toggle("Отправлять на iPhone", isOn: $s.sendNtfy)
                    TextField("foxford-…", text: $s.ntfyTopic).textInputAutocapitalization(.never).autocorrectionDisabled()
                } header: { Text("Приложение ntfy на iPhone") } footer: { Text("Тот же канал, что в Foxford Soft на ноутбуке.") }
                Section("Сканирование") {
                    Toggle("Уведомление на iPad", isOn: $s.notify)
                    Stepper("Ждать после смены страницы: \(s.settleSeconds, specifier: "%.1f") с", value: $s.settleSeconds, in: 0.5...3, step: 0.5)
                }
                Section {
                    Button("Сохранить") {
                        s.save(); note = "Сохранено ✓"
                        let v = s
                        Task { await LinkClient.push(v) }
                    }
                    Button("Отправить проверочный ответ") {
                        s.save()
                        Task {
                            var r = SolveResult(task: true); r.subject = "Проверка"; r.answers = ["Foxford Scanner работает ✅"]; r.checked = true
                            await Notifier.send(r, settings: s)
                            note = "Отправлено — проверьте Telegram и iPhone"
                        }
                    }
                    if !note.isEmpty { Text(note).foregroundStyle(.secondary) }
                }
                Section("Связь с трансляцией") {
                    Text(Shared.groupInUse.map { "Общая папка: \($0) ✓" } ?? "Общей папки нет — настройки передаются трансляции напрямую, пока приложение открыто")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            }
            .navigationTitle("Настройки")
            .onDisappear { s.save() }
        }
    }
}
