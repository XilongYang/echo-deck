import SwiftUI
import UIKit

/// Native UIKit touch zone: calls back on touchesBegan (bypassing SwiftUI gesture latency); touches outside `direction` zones fall through.
struct SeekTouchZone: UIViewRepresentable {
    var direction: (CGPoint) -> Int
    var onBegan: (Int) -> Void
    var onEnded: () -> Void

    func makeUIView(context: Context) -> ZoneView {
        let v = ZoneView()
        v.backgroundColor = .clear
        v.isMultipleTouchEnabled = false
        return v
    }

    func updateUIView(_ v: ZoneView, context: Context) {
        v.direction = direction
        v.onBegan = onBegan
        v.onEnded = onEnded
    }

    final class ZoneView: UIView {
        var direction: ((CGPoint) -> Int)?
        var onBegan: ((Int) -> Void)?
        var onEnded: (() -> Void)?
        private var activeTouch: UITouch?

        override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
            (direction?(point) ?? 0) != 0
        }

        override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
            guard activeTouch == nil, let t = touches.first,
                  let d = direction?(t.location(in: self)), d != 0 else { return }
            activeTouch = t
            onBegan?(d)
        }

        override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) { finish(touches) }
        override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) { finish(touches) }

        private func finish(_ touches: Set<UITouch>) {
            guard let a = activeTouch, touches.contains(a) else { return }
            activeTouch = nil
            onEnded?()
        }
    }
}
