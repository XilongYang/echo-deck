import SwiftUI

/// Hardware-recorder-style panel. Coordinates come from a 720×1050 reference image, scaled to the width.
struct PanelView: View {
    let model: PlayerModel
    var openFile: () -> Void

    static let canvas = CGRect(x: 105, y: 82, width: 563, height: 811)

    private static let rates: [Float] = [0.5, 0.75, 1.0, 1.25, 1.5, 2.0]
    private let secondsPerRev = PlayerModel.secondsPerRev
    private let deadRadius: CGFloat = 80
    private let platterCenter = CGPoint(x: 387, y: 408)
    private let platterSize: CGFloat = 520

    @State private var lastAngle: Double?
    @State private var scrubTime: Double = 0
    @State private var lastTime = Date()
    @State private var velEst: Double = 0
    @State private var seekDirection = 0
    @State private var scrubAtLimit = false
    @State private var openPressing = false
    @State private var switchPressed = false

    var body: some View {
        GeometryReader { geo in
            let s = geo.size.width / Self.canvas.width
            ZStack(alignment: .topLeading) { design }
                .frame(width: 720, height: 1050, alignment: .topLeading)
                .scaleEffect(s, anchor: .topLeading)
                .offset(x: -Self.canvas.minX * s, y: -Self.canvas.minY * s)
                .frame(width: geo.size.width, height: Self.canvas.height * s, alignment: .topLeading)
        }
    }

    // MARK: Overall

    @ViewBuilder private var design: some View {
        bodyShell
        label
        display
        sideButtons
        platter
        seekHints
        smallControls
        keys
        meter
        seekZone
        switchZone
        abZone
    }

    private let bodyColor = Color(red: 0.055, green: 0.055, blue: 0.058)

    private var bodyShell: some View {
        RoundedRectangle(cornerRadius: 24, style: .continuous)
            .fill(LinearGradient(
                colors: [Color(white: 0.075), Color(white: 0.045)],
                startPoint: .top, endPoint: .bottom))
            .place(CGRect(x: 105, y: 82, width: 563, height: 811))
    }

    // MARK: Panel marks

    private var label: some View {
        ZStack(alignment: .topLeading) {
            abLight(lit: model.abState != .off).place(CGRect(x: 293, y: 128, width: 6, height: 6))
            abLight(lit: model.abState == .ab).place(CGRect(x: 383, y: 128, width: 6, height: 6))

        }
    }

    // MARK: Left rewind / fast-forward trigger zones

    private static let zoneRect = CGRect(x: 105, y: 82, width: 212 - 105, height: 700 - 82)
    private static let zoneSplitY: CGFloat = 408
    private static let platterCenter = CGPoint(x: 387, y: 408)
    private static let platterRadius: CGFloat = 260
    private static let ledCenter = CGPoint(x: 175, y: 643)
    private static let ledRadius: CGFloat = 23 + 6

    private static func seekDirection(at p: CGPoint) -> Int {
        guard zoneRect.contains(p) else { return 0 }
        if hypot(p.x - platterCenter.x, p.y - platterCenter.y) <= platterRadius { return 0 }
        if hypot(p.x - ledCenter.x, p.y - ledCenter.y) <= ledRadius { return 0 }
        return p.y < zoneSplitY ? -1 : 1
    }

    private var seekHints: some View {
        ZStack(alignment: .topLeading) {
            VStack(spacing: -4) {
                Image(systemName: "arrowtriangle.up.fill")
                Image(systemName: "arrowtriangle.up.fill")
            }
            .font(.system(size: 13))
            .foregroundStyle(hintColor(-1))
            .place(CGRect(x: 108, y: 232, width: 28, height: 36))

            VStack(spacing: 3) {
                Image(systemName: "arrowtriangle.down.fill").font(.system(size: 12))
                Text("R").font(.system(size: 13, weight: .medium)).rotationEffect(.degrees(90))
            }
            .foregroundStyle(hintColor(1))
            .place(CGRect(x: 108, y: 548, width: 28, height: 44))
        }
        .allowsHitTesting(false)
    }

    private func hintColor(_ dir: Int) -> Color {
        model.isScrubbing && seekDirection == dir ? .orange : .white.opacity(0.7)
    }

    private var seekZone: some View {
        SeekTouchZone(
            direction: { model.canControl ? Self.seekDirection(at: $0) : 0 },
            onBegan: { dir in
                seekDirection = dir
                model.beginFastSeek(direction: dir)
            },
            onEnded: {
                seekDirection = 0
                model.endFastSeek()
            }
        )
        .frame(width: 720, height: 1050)
        .accessibilityLabel("Left side: hold the upper half to rewind, the lower half to fast-forward (5x)")
    }

    // MARK: A-B loop (the two lights at the top + trigger zone)

