import SwiftUI
import ReplayKit

// MARK: - Общее состояние: связь с трансляцией, статус, журнал
@MainActor
final class LinkModel: ObservableObject {
    @Published var linked = false
    @Published var status = History.status()
    @Published var history = History.load()
    @Published var log: [String] = []
    @Published var frames = 0
    private var tick = 0
    private var timer: Timer?

    init() {
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            Task { @MainActor in await self?.poll() }
        }
    }

    func poll() async {
        let s = Settings.load()
        if let st = await LinkClient.state() {
            if !st.hasSettings || tick % 5 == 0 { await LinkClient.push(s) }
            History.merge(st.history)
            if !st.status.isEmpty { History.setStatus(st.status) }
            log = st.log ?? []
            frames = st.frames ?? 0
            if !linked { withAnimation(Theme.spring) { linked = true } }
        } else if linked {
            withAnimation(Theme.spring) { linked = false }
        }
        tick += 1
        let newStatus = History.status()
        if newStatus != status { withAnimation(Theme.spring) { status = newStatus } }
        let h = History.load()
        if h.first?.id != history.first?.id || h.count != history.count { withAnimation(Theme.spring) { history = h } }
    }
}

enum AppTab: Int, CaseIterable {
    case scanner, answers, settings
    var title: String { ["Сканер", "Ответы", "Настройки"][rawValue] }
    var symbol: String { ["viewfinder", "text.bubble.fill", "gearshape.fill"][rawValue] }
    var color: Color { [Theme.orange, Theme.violet, Color(white: 0.45)][rawValue] }
}

struct ContentView: View {
    @StateObject private var model = LinkModel()
    @State private var tab: AppTab = .scanner
    @Namespace private var ns

    var body: some View {
        ZStack(alignment: .bottom) {
            WaveBackground()
            Group {
                switch tab {
                case .scanner: ScannerView()
                case .answers: HistoryView()
                case .settings: SettingsView()
                }
            }
            .environmentObject(model)
            .transition(.asymmetric(insertion: .opacity.combined(with: .scale(scale: 0.97)), removal: .opacity))
            .id(tab)
            .padding(.bottom, 84)

            tabBar
        }
        .preferredColorScheme(.dark)
    }

    private var tabBar: some View {
        HStack(spacing: 6) {
            ForEach(AppTab.allCases, id: \.self) { t in
                Button {
                    withAnimation(Theme.spring) { tab = t }
                } label: {
                    HStack(spacing: 10) {
                        IconTile(symbol: t.symbol, color: t.color, size: 28)
                        Text(t.title).font(.system(size: 15, weight: .semibold))
                    }
                    .padding(.horizontal, 14).frame(height: 50)
                    .background {
                        if tab == t {
                            RoundedRectangle(cornerRadius: 18, style: .continuous)
                                .fill(LinearGradient(colors: [.white.opacity(0.2), .white.opacity(0.07)], startPoint: .top, endPoint: .bottom))
                                .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).strokeBorder(.white.opacity(0.25), lineWidth: 0.8))
                                .matchedGeometryEffect(id: "sel", in: ns)
                        }
                    }
                }
                .buttonStyle(SpringButton())
                .foregroundStyle(.white)
            }
        }
        .padding(7)
        .glass(26)
        .padding(.bottom, 14)
    }
}

// MARK: - Системная кнопка трансляции (прозрачная, поверх нашей красивой кнопки)
struct BroadcastButton: UIViewRepresentable {
    func makeUIView(context: Context) -> RPSystemBroadcastPickerView {
        let v = RPSystemBroadcastPickerView(frame: CGRect(x: 0, y: 0, width: 180, height: 180))
        v.preferredExtension = (Bundle.main.bundleIdentifier ?? "com.foxfordsoft.scanner") + ".broadcast"
        v.showsMicrophoneButton = false
        v.backgroundColor = .clear
        for b in v.subviews.compactMap({ $0 as? UIButton }) {
            b.setImage(UIImage(), for: .normal)
            b.imageView?.tintColor = .clear
            b.frame = v.bounds
            b.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        }
        return v
    }
    func updateUIView(_ uiView: RPSystemBroadcastPickerView, context: Context) {}
}

