import AVFoundation
import os

/// Playhead over decoded audio, read per sample by position on the audio thread: playing, scratching (velocity-integrated, anti-aliased above 1x) or paused.
final class Deck: @unchecked Sendable {
    struct State {
        var pos: Double = 0          // Position (sample frames)
        var target: Double = 0
        var vel: Double = 0          // Scratch velocity (sample frames/s)
        var tvel: Double = 0         // Finger velocity (sample frames/s)
        var since: Double = 0
        var serial: UInt64 = 0
        var seen: UInt64 = 0
        var rmsL: Float = 0
        var rmsR: Float = 0
        var gain: Double = 0
        var scratching = false
        var playing = false
        var finished = false
        var epoch: UInt64 = 0        // Bumped when the main thread moves the position, so the audio thread can't write over it
        var limitLo: Double = 0
        var limitHi: Double = .infinity
        var loopA: Double = 0                // A-B loop in sample frames; loopB < 0 means none
        var loopB: Double = -1
        var wraps: UInt64 = 0                // Loop wrap count: lets the UI tell a rotated-to position from a wrap jump
    }

    private let lock = OSAllocatedUnfairLock(initialState: State())
    private var buffer: AVAudioPCMBuffer?
    private(set) var window: AudioWindow?
    private var left: UnsafePointer<Float>?
    private var right: UnsafePointer<Float>?
    private(set) var length = 0
    private(set) var sampleRate = 44100.0

    // MARK: Main-thread interface

    func load(_ buf: AVAudioPCMBuffer) {
        window = nil
        buffer = buf
        sampleRate = buf.format.sampleRate
        length = Int(buf.frameLength)
        if let ch = buf.floatChannelData {
            left = UnsafePointer(ch[0])
            right = UnsafePointer(buf.format.channelCount > 1 ? ch[1] : ch[0])
        }
        lock.withLock { $0 = State() }
    }

    func loadStreaming(_ w: AudioWindow) {
        buffer = nil
        left = nil
        right = nil
        window = w
        sampleRate = w.sampleRate
        length = w.totalFrames
        lock.withLock { $0 = State() }
    }

    /// Length only grows and never exceeds capacity, so the audio thread can't read out of bounds.
    func setLiveLength(_ n: Int) {
        guard window == nil else { return }
        length = min(max(n, 0), Int(buffer?.frameLength ?? 0))
    }

    /// Free the buffer (detach the source node first).
    func unload() {
        length = 0
        window = nil
        left = nil
        right = nil
        buffer = nil
        lock.withLock { $0 = State() }
    }

    func setLimits(lo: Double, hi: Double) {
        lock.withLock { $0.limitLo = lo; $0.limitHi = hi }
    }

    /// A-B loop in sample frames: wraps B → A; cancelled if a / b is nil or b <= a.
    func setLoop(a: Double?, b: Double?) {
        lock.withLock { st in
            if let a, let b, b > a { st.loopA = a; st.loopB = b } else { st.loopB = -1 }
        }
    }

    func snapshot() -> State { lock.withLock { $0 } }

    func takeLevels() -> (left: Float, right: Float) {
        lock.withLock { st in
            let r = (st.rmsL, st.rmsR)
            st.rmsL = 0; st.rmsR = 0
            return r
        }
    }

    func setPlaying(_ p: Bool) {
        let last = Double(max(length - 1, 0))
        // Replaying from the end restarts at 0: prefetch the start so it isn't silent
        if p, window != nil, lock.withLock({ $0.pos >= last }) { window?.prepareSync(around: 0) }
        lock.withLock { st in
            st.playing = p
            if p {
                st.finished = false
                if st.pos >= last { st.pos = 0; st.target = 0; st.epoch &+= 1 }
            }
        }
    }

    func seek(frames: Double) {
        let f = min(max(frames, 0), Double(max(length - 1, 0)))
        window?.prepareSync(around: Int(f))
        lock.withLock { st in
            st.pos = f
            st.target = f
            st.finished = false
            st.epoch &+= 1
        }
    }

    func beginScratch(velocity: Double = 0) {
        lock.withLock { st in
            st.scratching = true
            st.target = st.pos
            st.vel = velocity
            st.tvel = velocity
            st.since = velocity == 0 ? 1 : 0
            if velocity != 0 { st.gain = 1 }
        }
    }

    func setScratch(frames: Double, velocity: Double) {
        let f = min(max(frames, 0), Double(max(length - 1, 0)))
        lock.withLock { st in
            st.target = f
            st.tvel = velocity
            st.serial &+= 1
        }
    }

    func endScratch() {
        lock.withLock { $0.scratching = false }
    }

