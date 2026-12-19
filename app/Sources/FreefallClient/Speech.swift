import AVFoundation
import Foundation

/// Spoken replies: every `say` line is spoken as it arrives.
///
/// The default engine is the on-device voice (AVSpeechSynthesizer): no key,
/// no network. The optional cloud voices use the OpenAI or Gemini key the app
/// already keeps for the brain, stream PCM and start playing on the first
/// chunk. They are off by default and fall back to the on-device voice without
/// a key. `stop()` silences any engine at once (talk shortcut, Esc).
public protocol SpeechEngine: AnyObject {
    var name: String { get }
    /// Queue one line; lines play in order.
    func speak(_ text: String)
    /// Stop now and drop everything queued.
    func stop()
}

/// What the user picked in Settings > Voice.
public struct SpeechSettings: Equatable, Sendable {
    public enum Engine: String, CaseIterable, Sendable {
        case system  // on-device, default
        case openai  // cloud, optional
        case gemini  // cloud (Gemini Live), optional
    }

    /// Spoken replies are opt-in: off unless the user turned them on.
    public var enabled = false
    public var engine: Engine = .system
    /// On-device: an AVSpeechSynthesisVoice identifier (nil = the system
    /// voice for the user's language). Cloud: an OpenAI or Gemini voice name.
    public var voice: String?
    /// Optional cloud TTS model override (nil = engine default).
    public var model: String?
    /// 0...1, 0.5 is normal speed.
    public var rate: Double = 0.5

    public init(enabled: Bool = false, engine: Engine = .system, voice: String? = nil, model: String? = nil,
                rate: Double = 0.5) {
        self.enabled = enabled
        self.engine = engine
        self.voice = voice
        self.model = model
        self.rate = rate
    }

    public static let cloudVoices = ["alloy", "ash", "coral", "echo", "fable", "nova", "onyx", "sage", "shimmer"]
    public static let geminiVoices = ["Aoede", "Charon", "Fenrir", "Kore", "Leda", "Orus", "Puck", "Zephyr"]
    public static let openAIModels = ["gpt-4o-mini-tts", "tts-1", "tts-1-hd"]
    public static let geminiModels = ["gemini-4-live", "gemini-live-1"]
}

public enum Speech {
    /// The engine for these settings, or nil when voice is off. Cloud voices
    /// need their provider key; without one the on-device voice speaks.
    public static func make(_ s: SpeechSettings, openAIKey: () -> String?,
                            geminiKey: () -> String? = { nil }) -> SpeechEngine? {
        guard s.enabled else { return nil }
        let local = SystemSpeech(voice: s.engine == .system ? s.voice : nil, rate: s.rate)
        let customModel = s.model?.trimmingCharacters(in: .whitespacesAndNewlines)
        let chosenModel = (customModel?.isEmpty == false) ? customModel : nil
        if s.engine == .openai, let key = openAIKey()?.trimmingCharacters(in: .whitespacesAndNewlines), !key.isEmpty {
            let voice = s.voice.flatMap { SpeechSettings.cloudVoices.contains($0) ? $0 : nil } ?? "alloy"
            return OpenAISpeech(key: key, voice: voice, model: chosenModel ?? OpenAISpeech.defaultModel,
                                rate: s.rate, fallback: local)
        }
        if s.engine == .gemini, let key = geminiKey()?.trimmingCharacters(in: .whitespacesAndNewlines), !key.isEmpty {
            let voice = s.voice.flatMap { SpeechSettings.geminiVoices.contains($0) ? $0 : nil } ?? "Kore"
            return GeminiSpeech(key: key, voice: voice, model: chosenModel ?? GeminiSpeech.defaultModel,
                                rate: s.rate, fallback: local)
        }
        return local
    }
}

// MARK: - On-device

public final class SystemSpeech: SpeechEngine {
    public let name = "system"
    let synth = AVSpeechSynthesizer()
    let voice: AVSpeechSynthesisVoice?
    let rate: Float

    public init(voice: String? = nil, rate: Double = 0.5) {
        self.voice = voice.flatMap { AVSpeechSynthesisVoice(identifier: $0) }
        // AVSpeechUtterance's own scale: 0...1, default 0.5.
        let lo = Double(AVSpeechUtteranceMinimumSpeechRate), hi = Double(AVSpeechUtteranceMaximumSpeechRate)
        self.rate = Float(lo + (hi - lo) * min(1, max(0, rate)))
    }

