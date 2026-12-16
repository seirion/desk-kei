import DeskKeiCore
import SwiftUI

/// 미국 종목 1일 선차트. 가로축은 동부시간 04:00~20:00 고정이고 점선은 전일 종가다.
/// 프리마켓(~09:30)과 애프터마켓(16:00~)은 연하게, 정규장만 원래 색으로 그린다.
struct UsSparkline: View {
    let bars: [UsBar]
    let prevClose: Double

    private static let offHoursOpacity = 0.4

    var body: some View {
        Canvas { ctx, size in
            guard bars.count > 1, let last = bars.last else { return }
            let prices = bars.map(\.price) + (prevClose > 0 ? [prevClose] : [])
            let lo = prices.min() ?? 0, hi = prices.max() ?? 1
            let span = max(hi - lo, 0.0001)
            let inset: CGFloat = 3
            let width = Double(UsMarketClock.endMinute - UsMarketClock.startMinute)

            func point(_ minute: Int, _ price: Double) -> CGPoint {
                CGPoint(x: size.width * Double(minute - UsMarketClock.startMinute) / width,
                        y: inset + (size.height - 2 * inset) * (1 - (price - lo) / span))
            }

            if prevClose > 0 {
                var base = Path()
                let y = point(UsMarketClock.startMinute, prevClose).y
                base.move(to: CGPoint(x: 0, y: y))
                base.addLine(to: CGPoint(x: size.width, y: y))
                ctx.stroke(base, with: .color(.secondary.opacity(0.5)), style: StrokeStyle(lineWidth: 0.7, dash: [3, 3]))
            }

            let tint: Color = prevClose == 0 || last.price == prevClose ? .secondary : last.price > prevClose ? .up : .down
            var line = Path()
            for (i, b) in bars.enumerated() {
                let p = point(b.minute, b.price)
                if i == 0 { line.move(to: p) } else { line.addLine(to: p) }
            }
            var fill = line
            fill.addLine(to: CGPoint(x: point(last.minute, last.price).x, y: size.height))
            fill.addLine(to: CGPoint(x: point(bars[0].minute, bars[0].price).x, y: size.height))
            fill.closeSubpath()
            ctx.fill(fill, with: .linearGradient(Gradient(colors: [tint.opacity(0.25), tint.opacity(0)]),
                                                 startPoint: .zero, endPoint: CGPoint(x: 0, y: size.height)))
            ctx.stroke(line, with: .color(tint.opacity(Self.offHoursOpacity)), style: StrokeStyle(lineWidth: 1.2, lineJoin: .round))
            var regular = Path()
            var started = false
            for b in bars where b.minute >= UsMarketClock.regularOpen && b.minute <= UsMarketClock.regularClose {
                let p = point(b.minute, b.price)
                if started { regular.addLine(to: p) } else { regular.move(to: p); started = true }
            }
            ctx.stroke(regular, with: .color(tint), style: StrokeStyle(lineWidth: 1.2, lineJoin: .round))
        }
    }
}