    private func abLight(lit: Bool) -> some View {
        Circle()
            .fill(lit ? Color.orange : Color(white: 0.35))
            .shadow(color: lit ? Color.orange.opacity(0.9) : .clear, radius: lit ? 4 : 0)
    }

    private static let abZoneRect = CGRect(x: 212, y: 82, width: 561 - 212, height: 408 - 82)

    private static func isABZone(_ p: CGPoint) -> Bool {
        guard abZoneRect.contains(p) else { return false }
        return hypot(p.x - platterCenter.x, p.y - platterCenter.y) > platterRadius
    }

    private var abZone: some View {
        SeekTouchZone(
            direction: { model.hasOriginal && Self.isABZone($0) ? 1 : 0 },
            onBegan: { _ in model.toggleABLoop() },
            onEnded: { }
        )
        .frame(width: 720, height: 1050)
        .accessibilityLabel("A-B loop: none → set A → set B → clear")
    }

    // MARK: Right-hand S trigger zone

    private static let switchZoneRect = CGRect(x: 668 - 107, y: 82, width: 107, height: 408 - 82)

    private static func isSwitchZone(_ p: CGPoint) -> Bool {
        guard switchZoneRect.contains(p) else { return false }
        return hypot(p.x - platterCenter.x, p.y - platterCenter.y) > platterRadius
    }

    private var switchZone: some View {
        SeekTouchZone(
            direction: { model.hasRecording && !model.isRecording && Self.isSwitchZone($0) ? 1 : 0 },
            onBegan: { _ in switchPressed = true; model.toggleSource() },
            onEnded: { switchPressed = false }
        )
        .frame(width: 720, height: 1050)
        .accessibilityLabel("Upper right: switch between recording and original (S)")
    }

    // MARK: OLED display