    /// The utterance `speak` plays for a line; nil for a blank one.
    public func utterance(_ text: String) -> AVSpeechUtterance? {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return nil }
        let u = AVSpeechUtterance(string: t)
        u.voice = voice
        u.rate = rate
        return u
    }

    public func speak(_ text: String) {
        guard let u = utterance(text) else { return }
        synth.speak(u)  // queued after anything still speaking
    }

    public func stop() { synth.stopSpeaking(at: .immediate) }

    /// Installed voices for the Settings picker: (identifier, "Name (language)").
    public static var voices: [(id: String, name: String)] {
        AVSpeechSynthesisVoice.speechVoices()
            .sorted { ($0.language, $0.name) < ($1.language, $1.name) }
            .map { ($0.identifier, "\($0.name) (\($0.language))") }
    }
}

// MARK: - Cloud (OpenAI), streamed

/// Where streamed PCM16 24 kHz mono audio goes. `VoicePlayer` plays it.
public protocol PCMSink: AnyObject {
    func play(_ pcm: Data)
    func flush()
}

extension VoicePlayer: PCMSink {}

public final class OpenAISpeech: SpeechEngine {
    public let name = "openai"
    public static let endpoint = URL(string: "https://api.openai.com/v1/audio/speech")!
    public static let defaultModel = "gpt-4o-mini-tts"
    public static let model = defaultModel
    /// 100 ms of PCM16 at 24 kHz: the first chunk played, and each after it.
    static let chunkBytes = 4_800

    /// Bytes of the response body as they arrive; throws on a non-2xx status.
    public typealias Fetch = (URLRequest) -> AsyncThrowingStream<Data, Error>

    let key: String
    let voice: String
    public let model: String
    let speed: Double
    let sink: PCMSink
    let fetch: Fetch
    let fallback: SpeechEngine?
    /// Plain-words errors (never the key), for the client log.
    public var onError: ((String) -> Void)?

    private let lock = NSLock()
    private var queue: [String] = []
    private var worker: Task<Void, Never>?
    private var generation = 0

    public init(key: String, voice: String = "alloy", model: String = OpenAISpeech.defaultModel,
                rate: Double = 0.5, sink: PCMSink = VoicePlayer(),
                fallback: SpeechEngine? = nil, fetch: @escaping Fetch = OpenAISpeech.urlSessionFetch) {
        self.key = key
        self.voice = voice
        let trimmed = model.trimmingCharacters(in: .whitespacesAndNewlines)
        self.model = trimmed.isEmpty ? Self.defaultModel : trimmed
        // 0.5 -> 1x; 0 -> 0.5x; 1 -> 2x (the API takes 0.25...4).
        self.speed = pow(2, (min(1, max(0, rate)) - 0.5) * 2)
        self.sink = sink
        self.fallback = fallback
        self.fetch = fetch
    }

    public func request(for text: String) -> URLRequest {
        var r = URLRequest(url: Self.endpoint)
        r.httpMethod = "POST"
        r.timeoutInterval = 20
        r.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        r.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let body: [String: Any] = ["model": model, "input": text, "voice": voice, "response_format": "pcm",
                                   "speed": (speed * 100).rounded() / 100]
        r.httpBody = try? JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])
        return r
    }

    public func speak(_ text: String) {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return }
        lock.lock()
        queue.append(String(t.prefix(4_000)))
        let start = worker == nil
        let gen = generation
        if start { worker = Task { [weak self] in await self?.drain(gen) } }
        lock.unlock()
    }

    public func stop() {
        lock.lock()
        generation += 1
        queue.removeAll()
        worker?.cancel()
        worker = nil
        lock.unlock()
        sink.flush()
        fallback?.stop()
    }

    func next(_ gen: Int) -> String? {
        lock.lock()
        defer { lock.unlock() }
        guard gen == generation, !queue.isEmpty else {
            if gen == generation { worker = nil }
            return nil
        }
        return queue.removeFirst()
    }

    func current(_ gen: Int) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return gen == generation && !Task.isCancelled
    }

    /// One line at a time; each line's audio is scheduled while it streams,
    /// so the player starts on the first chunk and lines stay in order.
    func drain(_ gen: Int) async {
        while let text = next(gen) {
            var pending = Data()
            var played = false
            do {
                for try await bytes in fetch(request(for: text)) {
                    guard current(gen) else { return }
                    pending.append(bytes)
                    while pending.count >= Self.chunkBytes {
                        sink.play(pending.prefix(Self.chunkBytes))
                        pending.removeFirst(Self.chunkBytes)
                        played = true
                    }
                }
                guard current(gen) else { return }
                let even = pending.count - pending.count % 2
                if even > 0 { sink.play(pending.prefix(even)); played = true }
            } catch {
                guard current(gen) else { return }
                onError?("cloud voice failed: \(Self.describe(error)); using the on-device voice")
                if !played { fallback?.speak(text) }
            }
        }
    }

    public enum FetchError: Error, Equatable { case status(Int) }

    static func describe(_ error: Error) -> String {
        if case FetchError.status(let code) = error { return "HTTP \(code)" }
        return (error as? URLError).map { "network error \($0.code.rawValue)" } ?? "error"
    }

    /// URLSession streaming: yields the body in pieces as they arrive.
    public static func urlSessionFetch(_ request: URLRequest) -> AsyncThrowingStream<Data, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    let (bytes, response) = try await URLSession.shared.bytes(for: request)
                    if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
                        throw FetchError.status(http.statusCode)
                    }
                    var buf = Data()
                    buf.reserveCapacity(chunkBytes)
                    for try await b in bytes {
                        buf.append(b)
                        if buf.count >= chunkBytes {
                            continuation.yield(buf)
                            buf = Data()
                            buf.reserveCapacity(chunkBytes)
                        }
                    }
                    if !buf.isEmpty { continuation.yield(buf) }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}

