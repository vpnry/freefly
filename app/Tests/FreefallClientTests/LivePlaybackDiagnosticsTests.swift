import FreefallCore
import Testing
@testable import FreefallClient

/// No audio device. A stopped player can still call back for discarded buffers.
@Suite struct LivePlaybackDiagnosticsTests {
    @Test func interruptionInvalidatesOnlyEarlierBuffers() throws {
        let log = LivePlaybackDiagnostics()
        #expect(log.snapshot == nil)
        log.begin()
        log.receive(bytes: 1_920, dropped: false)
        let old = try #require(log.scheduled())
        log.flush(.interrupted)
        log.receive(bytes: 3_840, dropped: false)
        let next = try #require(log.scheduled())
        log.playedBack(old)
        #expect(log.snapshot?.playedBack == 0)
        log.playedBack(next)
        let counts = try #require(log.snapshot)
        #expect(counts.received == 2 && counts.bytes == 5_760)
        #expect(counts.scheduled == 2 && counts.playedBack == 1)
        #expect(counts.flushes == [.interrupted: 1])
    }

    @Test func stopAndItsAcknowledgementLeaveOneFrozenSnapshot() throws {
        let log = LivePlaybackDiagnostics()
        log.begin()
        log.receive(bytes: 48, dropped: false)
        let old = try #require(log.scheduled())
        log.flush(.stopped)
        log.flush(.ended)
        log.receive(bytes: 48, dropped: true)
        #expect(log.snapshot?.flushes == [.stopped: 1])
        #expect(log.snapshot?.received == 1)
        log.begin()
        log.playedBack(old)
        #expect(log.snapshot == DiagnosticReport.LivePlayback())
    }

    @Test(arguments: [false, true])
    func restartWithStopAcknowledgement(afterStart: Bool) throws {
        let log = LivePlaybackDiagnostics()
        log.begin()
        log.confirmStart()
        let old = try #require(log.scheduled())
        log.flush(.stopped)
        if !afterStart { log.flush(.ended) }
        log.begin()
        if afterStart { log.flush(.ended) }
        log.confirmStart()
        log.receive(bytes: 1_920, dropped: false)
        let current = try #require(log.scheduled())
        log.playedBack(old)
        log.playedBack(current)
        let counts = try #require(log.snapshot)
        #expect(counts.received == 1 && counts.bytes == 1_920)
        #expect(counts.scheduled == 1 && counts.playedBack == 1)
        #expect(counts.flushes.isEmpty)
    }

    @Test func confirmationPreservesEarlyAudioAndCannotReopenAnEndedSession() throws {
        let log = LivePlaybackDiagnostics()
        log.begin()
        log.receive(bytes: 48, dropped: false)
        let ticket = try #require(log.scheduled())
        log.confirmStart()
        log.playedBack(ticket)
        #expect(log.snapshot?.playedBack == 1)
        log.flush(.ended)
        log.confirmStart()
        #expect(log.scheduled() == nil)
    }

    @Test func lateStartAfterStopDoesNotResumeCounting() {
        let log = LivePlaybackDiagnostics()
        log.begin()
        log.flush(.ended)
        log.flush(.stopped)
        log.confirmStart()
        #expect(log.scheduled() == nil)
    }

    @Test func distinguishDroppedBuffersFromAnIdleEngineOrPlayer() throws {
        let log = LivePlaybackDiagnostics()
        log.begin()
        log.receive(bytes: 100, dropped: true)
        log.receive(bytes: 100, dropped: false)
        log.drop(startFailed: true)
        log.receive(bytes: 100, dropped: false)
        _ = log.scheduled(engineRunning: false, nodePlaying: true)
        log.receive(bytes: 100, dropped: false)
        _ = log.scheduled(engineRunning: true, nodePlaying: false)
        let counts = try #require(log.snapshot)
        #expect(counts.received == 4 && counts.scheduled == 2)
        #expect(counts.dropped == 2 && counts.startFailures == 1)
        #expect(counts.engineStopped == 1 && counts.nodeStopped == 1)
    }
}
