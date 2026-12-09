import SwiftUI

/// Static if it fits; otherwise pauses, then scrolls left in a seamless loop.
struct MarqueeText: View {
    let text: String
    var font: Font
    var color: Color = .white
    var speed: CGFloat = 40
    var gap: CGFloat = 28
    var pause: Double = 1.4

    @State private var textWidth: CGFloat = 0
    @State private var start = Date()

    var body: some View {
        GeometryReader { geo in
            let overflow = textWidth > geo.size.width + 0.5
            ZStack(alignment: .leading) {
                if overflow {
                    TimelineView(.animation) { ctx in
                        HStack(spacing: gap) {
                            label
                            label
                        }
                        .offset(x: offset(at: ctx.date))
                    }
                } else {
                    label
                }
            }
            .frame(width: geo.size.width, alignment: .leading)
            .clipped()
            .background(
                label.fixedSize().hidden()
                    .background(GeometryReader { g in
                        Color.clear.onAppear { textWidth = g.size.width }
                            .onChange(of: g.size.width) { _, w in textWidth = w }
                    })
            )
        }
        .id(text)
        .onChange(of: text) { _, _ in start = Date() }
    }

    private var label: some View {
        Text(text).font(font).foregroundStyle(color).lineLimit(1).fixedSize()
    }

    private func offset(at date: Date) -> CGFloat {
        let travel = textWidth + gap
        let cycle = pause + Double(travel / speed)
        let t = date.timeIntervalSince(start).truncatingRemainder(dividingBy: cycle)
        guard t > pause else { return 0 }
        return -CGFloat(t - pause) * speed
    }
}