// MARK: - Сканер
struct ScannerView: View {
    @EnvironmentObject var model: LinkModel
    @State private var settings = Settings.load()
    @State private var spin = false
    @State private var breathe = false
    @State private var appeared = false

    private var live: Bool { model.linked }
    private var statusColor: Color {
        let st = model.status
        if st.hasPrefix("Ошибка") || st.hasPrefix("Нет ни одного") || st.hasPrefix("ИИ не ответил") { return Theme.red }
        if ["Разбираю", "Жду настройки", "Читаю", "Спрашиваю", "Решаю", "Ответы разошлись", "Открыт Foxford"].contains(where: { st.hasPrefix($0) }) { return Theme.orange }
        return live ? Theme.green : Color.white.opacity(0.4)
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 22) {
                header
                    .opacity(appeared ? 1 : 0).offset(y: appeared ? 0 : -14)
                recordButton
                    .opacity(appeared ? 1 : 0).scaleEffect(appeared ? 1 : 0.85)
                statusPill
                if !settings.hasSolver {
                    Label("Нет ИИ: вставьте ключ Groq или включите «ИИ без ключа» в настройках", systemImage: "exclamationmark.triangle.fill")
                        .font(.callout.weight(.semibold)).foregroundStyle(Theme.orange)
                        .padding(14).glass(18)
                }
                if let last = model.history.first {
                    VStack(alignment: .leading, spacing: 10) {
                        Text("Последний ответ").font(.headline).foregroundStyle(Theme.text2)
                        AnswerCard(item: last)
                            .id(last.id)
                            .transition(.asymmetric(insertion: .move(edge: .top).combined(with: .opacity), removal: .opacity))
                    }
                    .frame(maxWidth: 600)
                }
                howTo.opacity(appeared ? 1 : 0)
            }
            .padding(24)
            .frame(maxWidth: .infinity)
        }
        .onAppear {
            settings = Settings.load()
            withAnimation(.spring(response: 0.7, dampingFraction: 0.75)) { appeared = true }
        }
    }

    private var header: some View {
        HStack(spacing: 14) {
            FoxLogo(size: 62)
            VStack(alignment: .leading, spacing: 2) {
                Text("Foxford Scanner").font(.system(size: 34, weight: .heavy, design: .rounded))
                Text("Видит задание на экране и присылает ответ").font(.subheadline).foregroundStyle(Theme.text2)
            }
        }
        .padding(.top, 18)
    }

    private var recordButton: some View {
        ZStack {
            // волны вокруг, когда трансляция идёт
            ForEach(0..<3) { i in
                Circle()
                    .stroke(Theme.accent.opacity(0.6), lineWidth: 2)
                    .frame(width: 190, height: 190)
                    .scaleEffect(live && breathe ? 1.7 : 1)
                    .opacity(live && breathe ? 0 : (live ? 0.8 : 0))
                    .animation(live ? .easeOut(duration: 2.4).repeatForever(autoreverses: false).delay(Double(i) * 0.8) : .default,
                               value: breathe)
            }
            // вращающееся кольцо
            Circle()
                .trim(from: 0, to: 0.72)
                .stroke(AngularGradient(colors: [Theme.accent2, Theme.accent, Color(white: 0.35), Theme.accent2], center: .center),
                        style: StrokeStyle(lineWidth: 5, lineCap: .round))
                .frame(width: 206, height: 206)
                .rotationEffect(.degrees(spin ? 360 : 0))
                .animation(.linear(duration: live ? 2.2 : 6).repeatForever(autoreverses: false), value: spin)
                .opacity(0.9)
            Circle()
                .fill(.ultraThinMaterial)
                .overlay(Circle().fill(RadialGradient(colors: [.white.opacity(0.22), .clear], center: .topLeading, startRadius: 0, endRadius: 200)))
                .overlay(Circle().strokeBorder(.white.opacity(0.35), lineWidth: 1))
                .frame(width: 186, height: 186)
                .shadow(color: Theme.accent.opacity(live ? 0.55 : 0.2), radius: live ? 40 : 22)
            VStack(spacing: 8) {
                ZStack {
                    Circle().fill(LinearGradient(colors: live ? [Color(red: 1, green: 0.38, blue: 0.35), Color(red: 0.85, green: 0.2, blue: 0.3)] : [Theme.accent2, Theme.accent], startPoint: .topLeading, endPoint: .bottomTrailing))
                        .frame(width: 74, height: 74)
                        .scaleEffect(live ? (breathe ? 0.92 : 1.05) : 1)
                        .animation(live ? .easeInOut(duration: 1.2).repeatForever(autoreverses: true) : .default, value: breathe)
                    if live {
                        RoundedRectangle(cornerRadius: 6).fill(.white).frame(width: 24, height: 24)
                    } else {
                        Circle().fill(Color(red: 0.9, green: 0.25, blue: 0.3)).frame(width: 26, height: 26)
                    }
                }
                Text(live ? "Идёт сканирование" : "Начать").font(.system(size: 15, weight: .bold, design: .rounded))
            }
            .allowsHitTesting(false)
            BroadcastButton().frame(width: 186, height: 186).clipShape(Circle())
        }
        .frame(height: 260)
        .onAppear { spin = true; breathe = true }
    }

    private var statusPill: some View {
        HStack(spacing: 12) {
            PulseDot(color: statusColor, active: live)
            VStack(alignment: .leading, spacing: 2) {
                Text(live ? "Трансляция на связи" : "Трансляция выключена").font(.system(size: 14, weight: .semibold))
                Text(model.status.isEmpty ? "Нажмите круг → «Начать трансляцию»" : model.status)
                    .font(.system(size: 13)).foregroundStyle(Theme.text2).lineLimit(2)
                    .contentTransition(.opacity)
            }
            Spacer(minLength: 0)
            if live && model.frames > 0 {
                Text("\(model.frames) кадр.").font(.caption2.monospacedDigit()).foregroundStyle(Theme.text2)
            }
        }
        .padding(.horizontal, 16).padding(.vertical, 12)
        .frame(maxWidth: 600)
        .glass(20)
    }

    private var howTo: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Как пользоваться").font(.headline)
            step("record.circle", Theme.orange, "Нажмите круг и «Начать трансляцию». Придёт уведомление «Сканирование включено».")
            step("doc.text.magnifyingglass", Theme.violet, "Перейдите в Фоксфорд и откройте задание — пока открыт Foxford Scanner, экран не разбирается. Ответ через 10–60 секунд.")
            step("bell.badge.fill", Theme.pink, "Ответ придёт уведомлением, в Telegram и на iPhone.")
            step("stop.circle", Color(white: 0.45), "Остановить — красный индикатор вверху экрана.")
        }
        .padding(20).frame(maxWidth: 600, alignment: .leading).glass(24)
    }

    private func step(_ s: String, _ c: Color, _ t: String) -> some View {
        HStack(alignment: .top, spacing: 12) {
            IconTile(symbol: s, color: c, size: 28)
            Text(t).font(.callout).foregroundStyle(.white.opacity(0.85)).fixedSize(horizontal: false, vertical: true)
        }
    }
}

