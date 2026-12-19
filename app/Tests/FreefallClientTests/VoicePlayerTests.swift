import AVFoundation
import Foundation
import Testing
@testable import FreefallClient

private final class FakeVoiceDriver: VoiceAudioDriver {
    var engineRunning = false
    var nodePlaying = false
    var onConfigChange: (() -> Void)?

    var startCalls: [Bool] = []
    var scheduledBuffers: [AVAudioPCMBuffer] = []
    var pendingCompletions: [@Sendable () -> Void] = []
    var stopNodeCalls = 0
    var stopEngineCalls = 0
    var startError: Error?

    func ensureStarted(format: AVAudioFormat, reconnect: Bool) throws -> Bool {
        startCalls.append(reconnect)
        if let err = startError { throw err }
        let restarted = (!engineRunning || !nodePlaying) && !startCalls.dropLast().isEmpty
        engineRunning = true
        nodePlaying = true
        return restarted || (reconnect && startCalls.count > 1)
    }

    func schedule(_ buffer: AVAudioPCMBuffer, onPlayed: @escaping @Sendable () -> Void) {
        scheduledBuffers.append(buffer)
        pendingCompletions.append(onPlayed)
    }

    func stopNode() {
        stopNodeCalls += 1
        nodePlaying = false
        pendingCompletions.removeAll()
    }

    func stopEngine() {
        stopEngineCalls += 1
        nodePlaying = false
        engineRunning = false
        pendingCompletions.removeAll()
    }

    func completeNext() {
        guard !pendingCompletions.isEmpty else { return }
        pendingCompletions.removeFirst()()
    }

    func completeAll() {
        while !pendingCompletions.isEmpty {
            pendingCompletions.removeFirst()()
        }
    }
}

@Suite struct VoicePlayerTests {
    private func pcmBytes(_ byteCount: Int, fill: UInt8 = 1) -> Data {
        Data(repeating: fill, count: byteCount)
    }

    @Test func prebuffersInitialChunksAndSchedulesSubsequentOnesImmediately() {
        let driver = FakeVoiceDriver()
        let player = VoicePlayer(driver: driver, prebufferBytes: 4_800, prebufferTimeout: 5.0)
        var events: [String] = []
        player.onState = { ev, _ in events.append(ev) }

        player.play(pcmBytes(2_400))
        #expect(driver.scheduledBuffers.isEmpty)
        #expect(player.stats.chunksIn == 1 && player.stats.bytesIn == 2_400)

        player.play(pcmBytes(2_400))
        #expect(driver.scheduledBuffers.count == 1)
        #expect(driver.scheduledBuffers[0].frameLength == 2_400)
        #expect(events == ["start"])

        // Once pre-buffering ends, further chunks in the same utterance schedule at once.
        player.play(pcmBytes(960))
        #expect(driver.scheduledBuffers.count == 2)
        #expect(driver.scheduledBuffers[1].frameLength == 480)
        #expect(player.stats.scheduled == 2 && player.stats.active == 2)
    }

    @Test func shortUtteranceFlushesViaTimeout() throws {
        let driver = FakeVoiceDriver()
        let player = VoicePlayer(driver: driver, prebufferBytes: 4_800, prebufferTimeout: 0.03)
        let started = DispatchSemaphore(value: 0)
        player.onState = { ev, _ in
            if ev == "start" { started.signal() }
        }

        player.play(pcmBytes(600))
        #expect(driver.scheduledBuffers.isEmpty)
        #expect(started.wait(timeout: .now() + 1.0) == .success)
        #expect(driver.scheduledBuffers.count == 1)
        #expect(driver.scheduledBuffers[0].frameLength == 300)
    }

    @Test func oddByteChunksCarryTrailingByteWithoutDropping() {
        let driver = FakeVoiceDriver()
        let player = VoicePlayer(driver: driver, prebufferBytes: 4, prebufferTimeout: 5.0)

        player.play(Data([0x01, 0x02, 0x03]))
        #expect(driver.scheduledBuffers.isEmpty)  // only 2 bytes ready (< 4), 0x03 carried

        player.play(Data([0x04, 0x05, 0x06]))
        #expect(driver.scheduledBuffers.count == 1)
        // Combined 6 bytes = 3 samples
        #expect(driver.scheduledBuffers[0].frameLength == 3)
        #expect(player.stats.bytesIn == 6)
    }

