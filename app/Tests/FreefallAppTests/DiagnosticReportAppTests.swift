import Foundation
import FreefallClient
import FreefallCore
import Testing
@testable import FreefallApp

private final class CapturePasteboard: PasteboardWriting {
    var text: String?
    func write(_ text: String) -> Bool {
        self.text = text
        return true
    }
}

@MainActor
private func reportState(logDir: URL) -> (AppState, CapturePasteboard) {
    KeychainStore.service = "ai.freefall.report-tests"
    let suite = "ai.freefall.app.report-tests"
    let store = UserDefaults(suiteName: suite)!
    store.removePersistentDomain(forName: suite)
    let s = AppState(store: store)
    s.keyIsSaved = { _ in true }
    s.brainKeys = { _ in ["OPENAI_API_KEY": "sk-proj-reportsecret1234567890"] }
    s.provider = "OpenAI"
    s.model = "gpt-6-luna"
    s.readPermissions = { .init(screenRecording: true, accessibility: true, microphone: .allowed) }
    s.brain.logURL = logDir.appendingPathComponent("brain.log")
    let board = CapturePasteboard()
    s.pasteboard = board
    return (s, board)
}

/// The brain stopped on an error and restarted: the report still carries
/// that error from brain.1.log, and never the request, the key or the
/// model's words about the screen.
@MainActor @Test func copyAReportCarriesTheLastErrorButNoRequestKeyOrScreenText() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("report-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let (s, board) = reportState(logDir: dir)
    try "task 1 done: Paid Dana 420 dollars on the bank page\nImportError: python-socks is required\n"
        .write(to: s.brain.logURL, atomically: true, encoding: .utf8)
    BrainLogs.rotate(s.brain.logURL)  // what a restart does
    try "brain listening on ws://127.0.0.1:8765\n".write(to: s.brain.logURL, atomically: true, encoding: .utf8)
    s.tasks = [TaskRecord(id: "a", title: "pay Dana 420 dollars", state: "done", started: Date(timeIntervalSinceNow: -3),
                          ended: Date(), mode: "background")]
    s.answer = "Model call failed (openai:gpt-6-luna): key sk-proj-reportsecret1234567890 refused"
    s.answerIsProblem = true

    s.copyReport()
    let text = try #require(board.text)
    #expect(s.answerNote == "Report copied")
    #expect(text.contains("Model: OpenAI / gpt-6-luna, key: saved"))
    #expect(text.contains("Last task: done, background mode, 0 steps"))
    #expect(text.contains("--- brain.log: 1 lines kept, 0 left out ---"))
    #expect(text.contains("--- brain.1.log: 2 lines kept, 0 left out ---"))
    #expect(text.contains("ImportError: python-socks is required"))
    #expect(text.contains("Last problem: Model call failed (openai:gpt-6-luna): key [redacted] refused"))
    #expect(!text.contains("sk-proj-reportsecret"))
    #expect(!text.contains("Dana"), "neither the request nor the model's summary")
}

/// No socket or playback. Copying after a disconnect still explains a missing reply.
@MainActor @Test func reportKeepsLastLiveCountsAcrossDisconnect() {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("report-\(UUID().uuidString)")
    let (s, _) = reportState(logDir: dir)
    #expect(!s.diagnosticReport().contains("Last Live playback"))
    s.session = ClientSession(config: SessionConfig())
    s.session?.startLive(provider: "fake:private-provider")
    let line = "Last Live playback: received=0 bytes=0 scheduled=0 playedBack=0"
    #expect(s.diagnosticReport().contains(line))
    s.session = nil
    let report = s.diagnosticReport()
    #expect(report.contains(line))
    #expect(!report.contains("private-provider"))
}