// MARK: - Карточка ответа
struct AnswerCard: View {
    let item: Solved
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                IconTile(symbol: "checkmark.seal.fill", color: item.checked ? Theme.green : Theme.orange, size: 26)
                Text(item.subject.isEmpty ? "Задача" : item.subject).font(.headline)
                if item.checked {
                    Text("проверено").font(.caption.bold()).foregroundStyle(Theme.green)
                        .padding(.horizontal, 8).padding(.vertical, 3).background(Theme.green.opacity(0.15), in: Capsule())
                }
                Spacer()
                Text(item.date, style: .time).font(.caption).foregroundStyle(Theme.text2)
                Text("· \(Int(item.seconds)) с").font(.caption).foregroundStyle(Theme.text2)
            }
            if !item.statement.isEmpty {
                Text(item.statement).font(.footnote).foregroundStyle(Theme.text2).lineLimit(3)
            }
            ForEach(Array(item.answers.enumerated()), id: \.offset) { i, a in
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    if item.answers.count > 1 { Text("\(i + 1))").foregroundStyle(Theme.text2) }
                    Text(a).font(.system(.title3, design: .rounded).weight(.bold)).textSelection(.enabled)
                }
            }
        }
        .padding(18).frame(maxWidth: .infinity, alignment: .leading)
        .glass(22)
    }
}