    @Test func flushDropsPendingCancelsPrebufferAndIgnoresStaleCompletions() {
        let driver = FakeVoiceDriver()
        let player = VoicePlayer(driver: driver, prebufferBytes: 4_800, prebufferTimeout: 5.0)
        var events: [String] = []
        player.onState = { ev, _ in events.append(ev) }

        player.play(pcmBytes(4_800))
        #expect(driver.scheduledBuffers.count == 1)
        let staleCompletion = driver.pendingCompletions[0]

        player.flush()
        #expect(driver.stopNodeCalls == 1)
        #expect(player.stats.flushes == 1)
        #expect(player.stats.active == 0)
        #expect(events.contains("flush"))

        // A stale completion from before flush must not bump `played` or emit `drained`.
        staleCompletion()
        #expect(player.stats.played == 0)
        #expect(!events.contains("drained"))

        // Next utterance pre-buffers again cleanly.
        player.play(pcmBytes(1_200))
        #expect(driver.scheduledBuffers.count == 1)
        player.play(pcmBytes(3_600))
        #expect(driver.scheduledBuffers.count == 2)
    }

    @Test func configChangeRecoversDriverAndContinuesPlayback() {
        let driver = FakeVoiceDriver()
        let player = VoicePlayer(driver: driver, prebufferBytes: 4_800, prebufferTimeout: 5.0)
        var events: [String] = []
        let restarted = DispatchSemaphore(value: 0)
        player.onState = { ev, _ in
            events.append(ev)
            if ev == "restart" { restarted.signal() }
        }

        player.play(pcmBytes(4_800))
        #expect(driver.scheduledBuffers.count == 1)

        driver.engineRunning = false
        driver.nodePlaying = false
        driver.onConfigChange?()

        #expect(restarted.wait(timeout: .now() + 1.0) == .success)
        #expect(events.contains("config_change"))
        #expect(player.stats.configChanges == 1)
        #expect(player.stats.restarts == 1)

        player.play(pcmBytes(1_200))
        #expect(driver.scheduledBuffers.count == 2)
        #expect(driver.engineRunning && driver.nodePlaying)
    }

    @Test func drainedFiresWhenAllScheduledBuffersFinish() {
        let driver = FakeVoiceDriver()
        let player = VoicePlayer(driver: driver, prebufferBytes: 4_800, prebufferTimeout: 5.0)
        var events: [String] = []
        player.onState = { ev, _ in events.append(ev) }

        player.play(pcmBytes(4_800))
        player.play(pcmBytes(1_200))
        #expect(driver.scheduledBuffers.count == 2)

        driver.completeNext()
        #expect(player.stats.played == 1 && player.stats.active == 1)
        #expect(!events.contains("drained"))

        driver.completeAll()
        #expect(player.stats.played == 2 && player.stats.active == 0)
        #expect(events.last == "drained")
    }

    @Test func pcmConverterExtractsEchoCancelledChannelFromMultiChannelVPFormat() throws {
        // Apple VoiceProcessingIO on macOS exposes a 7-channel 48 kHz deinterleaved format.
        let layout = AVAudioChannelLayout(layoutTag: kAudioChannelLayoutTag_DiscreteInOrder | 7)!
        let vpFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: 48_000,
            interleaved: false,
            channelLayout: layout
        )
        let converter = try #require(PCMConverter(from: vpFormat))
        let buf = try #require(AVAudioPCMBuffer(pcmFormat: vpFormat, frameCapacity: 960))
        buf.frameLength = 960
        let ch0 = buf.floatChannelData![0]
        for i in 0..<960 { ch0[i] = 0.25 * sin(Float(i) * 0.05) }
        // Channels 1..6 remain silent (zero)
        let out = converter.convert(buf)
        #expect(out.count >= 400 && out.count <= 520)  // ~480 samples at 24 kHz
        let maxAbs = out.map { abs(Int($0)) }.max() ?? 0
        #expect(maxAbs > 1_000)
    }
}
