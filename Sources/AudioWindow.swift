import AVFoundation
import os

/// Ring buffer for long audio: holds one contiguous range of absolute frames [start, end) around the playhead; frame i lives in slot i % capacity.
/// A background thread shrinks the valid range before overwriting slots and extends it after, so the audio thread only reads frames inside [start, end) and never waits on disk.
final class AudioWindow: @unchecked Sendable {
    let sampleRate: Double
    let totalFrames: Int
    let capacity: Int
    let left: UnsafeMutablePointer<Float>
    let right: UnsafeMutablePointer<Float>

    static let chunkSeconds = 0.5

    private struct Shared {
        var start = 0
        var end = 0
        var desiredLo = 0
        var desiredHi = 0
        var focus = 0
        var pumping = false
        var failed = false
    }

    private let shared = OSAllocatedUnfairLock(initialState: Shared())
    private let queue = DispatchQueue(label: "site.xilong.echodeck.audiowindow", qos: .userInitiated)
    private let file: AVAudioFile
    private let chunkBuffer: AVAudioPCMBuffer
    private let channelCount: Int
    private let chunkFrames: Int

    init(url: URL, windowSeconds: Double = 60) throws {
        let f = try AVAudioFile(forReading: url)
        let sr = f.processingFormat.sampleRate
        let total = Int(f.length)
        let cap = max(Int(windowSeconds * sr), 1)
        let chunk = max(Int(sr * Self.chunkSeconds), 1024)
        guard total > 1,
              let buf = AVAudioPCMBuffer(pcmFormat: f.processingFormat, frameCapacity: AVAudioFrameCount(chunk)) else {
            throw NSError(domain: "EchoDeck", code: 10, userInfo: [NSLocalizedDescriptionKey: "empty or unreadable audio"])
        }
        file = f
        chunkBuffer = buf
        sampleRate = sr
        totalFrames = total
        capacity = min(cap, total)
        channelCount = Int(f.processingFormat.channelCount)
        chunkFrames = chunk
        left = .allocate(capacity: capacity)
        right = .allocate(capacity: capacity)
        left.initialize(repeating: 0, count: capacity)
        right.initialize(repeating: 0, count: capacity)
    }

    deinit {
        left.deallocate()
        right.deallocate()
    }

    // MARK: Audio thread

    func range() -> (Int, Int) {
        shared.withLock { ($0.start, $0.end) }
    }

    // MARK: Main thread

    /// Set the desired range; changes within `hysteresis` of the old range are ignored so playback doesn't trigger a read every frame.
    func setDesired(lo: Int, hi: Int, focus: Int, hysteresis: Int = 0) {
        var kick = false
        shared.withLock { s in
            let lo = max(0, lo), hi = min(totalFrames, hi)
            guard hi > lo, hi - lo <= capacity else { return }
            s.focus = focus
            let hasDesired = s.desiredHi > s.desiredLo
            if hasDesired, abs(lo - s.desiredLo) <= hysteresis, abs(hi - s.desiredHi) <= hysteresis { return }
            s.desiredLo = lo
            s.desiredHi = hi
            if !s.pumping && !s.failed { s.pumping = true; kick = true }
        }
        if kick { queue.async { [weak self] in self?.step() } }
    }

    /// Big jump: make sure the area around `frame` is loaded, reading it synchronously if not.
    func prepareSync(around frame: Int, behind: Int? = nil, ahead: Int? = nil) {
        let f = min(max(frame, 0), totalFrames - 1)
        let bh = behind ?? Int(sampleRate * 0.5)
        let ah = ahead ?? Int(sampleRate * 2.5)
        let needLo = max(0, f - bh), needHi = min(totalFrames, f + ah)
        let covered = shared.withLock { $0.start <= needLo && $0.end >= needHi && $0.end > $0.start }
        if covered { return }

        let lo = max(0, min(f - capacity / 3, totalFrames - capacity))
        setDesired(lo: lo, hi: min(totalFrames, lo + capacity), focus: f)
        queue.sync { [self] in
            let s0 = shared.withLock { ($0.start, $0.end) }
            var cur: Int
            if s0.1 > s0.0, s0.0 <= needLo, s0.1 > needLo, needHi - s0.0 <= capacity {
                cur = s0.1
            } else {
                shared.withLock { $0.start = needLo; $0.end = needLo }
                cur = needLo
            }
            while cur < needHi {
                let n = min(chunkFrames, needHi - cur)
                guard readChunk(from: cur, count: n) else { break }
                cur += n
                shared.withLock { $0.end = cur }
            }
        }
    }

    func waitUntilIdle() {
        while shared.withLock({ $0.pumping }) { queue.sync {} }
    }

    // MARK: Background thread

    /// One chunk per step, then requeue, so `prepareSync` can interleave.
    private func step() {
        let st = shared.withLock { $0 }
        let lo = st.desiredLo, hi = st.desiredHi
        var s = st.start, e = st.end

        if e <= s || e <= lo || s >= hi {
            let a = min(max(st.focus - chunkFrames / 4, lo), hi - 1)
            shared.withLock { $0.start = a; $0.end = a }
            let n = min(chunkFrames, hi - a)
            if readChunk(from: a, count: n) { shared.withLock { $0.end = a + n } } else { fail(); return }
            requeue()
            return
        }

        if s < lo || e > hi {
            s = max(s, lo); e = min(e, hi)
            shared.withLock { $0.start = s; $0.end = e }
        }
        if e < hi {
            let n = min(chunkFrames, hi - e)
            if readChunk(from: e, count: n) { shared.withLock { $0.end = e + n } } else { fail(); return }
        } else if s > lo {
            let n = min(chunkFrames, s - lo)
            if readChunk(from: s - n, count: n) { shared.withLock { $0.start = s - n } } else { fail(); return }
        } else {
            let again = shared.withLock { st -> Bool in
                if st.start == st.desiredLo && st.end == st.desiredHi { st.pumping = false; return false }
                return true
            }
            if again { requeue() }
            return
        }
        requeue()
    }

    private func requeue() {
        queue.async { [weak self] in self?.step() }
    }

    private func fail() {
        shared.withLock { $0.failed = true; $0.pumping = false }
    }

    private func readChunk(from: Int, count: Int) -> Bool {
        guard count > 0, from >= 0, from + count <= totalFrames else { return count == 0 }
        do {
            file.framePosition = AVAudioFramePosition(from)
            try file.read(into: chunkBuffer, frameCount: AVAudioFrameCount(count))
        } catch {
            return false
        }
        // Compressed files can yield fewer frames than declared: zero-fill instead of failing
        let got = chunkBuffer.floatChannelData == nil ? 0 : Int(chunkBuffer.frameLength)
        let ch = chunkBuffer.floatChannelData
        var done = 0
        while done < count {
            let slot = (from + done) % capacity
            let m = min(count - done, capacity - slot)
            let real = max(0, min(m, got - done))
            if let ch, real > 0 {
                (left + slot).update(from: ch[0] + done, count: real)
                (right + slot).update(from: ch[channelCount > 1 ? 1 : 0] + done, count: real)
            }
            if real < m {
                (left + slot + real).update(repeating: 0, count: m - real)
                (right + slot + real).update(repeating: 0, count: m - real)
            }
            done += m
        }
        return true
    }
}