// MARK: - Ответы
struct HistoryView: View {
    @EnvironmentObject var model: LinkModel
    var body: some View {
        ScrollView {
            LazyVStack(spacing: 14) {
                HStack {
                    Text("Ответы").font(.system(size: 34, weight: .heavy, design: .rounded))
                    Text("\(model.history.count)").font(.headline).foregroundStyle(Theme.text2)
                        .padding(.horizontal, 10).padding(.vertical, 4).glass(12)
                    Spacer()
                    if !model.history.isEmpty {
                        Button {
                            History.clear()
                            withAnimation(Theme.spring) { model.history = [] }
                        } label: {
                            Label("Очистить", systemImage: "trash").font(.callout.weight(.semibold))
                                .padding(.horizontal, 14).padding(.vertical, 9).glass(14)
                        }
                        .buttonStyle(SpringButton()).foregroundStyle(.white)
                    }
                }
                .padding(.top, 18)
                if model.history.isEmpty {
                    VStack(spacing: 12) {
                        FoxLogo(size: 80)
                        Text("Пока пусто — включите сканирование").foregroundStyle(Theme.text2)
                    }
                    .padding(40).frame(maxWidth: .infinity).glass(24)
                }
                ForEach(Array(model.history.enumerated()), id: \.element.id) { i, item in
                    AnswerCard(item: item)
                        .transition(.move(edge: .top).combined(with: .opacity))
                }
            }
            .padding(24).frame(maxWidth: 700)
            .frame(maxWidth: .infinity)
        }
    }
}

// MARK: - Настройки
struct SettingsView: View {
    @EnvironmentObject var model: LinkModel
    @State private var s = Settings.load()
    @State private var note = ""
    @State private var showLog = false

