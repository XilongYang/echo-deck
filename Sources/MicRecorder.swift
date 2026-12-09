import AVFoundation
import os

/// Microphone recording in memory, on a timeline with a movable write head: moving forward leaves a gap, moving back overwrites; writing can be paused while moving.
final class MicRecorder: @unchecked Sendable {
    private struct State {
        var writeIndex = 0
        var extent = 0
        var writing = true
        var rms: Float = 0
    }

    private let state = OSAllocatedUnfairLock(initialState: State())
    private let engine = AVAudioEngine()
    private(set) var timeline: AVAudioPCMBuffer?
    private var base: UnsafeMutablePointer<Float>?
    private(set) var capacity = 0
    private(set) var sampleRate: Double = 0

    var isFull: Bool { state.withLock { $0.writeIndex >= capacity } }

    var extentFrames: Int { state.withLock { max($0.extent, $0.writeIndex) } }

    func start(maxSeconds: Double) throws {
        let input = engine.inputNode
        let fmt = input.outputFormat(forBus: 0)
        guard fmt.sampleRate > 0, fmt.channelCount > 0 else {
            throw NSError(domain: "MicRecorder", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "Microphone unavailable"])
        }
        try prepare(sampleRate: fmt.sampleRate, maxSeconds: maxSeconds)
        input.installTap(onBus: 0, bufferSize: 1024, format: fmt) { [weak self] buf, _ in
            guard let self, let ch = buf.floatChannelData?[0] else { return }
            self.write(ch, count: Int(buf.frameLength))
        }
        engine.prepare()
        try engine.start()
    }

    func prepare(sampleRate sr: Double, maxSeconds: Double) throws {
        sampleRate = sr
        capacity = Int(sr * maxSeconds)
        guard let fmt = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sr,
                                      channels: 1, interleaved: false),
              let buf = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: AVAudioFrameCount(capacity)),
              let ch = buf.floatChannelData?[0] else {
            throw NSError(domain: "MicRecorder", code: 2,
                          userInfo: [NSLocalizedDescriptionKey: "Out of memory"])
        }
        buf.frameLength = AVAudioFrameCount(capacity)
        memset(ch, 0, capacity * MemoryLayout<Float>.stride)
        timeline = buf
        base = ch
        state.withLock { $0 = State() }
    }

    func write(_ samples: UnsafePointer<Float>, count n: Int) {
        guard let base else { return }
        var sq: Float = 0
        for i in 0..<n { sq += samples[i] * samples[i] }
        let rms = (sq / Float(max(n, 1))).squareRoot()
        state.withLock { st in
            st.rms = max(st.rms, rms)
            guard st.writing else { return }
            let m = min(n, max(capacity - st.writeIndex, 0))
            guard m > 0 else { return }
            (base + st.writeIndex).update(from: samples, count: m)
            st.writeIndex += m
            st.extent = max(st.extent, st.writeIndex)
        }
    }

    func setWriting(_ on: Bool) {
        state.withLock { $0.writing = on }
    }

    func seekWrite(seconds: Double) {
        let idx = min(max(Int(seconds * sampleRate), 0), capacity)
        state.withLock { $0.writeIndex = idx }
    }

    func takeLevel() -> Float {
        state.withLock { st in
            let r = st.rms
            st.rms = 0
            return r
        }
    }

    func stop() -> (samples: [Float], sampleRate: Double) {
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        return (snapshot(), sampleRate)
    }

    func snapshot() -> [Float] {
        guard let base else { return [] }
        let n = state.withLock { st -> Int in
            st.extent = max(st.extent, st.writeIndex)
            return st.extent
        }
        return Array(UnsafeBufferPointer(start: base, count: n))
    }
}
