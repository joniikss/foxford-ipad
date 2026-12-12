import SwiftUI

// MARK: - Палитра (как в Foxford Soft на компьютере: обои «Графит» + жидкое стекло)
enum Theme {
    static let accent = Color(red: 0.62, green: 0.71, blue: 0.92)      // холодный серебристо-синий
    static let accent2 = Color(red: 0.86, green: 0.89, blue: 0.97)
    static let orange = Color(red: 1.0, green: 0.42, blue: 0.17)
    static let pink = Color(red: 1.0, green: 0.35, blue: 0.63)
    static let violet = Color(red: 0.42, green: 0.25, blue: 0.95)
    static let green = Color(red: 0.25, green: 0.86, blue: 0.52)
    static let red = Color(red: 1.0, green: 0.30, blue: 0.30)
    static let text2 = Color.white.opacity(0.68)
    static let spring = Animation.spring(response: 0.5, dampingFraction: 0.78)
}

// MARK: - Обои «Графит»: объёмные шёлковые волны, медленно переливаются
struct WaveBackground: View {
    private struct Band { let base: Double; let amp: Double; let freq: Double; let phase: Double; let colors: [Color] }
    private static func c(_ hex: UInt32) -> Color {
        Color(red: Double((hex >> 16) & 255) / 255, green: Double((hex >> 8) & 255) / 255, blue: Double(hex & 255) / 255)
    }
    private let bands: [Band] = [
        Band(base: 0.22, amp: 0.050, freq: 0.86, phase: 0.7, colors: [c(0x151a24), c(0x232b3a), c(0x181e2a)]),
        Band(base: 0.38, amp: 0.058, freq: 0.76, phase: 1.9, colors: [c(0x222a38), c(0x36425a), c(0x263044)]),
        Band(base: 0.54, amp: 0.054, freq: 0.70, phase: 2.9, colors: [c(0x323d52), c(0x4d5b78), c(0x384560)]),
        Band(base: 0.70, amp: 0.050, freq: 0.80, phase: 4.1, colors: [c(0x46536e), c(0x6b7a98), c(0x4e5c7a)]),
        Band(base: 0.86, amp: 0.044, freq: 0.72, phase: 5.3, colors: [c(0x6a7896), c(0xa3b0c8), c(0x73819e)]),
    ]

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30)) { tl in
            let t = tl.date.timeIntervalSinceReferenceDate
            Canvas { ctx, size in
                let w = size.width, h = size.height
                ctx.fill(Path(CGRect(origin: .zero, size: size)),
                         with: .linearGradient(Gradient(colors: [Self.c(0x07080c), Self.c(0x141821), Self.c(0x232a36)]),
                                               startPoint: .zero, endPoint: CGPoint(x: 0, y: h)))
                for (i, b) in bands.enumerated() {
                    var p = Path()
                    p.move(to: CGPoint(x: 0, y: h))
                    var x: CGFloat = 0
                    while x <= w + 8 {
                        let u = Double(x / max(w, 1))
                        let y = b.base + b.amp * sin(u * 6.28 * b.freq + b.phase + t * 0.18 * (1 + Double(i) * 0.15))
                            + 0.018 * sin(u * 13 + t * 0.33 + Double(i)) - 0.22 * (1 - u) * 0.6
                        p.addLine(to: CGPoint(x: x, y: CGFloat(y + 0.12) * h))
                        x += 8
                    }
                    p.addLine(to: CGPoint(x: w, y: h))
                    p.closeSubpath()
                    var layer = ctx
                    layer.addFilter(.shadow(color: .black.opacity(0.6), radius: 26, x: 0, y: -8))
                    layer.fill(p, with: .linearGradient(Gradient(colors: b.colors),
                                                        startPoint: CGPoint(x: 0, y: h * CGFloat(b.base)),
                                                        endPoint: CGPoint(x: w, y: h * CGFloat(b.base + 0.2))))
                }
                let glows: [(Double, Double, Double, Color, Double)] = [
                    (0.78, 0.12, 0.75, Color(red: 0.55, green: 0.67, blue: 0.90), 0.20),
                    (0.15, 0.92, 0.80, Color(red: 0.35, green: 0.43, blue: 0.67), 0.18),
                ]
                for g in glows {
                    let r = max(w, h) * CGFloat(g.2)
                    let center = CGPoint(x: w * CGFloat(g.0), y: h * CGFloat(g.1))
                    ctx.fill(Path(ellipseIn: CGRect(x: center.x - r, y: center.y - r, width: r * 2, height: r * 2)),
                             with: .radialGradient(Gradient(colors: [g.3.opacity(g.4), g.3.opacity(0)]),
                                                   center: center, startRadius: 0, endRadius: r))
                }
                ctx.fill(Path(CGRect(origin: .zero, size: size)), with: .color(.black.opacity(0.18)))
            }
        }
        .ignoresSafeArea()
    }
}