    var body: some View {
        ScrollView {
            VStack(spacing: 16) {
                Text("Настройки").font(.system(size: 34, weight: .heavy, design: .rounded))
                    .frame(maxWidth: .infinity, alignment: .leading).padding(.top, 18)

                card("Ключ Groq", "brain.head.profile", Theme.orange, footer: "Основной ИИ. Бесплатно на console.groq.com/keys") {
                    field("gsk_…", $s.groqKey, secure: true)
                }
                card("Запасные ИИ", "sparkles", Theme.violet,
                     footer: "Кончился лимит у одного — сам берётся следующий. Ключи бесплатные: Gemini — aistudio.google.com/apikey, OpenRouter — openrouter.ai/settings/keys. Groq и Gemini из России работают только с VPN.") {
                    Toggle("ИИ без ключа (LLM7, Pollinations)", isOn: $s.keyless)
                    field("Ключ Gemini (AIza…)", $s.geminiKey, secure: true)
                    field("Ключ OpenRouter (sk-or-…)", $s.openRouterKey, secure: true)
                }
                card("Telegram", "paperplane.fill", Color(red: 0.2, green: 0.6, blue: 1), footer: nil) {
                    Toggle("Отправлять в Telegram", isOn: $s.sendTelegram)
                    field("Токен бота", $s.tgToken, secure: true)
                    field("Chat ID", $s.tgChat, secure: false)
                }
                card("iPhone (ntfy)", "iphone", Theme.pink, footer: "Тот же канал, что в Foxford Soft на ноутбуке") {
                    Toggle("Отправлять на iPhone", isOn: $s.sendNtfy)
                    field("foxford-…", $s.ntfyTopic, secure: false)
                }
                card("Сканирование", "viewfinder", Theme.green, footer: nil) {
                    Toggle("Уведомления на iPad", isOn: $s.notify)
                    Stepper("Ждать после смены страницы: \(s.settleSeconds, specifier: "%.1f") с", value: $s.settleSeconds, in: 0.5...3, step: 0.5)
                }

                HStack(spacing: 12) {
                    Button {
                        s.save()
                        withAnimation(Theme.spring) { note = "Сохранено ✓" }
                        let v = s
                        Task { await LinkClient.push(v) }
                    } label: {
                        Label("Сохранить", systemImage: "checkmark.circle.fill").font(.headline)
                            .frame(maxWidth: .infinity).frame(height: 52)
                            .foregroundStyle(Color(white: 0.1))
                            .background(LinearGradient(colors: [Theme.accent2, Theme.accent], startPoint: .leading, endPoint: .trailing),
                                        in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                            .shadow(color: Theme.accent.opacity(0.45), radius: 14, y: 6)
                    }
                    Button {
                        s.save()
                        Task {
                            var r = SolveResult(task: true); r.subject = "Проверка"; r.answers = ["Foxford Scanner работает ✅"]; r.checked = true
                            await Notifier.send(r, settings: s)
                            withAnimation(Theme.spring) { note = "Отправлено — проверьте Telegram и iPhone" }
                        }
                    } label: {
                        Label("Проверка", systemImage: "bell.fill").font(.headline)
                            .frame(maxWidth: .infinity).frame(height: 52).glass(18)
                    }
                }
                .buttonStyle(SpringButton()).foregroundStyle(.white)
                if !note.isEmpty {
                    Text(note).font(.callout).foregroundStyle(Theme.green).transition(.scale.combined(with: .opacity))
                }

                card("Диагностика", "stethoscope", Color(white: 0.45), footer: nil) {
                    HStack {
                        PulseDot(color: model.linked ? Theme.green : Theme.red, active: model.linked)
                        Text(model.linked ? "Трансляция на связи · кадров: \(model.frames)" : "Трансляция не на связи")
                            .font(.callout)
                    }
                    Text(Shared.groupInUse.map { "Общая папка: \($0)" } ?? "Общей папки нет — настройки передаются трансляции, пока приложение открыто")
                        .font(.footnote).foregroundStyle(Theme.text2)
                    if !model.log.isEmpty {
                        Button(showLog ? "Скрыть журнал" : "Показать журнал трансляции") {
                            withAnimation(Theme.spring) { showLog.toggle() }
                        }
                        if showLog {
                            VStack(alignment: .leading, spacing: 4) {
                                ForEach(Array(model.log.enumerated()), id: \.offset) { _, line in
                                    Text(line).font(.system(size: 12, design: .monospaced)).foregroundStyle(Theme.text2)
                                }
                            }
                            .transition(.opacity)
                        }
                    }
                }
            }
            .padding(24).frame(maxWidth: 700)
            .frame(maxWidth: .infinity)
        }
        .onDisappear { s.save() }
    }

    private func field(_ placeholder: String, _ text: Binding<String>, secure: Bool) -> some View {
        Group {
            if secure { SecureField(placeholder, text: text) } else { TextField(placeholder, text: text) }
        }
        .textInputAutocapitalization(.never).autocorrectionDisabled()
        .padding(.horizontal, 14).frame(height: 46)
        .background(.black.opacity(0.25), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(.white.opacity(0.12), lineWidth: 1))
    }

    private func card<C: View>(_ title: String, _ symbol: String, _ color: Color, footer: String?,
                               @ViewBuilder _ content: () -> C) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                IconTile(symbol: symbol, color: color, size: 30)
                Text(title).font(.headline)
            }
            content()
            if let footer { Text(footer).font(.footnote).foregroundStyle(Theme.text2) }
        }
        .tint(Theme.accent)
        .padding(18).frame(maxWidth: .infinity, alignment: .leading)
        .glass(24)
    }
}