// MARK: - Cloud (Gemini Live), streamed verbatim TTS

public final class GeminiSpeech: SpeechEngine {
    public let name = "gemini"
    public static let endpoint = URL(string: "wss://generativelanguage.googleapis.com/ws/google.ai.generativelanguage.v1beta.GenerativeService.BidiGenerateContent")!
    public static let defaultModel = "gemini-4-live"
    /// 100 ms of PCM16 at 24 kHz.
    static let chunkBytes = 4_800

    /// Streams raw PCM16 24 kHz mono bytes returned by Gemini Live for one line.
    public typealias Stream = (URLRequest, _ setupJSON: String, _ clientJSON: String) -> AsyncThrowingStream<Data, Error>

    let key: String
    let voice: String
    public let model: String
    let rate: Double
    let sink: PCMSink
    let stream: Stream
    let fallback: SpeechEngine?
    /// Plain-words errors (never the key), for the client log.
    public var onError: ((String) -> Void)?

    private let lock = NSLock()
    private var queue: [String] = []
    private var worker: Task<Void, Never>?
    private var generation = 0

    public init(key: String, voice: String = "Kore", model: String = GeminiSpeech.defaultModel,
                rate: Double = 0.5, sink: PCMSink = VoicePlayer(),
                fallback: SpeechEngine? = nil, stream: @escaping Stream = GeminiSpeech.urlSessionStream) {
        self.key = key
        self.voice = voice
        let trimmed = model.trimmingCharacters(in: .whitespacesAndNewlines)
        let stripped = trimmed.hasPrefix("models/") ? String(trimmed.dropFirst("models/".count)) : trimmed
        self.model = stripped.isEmpty ? Self.defaultModel : stripped
        self.rate = min(1, max(0, rate))
        self.sink = sink
        self.fallback = fallback
        self.stream = stream
    }

    public func request() -> URLRequest {
        var r = URLRequest(url: Self.endpoint)
        r.timeoutInterval = 20
        // Keep the API key in the request header, never in the URL.
        r.setValue(key, forHTTPHeaderField: "x-goog-api-key")
        return r
    }

    public func setupPayload() -> [String: Any] {
        var genCfg: [String: Any] = ["responseModalities": ["AUDIO"]]
        if !voice.isEmpty {
            genCfg["speechConfig"] = ["voiceConfig": ["prebuiltVoiceConfig": ["voiceName": voice]]]
        }
        var instruction = "You are a text-to-speech reader. Read the exact text provided by the user aloud verbatim, without adding or omitting any words."
        if rate < 0.35 {
            instruction += " Speak slowly and clearly."
        } else if rate > 0.65 {
            instruction += " Speak at a brisk, natural pace."
        }
        return [
            "setup": [
                "model": "models/\(model)",
                "generationConfig": genCfg,
                "systemInstruction": ["parts": [["text": instruction]]],
            ]
        ]
    }

    public func clientPayload(for text: String) -> [String: Any] {
        [
            "clientContent": [
                "turns": [["role": "user", "parts": [["text": text]]]],
                "turnComplete": true,
            ]
        ]
    }