// MARK: - Жидкое стекло
struct Glass: ViewModifier {
    var radius: CGFloat = 28
    func body(content: Content) -> some View {
        content
            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: radius, style: .continuous))
            .background(
                RoundedRectangle(cornerRadius: radius, style: .continuous)
                    .fill(RadialGradient(colors: [.white.opacity(0.16), .clear], center: .topLeading, startRadius: 0, endRadius: 420))
            )
            .overlay(
                RoundedRectangle(cornerRadius: radius, style: .continuous)
                    .strokeBorder(LinearGradient(colors: [.white.opacity(0.45), .white.opacity(0.08), .white.opacity(0.18)],
                                                 startPoint: .topLeading, endPoint: .bottomTrailing), lineWidth: 1)
            )
            .shadow(color: .black.opacity(0.35), radius: 24, y: 12)
    }
}
extension View {
    func glass(_ radius: CGFloat = 28) -> some View { modifier(Glass(radius: radius)) }
}

// MARK: - Лиса (как на иконке), моргает
struct FoxLogo: View {
    var size: CGFloat = 64
    @State private var blink = false
    var body: some View {
        let closed = blink
        return Canvas { ctx, s in
            let k = s.width / 1024
            func pt(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: (512 + x) * k, y: (y - 25) * k) }
            func line(_ pts: [(CGFloat, CGFloat)], _ w: CGFloat, close: Bool = false) {
                var p = Path()
                p.move(to: pt(pts[0].0, pts[0].1))
                for q in pts.dropFirst() { p.addLine(to: pt(q.0, q.1)) }
                if close { p.closeSubpath() }
                ctx.stroke(p, with: .color(.white), style: StrokeStyle(lineWidth: w * k, lineCap: .round, lineJoin: .round))
            }
            line([(-245, 185), (-110, 360), (110, 360), (245, 185), (290, 480), (350, 575), (175, 660), (0, 820),
                  (-175, 660), (-350, 575), (-290, 480)], 34, close: true)
            line([(-140, 372), (-200, 290), (-228, 425)], 20)
            line([(140, 372), (200, 290), (228, 425)], 20)
            line([(-350, 575), (-150, 610), (0, 700), (150, 610), (350, 575)], 20)
            for side: CGFloat in [-1, 1] {
                var e = ctx
                e.translateBy(x: (512 + side * 125) * k, y: (520 - 25) * k)
                e.rotate(by: .radians(Double(side) * 0.42))
                e.scaleBy(x: 1, y: closed ? 0.12 : 1)
                e.fill(Path(ellipseIn: CGRect(x: -52 * k, y: -16 * k, width: 104 * k, height: 32 * k)), with: .color(.white))
            }
            var nose = Path()
            nose.move(to: pt(-32, 735)); nose.addLine(to: pt(32, 735)); nose.addLine(to: pt(0, 770)); nose.closeSubpath()
            ctx.fill(nose, with: .color(.white))
        }
        .frame(width: size, height: size)
        .shadow(color: Theme.accent.opacity(0.5), radius: 12, y: 6)
        .task {
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: UInt64.random(in: 4_000_000_000...8_000_000_000))
                withAnimation(.easeIn(duration: 0.08)) { blink = true }
                try? await Task.sleep(nanoseconds: 120_000_000)
                withAnimation(.easeOut(duration: 0.12)) { blink = false }
            }
        }
    }
}

// MARK: - Точка статуса с пульсом
struct PulseDot: View {
    var color: Color
    var active: Bool
    @State private var go = false
    var body: some View {
        ZStack {
            if active {
                Circle().fill(color).scaleEffect(go ? 3 : 1).opacity(go ? 0 : 0.6)
                    .animation(.easeOut(duration: 1.9).repeatForever(autoreverses: false), value: go)
            }
            Circle().fill(color)
        }
        .frame(width: 12, height: 12)
        .onAppear { go = true }
    }
}

// MARK: - Цветная плитка-иконка (как в боковом меню на компьютере)
struct IconTile: View {
    var symbol: String
    var color: Color
    var size: CGFloat = 30
    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: size * 0.55, weight: .semibold))
            .foregroundStyle(.white)
            .frame(width: size, height: size)
            .background(LinearGradient(colors: [color.opacity(0.75), color], startPoint: .topLeading, endPoint: .bottomTrailing),
                        in: RoundedRectangle(cornerRadius: size * 0.3, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: size * 0.3, style: .continuous).strokeBorder(.white.opacity(0.35), lineWidth: 0.6))
            .shadow(color: color.opacity(0.5), radius: 6, y: 3)
    }
}

// MARK: - Кнопка с пружинкой
struct SpringButton: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.96 : 1)
            .animation(.spring(response: 0.3, dampingFraction: 0.6), value: configuration.isPressed)
    }
}
