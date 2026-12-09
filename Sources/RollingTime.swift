import SwiftUI

/// Odometer-style `h.mm.ss`: a changed digit rolls out downward and the new one in from above.
struct RollingTime: View {
    let time: Double
    let moving: Bool
    var fontSize: CGFloat = 34

    private let rollWindow = 0.4

    var body: some View {
        let t = max(time, 0)
        let sec = Int(t.rounded(.down))
        let frac = t - Double(sec)
        let progress = moving && frac > 1 - rollWindow ? (frac - (1 - rollWindow)) / rollWindow : 0
        let cur = Self.digits(sec), next = Self.digits(sec + 1)
        let cell = fontSize * 0.6, height = fontSize * 1.12

        HStack(spacing: 0) {
            drum(cur[0], next[0], progress, cell, height)
            dot(cell, height)
            drum(cur[1], next[1], progress, cell, height)
            drum(cur[2], next[2], progress, cell, height)
            dot(cell, height)
            drum(cur[3], next[3], progress, cell, height)
            drum(cur[4], next[4], progress, cell, height)
        }
        .font(.system(size: fontSize, weight: .bold, design: .monospaced))
        .foregroundStyle(.white)
    }

    private func dot(_ cell: CGFloat, _ height: CGFloat) -> some View {
        // Draw dots near the baseline (digits are centered in the cell; baseline is ~0.35em below center)
        Circle()
            .frame(width: fontSize * 0.13, height: fontSize * 0.13)
            .offset(y: fontSize * 0.285)
            .frame(width: cell * 0.5, height: height)
    }

    private func drum(_ old: Int, _ new: Int, _ p: Double, _ w: CGFloat, _ h: CGFloat) -> some View {
        ZStack {
            if old == new || p == 0 {
                Text("\(old)")
            } else {
                Text("\(old)").offset(y: CGFloat(p) * h)
                Text("\(new)").offset(y: CGFloat(p - 1) * h)
            }
        }
        .frame(width: w, height: h)
        .clipped()
    }

    /// [hours, tens of minutes, minutes, tens of seconds, seconds]
    static func digits(_ s: Int) -> [Int] {
        let h = (s / 3600) % 10
        let m = (s / 60) % 60
        let sec = s % 60
        return [h, m / 10, m % 10, sec / 10, sec % 10]
    }
}