    public func speak(_ text: String) {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return }
        lock.lock()
        queue.append(String(t.prefix(4_000)))
        let start = worker == nil
        let gen = generation
        if start { worker = Task { [weak self] in await self?.drain(gen) } }
        lock.unlock()
    }

    public func stop() {
        lock.lock()
        generation += 1
        queue.removeAll()
        worker?.cancel()
        worker = nil
        lock.unlock()
        sink.flush()
        fallback?.stop()
    }

    func next(_ gen: Int) -> String? {
        lock.lock()
        defer { lock.unlock() }
        guard gen == generation, !queue.isEmpty else {
            if gen == generation { worker = nil }
            return nil
        }
        return queue.removeFirst()
    }

    func current(_ gen: Int) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return gen == generation && !Task.isCancelled
    }

    func drain(_ gen: Int) async {
        while let text = next(gen) {
            guard let setupData = try? JSONSerialization.data(withJSONObject: setupPayload(), options: [.sortedKeys]),
                  let clientData = try? JSONSerialization.data(withJSONObject: clientPayload(for: text), options: [.sortedKeys]) else {
                fallback?.speak(text)
                continue
            }
            let setupJSON = String(decoding: setupData, as: UTF8.self)
            let clientJSON = String(decoding: clientData, as: UTF8.self)
            var pending = Data()
            var played = false
            do {
                for try await bytes in stream(request(), setupJSON, clientJSON) {
                    guard current(gen) else { return }
                    pending.append(bytes)
                    while pending.count >= Self.chunkBytes {
                        sink.play(pending.prefix(Self.chunkBytes))
                        pending.removeFirst(Self.chunkBytes)
                        played = true
                    }
                }
                guard current(gen) else { return }
                let even = pending.count - pending.count % 2
                if even > 0 { sink.play(pending.prefix(even)); played = true }
            } catch {
                guard current(gen) else { return }
                onError?("Gemini voice failed: \(Self.describe(error)); using the on-device voice")
                if !played { fallback?.speak(text) }
            }
        }
    }

    public enum StreamError: Error, Equatable {
        case setupFailed
        case serverError(String)
        case closed(Int)
    }

    static func describe(_ error: Error) -> String {
        switch error {
        case StreamError.setupFailed: return "setup failed"
        case StreamError.serverError(let code): return code
        case StreamError.closed(let code): return "closed (\(code))"
        case let urlErr as URLError: return "network error \(urlErr.code.rawValue)"
        default: return "error"
        }
    }

    static func decodeMessage(_ raw: String) -> [String: Any]? {
        guard let data = raw.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        return obj
    }

    /// URLSession WebSocket streaming against Gemini Live `BidiGenerateContent`.
    public static func urlSessionStream(_ request: URLRequest, setupJSON: String,
                                        clientJSON: String) -> AsyncThrowingStream<Data, Error> {
        AsyncThrowingStream { continuation in
            let session = URLSession(configuration: .ephemeral)
            let ws = session.webSocketTask(with: request)
            ws.maximumMessageSize = 16 << 20
            ws.resume()
            let task = Task {
                defer {
                    ws.cancel(with: .normalClosure, reason: nil)
                    session.invalidateAndCancel()
                }
                do {
                    try await ws.send(.string(setupJSON))
                    var ready = false
                    while !ready {
                        let msg = try await ws.receive()
                        let text: String? = switch msg {
                        case .string(let s): s
                        case .data(let d): String(decoding: d, as: UTF8.self)
                        @unknown default: nil
                        }
                        guard let text, let obj = decodeMessage(text) else { continue }
                        if let err = obj["error"] as? [String: Any] {
                            let label = (err["status"] as? String) ?? err["code"].map { "HTTP \($0)" } ?? "error"
                            throw StreamError.serverError(label)
                        }
                        if obj["setupComplete"] != nil || obj["setup_complete"] != nil {
                            ready = true
                        }
                    }
                    try await ws.send(.string(clientJSON))
                    while !Task.isCancelled {
                        let msg = try await ws.receive()
                        let text: String? = switch msg {
                        case .string(let s): s
                        case .data(let d): String(decoding: d, as: UTF8.self)
                        @unknown default: nil
                        }
                        guard let text, let obj = decodeMessage(text) else { continue }
                        if let err = obj["error"] as? [String: Any] {
                            let label = (err["status"] as? String) ?? err["code"].map { "HTTP \($0)" } ?? "error"
                            throw StreamError.serverError(label)
                        }
                        if let sc = (obj["serverContent"] ?? obj["server_content"]) as? [String: Any] {
                            if let turn = (sc["modelTurn"] ?? sc["model_turn"]) as? [String: Any],
                               let parts = turn["parts"] as? [[String: Any]] {
                                for p in parts {
                                    if (p["thought"] as? Bool) == true { continue }
                                    if let inline = (p["inlineData"] ?? p["inline_data"]) as? [String: Any],
                                       let b64 = inline["data"] as? String,
                                       let pcm = Data(base64Encoded: b64), !pcm.isEmpty {
                                        continuation.yield(pcm)
                                    }
                                }
                            }
                            if ((sc["turnComplete"] ?? sc["turn_complete"]) as? Bool) == true {
                                break
                            }
                        }
                    }
                    continuation.finish()
                } catch is CancellationError {
                    continuation.finish()
                } catch {
                    let code = ws.closeCode
                    if code != .invalid && code != .normalClosure {
                        continuation.finish(throwing: StreamError.closed(code.rawValue))
                    } else {
                        continuation.finish(throwing: error)
                    }
                }
            }
            continuation.onTermination = { _ in
                task.cancel()
                ws.cancel(with: .normalClosure, reason: nil)
                session.invalidateAndCancel()
            }
        }
    }
}