    private var display: some View {
        ZStack(alignment: .topLeading) {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(Color.black)
                .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(Color.white.opacity(0.18), lineWidth: 1))
            VStack(alignment: .leading, spacing: 1) {
                RollingTime(time: model.currentTime,
                            moving: model.isPlaying || model.isScrubbing || model.isRecording,
                            fontSize: 34)
                HStack(spacing: 6) {
                    MarqueeText(text: model.hasOriginal ? model.title.uppercased() : "TODAY",
                                font: .system(size: 17, weight: .heavy).width(.condensed))
                        .frame(maxWidth: .infinity, minHeight: 22, maxHeight: 22)
                    Text(model.sourceLetter)
                        .font(.system(size: 13, weight: .bold, design: .monospaced))
                        .foregroundStyle(.black)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(RoundedRectangle(cornerRadius: 4).fill(Color.white))
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
        }
        .place(CGRect(x: 498, y: 98, width: 147, height: 74))
    }

    // MARK: S key (visual)

    private var sideButtons: some View {
        letterBox("S", size: 14, pressed: switchPressed)
            .place(CGRect(x: 636, y: 236, width: 22, height: 22))
    }

    private func letterBox(_ letter: String, size: CGFloat, pressed: Bool = false) -> some View {
        Text(letter)
            .font(.system(size: size, weight: .semibold))
            .foregroundStyle(pressed ? Color.orange : Color.white.opacity(0.9))
            .frame(width: size + 8, height: size + 8)
            .overlay(RoundedRectangle(cornerRadius: 3)
                .strokeBorder(pressed ? Color.orange : Color.white.opacity(0.85), lineWidth: 1.2))
    }

    // MARK: Platter

    private var platter: some View {
        ZStack(alignment: .topLeading) {
            ZStack {
                Circle().fill(RadialGradient(
                    colors: [Color(white: 0.085), Color(white: 0.06)],
                    center: .center, startRadius: 0, endRadius: platterSize / 2))
                Circle().strokeBorder(Color.white.opacity(0.28), lineWidth: 1.5)

                Canvas { ctx, sz in
                    let c = CGPoint(x: sz.width / 2, y: sz.height / 2)
                    var p = Path()
                    for sign in [1.0, -1.0] {
                        let d = CGFloat(0.7071) * sign
                        p.move(to: CGPoint(x: c.x + 80 * d, y: c.y - 80 * d))
                        p.addLine(to: CGPoint(x: c.x + 249 * d, y: c.y - 249 * d))
                    }
                    ctx.stroke(p, with: .color(.white.opacity(0.5)), lineWidth: 1.5)
                }

                Text(cueCounter)
                    .font(.system(size: 17, weight: .regular, design: .monospaced))
                    .foregroundStyle(.white.opacity(0.8))
                    .rotationEffect(.degrees(45))
                    .offset(x: -117, y: -115)

                HStack(spacing: 6) {
                    Text(rateText)
                    Text("⌀")
                    letterBox(model.sourceLetter, size: 12)
                }
                .font(.system(size: 17, weight: .regular, design: .monospaced))
                .foregroundStyle(.white.opacity(0.8))
                .rotationEffect(.degrees(45))
                .offset(x: 113, y: 107)

                Circle().fill(Color.black)
                    .frame(width: 136, height: 136)
                    .overlay(Circle().strokeBorder(Color.white.opacity(0.22), lineWidth: 1))
                ForEach(0..<3, id: \.self) { i in
                    let a = (-100.0 + 120.0 * Double(i)) * .pi / 180
                    let lit = i < model.resetDots
                    let flash = model.resetFlash
                    Circle().fill(flash ? Color.white : (lit ? Color.orange : Color.white.opacity(0.65)))
                        .frame(width: flash ? 8 : (lit ? 6 : 3), height: flash ? 8 : (lit ? 6 : 3))
                        .shadow(color: flash ? Color.white : (lit ? Color.orange.opacity(0.9) : .clear),
                                radius: flash ? 8 : (lit ? 4 : 0))
                        .offset(x: CGFloat(cos(a)) * 44, y: CGFloat(sin(a)) * 44)
                }
            }
            .frame(width: platterSize, height: platterSize)
            .rotationEffect(.degrees(model.platterAngle))
            .allowsHitTesting(false)
            .place(CGRect(center: platterCenter, size: platterSize))

            Circle().fill(Color.clear)
                .contentShape(Circle())
                .gesture(scrubGesture)
                .place(CGRect(center: platterCenter, size: platterSize))
                .accessibilityLabel("Platter")

            Button { model.togglePlay() } label: {
                Circle().fill(Color.clear).contentShape(Circle())
            }
            .buttonStyle(.plain)
            .disabled(!model.hasAudio)
            .place(CGRect(center: platterCenter, size: 136))
            .accessibilityLabel(model.isPlaying ? "Pause" : "Play")
        }
    }

    private var cueIndex: Int {
        let idx = model.currentCueID.flatMap { id in model.cues.firstIndex(where: { $0.id == id }) }
        return (idx ?? -1) + 1
    }

    private var cueCounter: String {
        String(format: "%02d / %02d", cueIndex, model.cues.count)
    }

    private var rateText: String {
        model.rate == model.rate.rounded() ? String(Int(model.rate)) : String(format: "%g", model.rate)
    }

    private var scrubGesture: some Gesture {
        DragGesture(minimumDistance: 0)
            .onChanged { v in
                guard model.canControl else { return }
                let c = platterSize / 2
                let dx = v.location.x - c, dy = v.location.y - c
                // Dead zone at the center: the angle is noisy there and flips 180° through it
                guard hypot(dx, dy) > deadRadius else { lastAngle = nil; velEst = 0; return }
                let angle = atan2(dy, dx)
                if let last = lastAngle {
                    // Speed from event timestamps, so irregular spacing doesn't matter; too-close events merge into the next
                    let dtEvt = v.time.timeIntervalSince(lastTime)
                    if dtEvt <= 0.001 { return }
                    var d = angle - last
                    if d > .pi { d -= 2 * .pi }
                    if d < -.pi { d += 2 * .pi }
                    let media = d / (2 * .pi) * secondsPerRev
                    let raw = scrubTime + media
                    scrubTime = min(max(raw, model.lowerBound), model.upperBound)
                    if raw != scrubTime {
                        if !scrubAtLimit { scrubAtLimit = true; model.hitLimit() }
                    } else {
                        scrubAtLimit = false
                    }
                    velEst += (media / dtEvt - velEst) * (1 - exp(-dtEvt / 0.04))
                    lastTime = v.time
                    model.scrub(to: scrubTime, velocity: velEst)
                } else {
                    model.beginScrub()
                    scrubAtLimit = false
                    scrubTime = model.currentTime
                    lastTime = v.time
                    velEst = 0
                }
                lastAngle = angle
            }
            .onEnded { _ in
                lastAngle = nil
                model.endScrub()
            }
    }

    // MARK: + / − and the grey button

    private var smallControls: some View {
        ZStack(alignment: .topLeading) {
            roundKey("plus", at: CGPoint(x: 625, y: 602), label: "Speed up") { stepRate(+1) }
            roundKey("minus", at: CGPoint(x: 573, y: 653), label: "Slow down") { stepRate(-1) }

            Circle().fill(openPressing ? Color(white: 0.55) : Color(white: 0.34))
                .contentShape(Circle())
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { _ in
                            if !openPressing { openPressing = true; model.beginResetHold() }
                        }
                        .onEnded { v in
                            openPressing = false
                            let tap = model.endResetHold()
                            if tap && hypot(v.translation.width, v.translation.height) < 20 { openFile() }
                        }
                )
                .place(CGRect(center: CGPoint(x: 175, y: 643), size: 46))
                .accessibilityLabel("Open file")
                .accessibilityAddTraits(.isButton)
                .accessibilityAction { openFile() }
        }
    }

