import CoreGraphics
import Foundation
import Testing
@testable import FreefallClient
@testable import FreefallCore

/// Background `press cmd+q` terminates the target app via NSWorkspace/NSRunningApplication
/// rather than posting a process-targeted key chord that inactive apps ignore.
@Suite struct BackgroundQuitTests {
    func backgroundExecutor(pid: pid_t = 4242, terminateResult: Bool = true) -> (Executor, RecordingPoster, [pid_t]) {
        let poster = RecordingPoster()
        let ex = Executor(mode: .background, poster: poster)
        ex.resolveOpen = { _ in .app(path: "/Applications/Safari.app") }
        ex.performOpen = { _, _ in nil }
        ex.runningPID = { _ in pid }
        return (ex, poster, [])
    }

    @Test func isQuitRecognisesOnlyUnmodifiedCmdQ() {
        var held = HeldState()
        #expect(Executor.isQuit(["cmd", "q"], held: held))
        #expect(Executor.isQuit(["rightcmd", "q"], held: held))
        for keys in [["cmd", "shift", "q"], ["control", "cmd", "q"], ["cmd", "w"], ["q"], ["cmd"]] {
            #expect(!Executor.isQuit(keys, held: held), "\(keys)")
        }
        held.keys = ["shift"]
        #expect(!Executor.isQuit(["cmd", "q"], held: held))
    }

    @Test func backgroundCmdQTerminatesOpenedAppAndClearsLastPID() {
        let (ex, poster, _) = backgroundExecutor(pid: 4242)
        var terminated: [pid_t] = []
        ex.terminateApp = { pid in
            terminated.append(pid)
            return true
        }
        #expect(ex.execute(.open(target: "Safari"), mapping: nil).ok)
        #expect(ex.lastPID == 4242)

        let out = ex.execute(.press(keys: ["cmd", "q"]), mapping: nil)
        #expect(out.ok)
        #expect(out.via == "workspace")
        #expect(out.observed["quit"] == "terminated")
        #expect(terminated == [4242])
        #expect(poster.log.isEmpty)
        #expect(ex.lastPID == nil)
    }

    @Test func backgroundCmdQFallsBackToPidEventsWhenTerminateReturnsFalse() {
        let (ex, poster, _) = backgroundExecutor(pid: 4242)
        var terminated: [pid_t] = []
        ex.terminateApp = { pid in
            terminated.append(pid)
            return false
        }
        #expect(ex.execute(.open(target: "Safari"), mapping: nil).ok)

        let out = ex.execute(.press(keys: ["cmd", "q"]), mapping: nil)
        #expect(out.ok)
        #expect(out.via == "pid-events")
        #expect(terminated == [4242])
        #expect(poster.log.contains { $0.0.kind == .keyDown && $0.0.key == "q" && $0.1 == .process(4242) })
        #expect(ex.lastPID == 4242)
    }

    @Test func dryRunAndGuideNeverTerminateApps() {
        for mode in [InputMode.dryRun, .guide] {
            let poster = RecordingPoster()
            let ex = Executor(mode: mode, targetApp: "Safari", poster: poster)
            var called = false
            ex.terminateApp = { _ in
                called = true
                return true
            }
            let out = ex.execute(.press(keys: ["cmd", "q"]), mapping: nil)
            #expect(!called)
            #expect(out.ok == (mode == .dryRun))
        }
    }
}