    func makeSourceNode(format: AVAudioFormat) -> AVAudioSourceNode {
        AVAudioSourceNode(format: format) { [self] _, _, frameCount, bufferList -> OSStatus in
            self.render(frameCount: Int(frameCount), bufferList: bufferList)
            return noErr
        }
    }

    // MARK: Audio thread

    private func render(frameCount: Int, bufferList: UnsafeMutablePointer<AudioBufferList>) {
        let abl = UnsafeMutableAudioBufferListPointer(bufferList)
        guard abl.count >= 2,
              let outL = abl[0].mData?.assumingMemoryBound(to: Float.self),
              let outR = abl[1].mData?.assumingMemoryBound(to: Float.self) else { return }

        let win = window
        guard (left != nil && right != nil) || win != nil, length > 1 else {
            outL.update(repeating: 0, count: frameCount)
            outR.update(repeating: 0, count: frameCount)
            return
        }
        let l = left, r = right
        let ringL = win?.left, ringR = win?.right
        let cap = win?.capacity ?? 1
        let (ws, we) = win?.range() ?? (0, 0)

        var s = lock.withLock { $0 }
        let startEpoch = s.epoch
        let last = Double(length - 1)
        let n = length
        let dt = 1.0 / sampleRate
        let velAlpha = 1.0 - exp(-dt / 0.012)
        let correction = 4.0
        let gainAlpha = 1.0 - exp(-1.0 / (0.003 * sampleRate))
        var ended = false
        var sqL: Float = 0, sqR: Float = 0
        if s.serial != s.seen { s.since = 0; s.seen = s.serial }

        @inline(__always) func at(_ i: Int) -> (Float, Float) {
            if let rl = ringL, let rr = ringR {
                if i < ws || i >= we { return (0, 0) }
                let k = i % cap
                return (rl[k], rr[k])
            }
            return (l![i], r![i])
        }

        @inline(__always) func read(_ p: Double) -> (Float, Float) {
            let idx = Int(p)
            let nx = min(idx + 1, n - 1)
            let f = Float(p - Double(idx))
            let a = at(idx), b = at(nx)
            return (a.0 + (b.0 - a.0) * f, a.1 + (b.1 - a.1) * f)
        }

        for i in 0..<frameCount {
            var oL: Float = 0, oR: Float = 0
            if s.scratching {
                let prev = s.pos
                // Integrate finger velocity; extrapolate briefly between sparse events and fade out after release
                let el = min(s.since, 0.05)
                let fade = s.since < 0.08 ? 1.0 : max(0, 1 - (s.since - 0.08) / 0.05)
                let tgt = s.target + s.tvel * el
                let vcmd = s.tvel * fade + correction * (tgt - s.pos)
                s.vel += (vcmd - s.vel) * velAlpha
                s.pos += s.vel * dt
                s.since += dt
                let lo = max(s.limitLo, 0), hi = min(s.limitHi, last)
                if s.pos < lo { s.pos = lo; s.vel = 0 }
                else if s.pos > hi { s.pos = hi; s.vel = 0 }

                let step = s.pos - prev
                let speed = abs(step)
                // Fade out when nearly still; smoothed so speed jitter doesn't make choppy sound
                s.gain += (min(1.0, speed * 3.0) - s.gain) * gainAlpha

                // Above 1x: average along this frame's path (a low-pass against aliasing)
                let taps = min(max(Int(speed.rounded(.up)), 1), 64)
                var aL: Float = 0, aR: Float = 0
                for k in 0..<taps {
                    let p = min(max(prev + step * (Double(k) + 0.5) / Double(taps), 0), last)
                    let (x, y) = read(p)
                    aL += x; aR += y
                }
                let g = Float(s.gain) / Float(taps)
                oL = aL * g; oR = aR * g
            } else if s.playing {
                s.pos += 1
                if s.loopB >= 0 && s.pos >= s.loopB {
                    s.pos = s.loopA
                    s.wraps &+= 1
                } else if s.pos >= last {
                    s.pos = last
                    s.playing = false
                    ended = true
                }
                s.gain = 1
                (oL, oR) = read(s.pos)
            } else {
                s.gain = 0
            }
            outL[i] = oL
            outR[i] = oR
            sqL += oL * oL; sqR += oR * oR
        }

        lock.withLock { st in
            if st.epoch == startEpoch { st.pos = s.pos }
            st.vel = s.vel
            st.gain = s.gain
            st.since = s.since
            st.seen = s.seen
            st.wraps = s.wraps
            let n = Float(max(frameCount, 1))
            st.rmsL = max(st.rmsL, (sqL / n).squareRoot())
            st.rmsR = max(st.rmsR, (sqR / n).squareRoot())
            if ended { st.playing = false; st.finished = true }
        }
    }
}