    private func roundKey(_ symbol: String, at c: CGPoint, label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 20, weight: .light))
        }
        .buttonStyle(RoundKeyStyle())
        .disabled(!model.hasAudio)
        .place(CGRect(center: c, size: 50))
        .accessibilityLabel(label)
    }

    private func stepRate(_ dir: Int) {
        let rates = Self.rates
        let i = rates.firstIndex(where: { abs($0 - model.rate) < 0.01 }) ?? 2
        model.setRate(rates[min(max(i + dir, 0), rates.count - 1)])
    }

    // MARK: The three big keys ● ▶ ■

    private var keys: some View {
        ZStack(alignment: .topLeading) {
            key(CGRect(x: 105, y: 700, width: 135, height: 193),
                shape: UnevenRoundedRectangle(bottomLeadingRadius: 24),
                label: model.isRecording ? "Stop recording" : "Record",
                action: { model.toggleRecording() }) {
                Circle()
                    .fill(model.isRecording ? Color.orange : Color.white.opacity(0.92))
                    .frame(width: 22, height: 22)
            }

            key(CGRect(x: 246, y: 700, width: 134, height: 193),
                shape: Rectangle(), label: model.isPlaying ? "Pause" : "Play",
                action: { model.togglePlay() }) {
                Image(systemName: "play.fill")
                    .font(.system(size: 26))
                    .foregroundStyle(model.isPlaying ? Color.orange : Color.white.opacity(0.92))
            }
            .disabled(!model.hasAudio)
            key(CGRect(x: 387, y: 700, width: 135, height: 193),
                shape: Rectangle(), label: "Stop",
                action: { model.stop() }) {
                Rectangle().fill(.white.opacity(0.92)).frame(width: 19, height: 19)
            }
            .disabled(!model.hasAudio)
        }
    }

    private func key<S: InsettableShape, G: View>(
        _ rect: CGRect, shape: S, label: String,
        action: @escaping () -> Void, @ViewBuilder glyph: () -> G
    ) -> some View {
        Button(action: action) {
            ZStack(alignment: .top) {
                shape.fill(Color(white: 0.075))
                    .overlay(shape.strokeBorder(Color.white.opacity(0.06), lineWidth: 1))
                glyph().padding(.top, 34)
            }
        }
        .buttonStyle(PanelKeyStyle())
        .place(rect)
        .accessibilityLabel(label)
    }

    // MARK: Live left/right channel level meter

    private var meter: some View {
        let l = CGFloat(model.levelL), r = CGFloat(model.levelR)
        return Canvas { ctx, _ in
            let columns: [(x: CGFloat, level: CGFloat)] = [(580, l), (616, r)]
            let top: CGFloat = 706, bottom: CGFloat = 838, pitch: CGFloat = 4.7
            let count = Int((bottom - top) / pitch)
            for c in columns {
                for i in 0...count {
                    let y = bottom - CGFloat(i) * pitch
                    let lit = CGFloat(i) / CGFloat(count) <= c.level && c.level > 0
                    ctx.fill(Path(CGRect(x: c.x - 1, y: y - 1, width: 2, height: 2)),
                             with: .color(.white.opacity(lit ? 0.95 : 0.32)))
                }
            }
            ctx.fill(Path(CGRect(x: 551, y: 741.4, width: 96, height: 1.2)),
                     with: .color(.white.opacity(0.4)))
        }
        .frame(width: 720, height: 1050)
        .allowsHitTesting(false)
        .accessibilityLabel("Left and right channel level")
    }

    // MARK: Utilities
}

private struct PanelKeyStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .overlay(Color.white.opacity(configuration.isPressed ? 0.08 : 0))
    }
}

private struct RoundKeyStyle: ButtonStyle {
    @Environment(\.isEnabled) private var enabled
    func makeBody(configuration: Configuration) -> some View {
        let down = configuration.isPressed
        ZStack {
            Circle().fill(Color(white: down ? 0.16 : 0.06))
            Circle().strokeBorder(down ? Color.orange : Color.white.opacity(0.35), lineWidth: 1.2)
            configuration.label
                .foregroundStyle(down ? Color.orange : Color.white.opacity(enabled ? 0.85 : 0.35))
        }
    }
}

private extension CGRect {
    init(center: CGPoint, size: CGFloat) {
        self.init(x: center.x - size / 2, y: center.y - size / 2, width: size, height: size)
    }
}

private extension View {
    func place(_ r: CGRect, alignment: Alignment = .center) -> some View {
        frame(width: r.width, height: r.height, alignment: alignment)
            .position(x: r.midX, y: r.midY)
    }
}
