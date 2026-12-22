import AVFoundation
import AppKit
import FreefallCore

extension AXNode: ContextNode {}

/// Answers `ax.query`: the actionable elements of the target app (or, only
/// in a session without a target, the frontmost app) with their frames in
/// screenshot pixels. The brain matches spoken targets ("the search field",
/// "the second result") against these before it pays for a grounding model.
public enum AXSearch {
    static let roles: Set<String> = AXNode.textRoles.union(AXNode.pressRoles).union([
        "AXStaticText", "AXCell", "AXRow", "AXImage", "AXLink", "AXDisclosureTriangle",
    ])

    /// The app AX may read. With a target set, only that target: the process
    /// instance the capture is bound to (pid plus start time) when there is
    /// one, else the target by name, bundle id or pid; nil when it is not
    /// running. Never another app then, not even the frontmost one. Only a
    /// session without a target falls back to the frontmost app.
    public static func app(target: String?, bound: ProcessIdentity? = nil) -> NSRunningApplication? {
        if let t = target {
            if let b = bound {
                guard ProcessIdentity.stillBound(b, current: ProcessIdentity.of(b.pid)) else { return nil }
                return NSRunningApplication(processIdentifier: b.pid)
            }
            return ScreenCapturer.targetProcess(t)
        }
        let own = ProcessInfo.processInfo.processIdentifier
        if let f = Apps.frontmost, f.processIdentifier != own { return f }
        return nil
    }

    /// Password fields (NSSecureTextField reports role AXTextField with
    /// subrole AXSecureTextField) are listed by role and frame only, so their
    /// names and values never leave.
    public static func isSecure(role: String, subrole: String) -> Bool {
        ElementContext.isSecure(role: role, subrole: subrole)
    }

    /// The role the brain sees. A search field is a text field with subrole
    /// AXSearchField and is reported as AXSearchField: the safety gate lets
    /// Return there search without asking, and never trusts a field's label
    /// for that ("Email address" is a form field).
    public static func reportedRole(role: String, subrole: String) -> String {
        role == "AXTextField" && subrole == "AXSearchField" ? "AXSearchField" : role
    }

    public static func elements(of a: NSRunningApplication?, mapping: Mapping?, limit: Int = 300, maxNodes: Int = 4000) -> (String?, [AXElementInfo]) {
        let (name, found) = collect(of: a, mapping: mapping, limit: limit, maxNodes: maxNodes)
        return (name, found.map(\.1))
    }

    /// The walk behind `elements` and the element table (`ElementReader`):
    /// each listed element with its AX handle.
    static func collect(of a: NSRunningApplication?, mapping: Mapping?, limit: Int, maxNodes: Int) -> (String?, [(AXNode, AXElementInfo)]) {
        guard let a, let m = mapping else { return (nil, []) }
        let root = AXNode.application(pid: a.processIdentifier)
        var out: [(AXNode, AXElementInfo)] = []
        let windows = root.allWindows
        // Open menus, popovers, sheets and dialogs are walked first, so the
        // node and element caps never cut them for controls behind them.
        // Only this app's tree: the same root, the same secure-field rule.
        let transient = transientRoots(root, windows: windows)
        // Each node with the nearest named ancestor and the dialog text it
        // inherits (ElementContext), for the brain's safety gate, and the
        // open container it sits in (`layer`).
        // The last field is true only for an open container's own entry.
        var stack: [(AXNode, String, String, String?, Bool)] = windows.map { ($0, "", "", nil, false) }
        // An open container starts with the dialog text of the dialog it sits
        // in (a popover in a "Delete account?" dialog window), as it would
        // have had walked from its window: the gate reads it.
        stack += transient.reversed().map { ($0.node, "", ElementContext.inheritedDialogText($0.node), $0.layer, true) }
        var seen = 0
        while let (n, ancestor, dialog, inherited, isRoot) = stack.popLast(), seen < maxNodes, out.count < limit {
            seen += 1
            // An open container is walked once, from its own entry: not again
            // from its window, nor from a dialog window it sits in (a popover
            // or sheet inside a dialog).
            if !isRoot, transient.contains(where: { CFEqual($0.node.element, n.element) }) { continue }
            let role = n.role, subrole = n.subrole
            if isSecure(role: role, subrole: subrole) {
                // Listed by role and frame only (never a name or value), so
                // the brain's gate can tell a click or typing lands in a
                // password field; nothing under it is walked.
                if let f = n.frame, f.width > 1, f.height > 1, let r = shotRect(f, m) {
                    out.append((n, AXElementInfo(role: "AXSecureTextField", x: r.x, y: r.y, w: r.w, h: r.h)))
                }
                continue
            }
            let layer = ElementContext.layer(role: role, subrole: subrole) ?? inherited
            let title = n.title, label = n.label
            if roles.contains(role), let f = n.frame, f.width > 1, f.height > 1, let r = shotRect(f, m) {
                let id = n.identifier
                let placeholder = n.string("AXPlaceholderValue") ?? ""
                let help = String((n.string(kAXHelpAttribute) ?? "").prefix(ElementContext.nameLimit))
                let value = String((n.value ?? "").prefix(120))
                let named = !(title.isEmpty && label.isEmpty && id.isEmpty && placeholder.isEmpty && value.isEmpty)
                if named || ElementContext.listsUnnamed(pressable: AXNode.pressRoles.contains(role), help: help, ancestor: ancestor) {
                    let unnamed = title.isEmpty && label.isEmpty && placeholder.isEmpty && help.isEmpty && id.isEmpty
                    out.append((n, AXElementInfo(role: reportedRole(role: role, subrole: subrole), title: title.nilIfEmpty, label: label.nilIfEmpty, placeholder: placeholder.nilIfEmpty,
                                                 id: id.nilIfEmpty, value: value.nilIfEmpty,
                                                 x: r.x, y: r.y, w: r.w, h: r.h,
                                                 help: help.nilIfEmpty, ancestor: unnamed ? ancestor.nilIfEmpty : nil,
                                                 dialog: dialog.nilIfEmpty, layer: layer)))
                }
            }
            // Text fields and buttons rarely hold more actionable children.
            if !AXNode.textRoles.contains(role) {
                let own = title.isEmpty ? label : title
                let childAncestor = ElementContext.ancestor(role: role, ownName: own, inherited: ancestor)
                let childDialog = ElementContext.isDialog(role: role, subrole: subrole, title: own) ? dialogText(n, title: own) : dialog
                stack.append(contentsOf: n.children.reversed().map { ($0, childAncestor, childDialog, layer, false) })
            }
        }
        return (a.localizedName, out)
    }

    /// An AX frame (global points) in screenshot pixels, clipped to the
    /// display; nil when its top-left is off the frame.
    static func shotRect(_ f: CGRect, _ m: Mapping) -> (x: Int, y: Int, w: Int, h: Int)? {
        guard let p0 = m.toShot(f.minX, f.minY),
              let p1 = m.toShot(min(f.maxX, m.display.x + m.display.widthPt - 0.5), min(f.maxY, m.display.y + m.display.heightPt - 0.5))
        else { return nil }
        return (p0.x, p0.y, max(1, p1.x - p0.x), max(1, p1.y - p0.y))
    }

    /// The app's open menus, popovers, sheets and dialogs, found cheaply
    /// (a few attribute reads, no tree walk): dialog windows, sheets and
    /// popovers directly in a window, menus and popovers hanging off the
    /// app (context and pop-up menus), the open menu of the menu bar, and
    /// the container the focused element sits in. Closed menus have no
    /// frame and are left out. Never another app: everything comes from `root`.
    static func transientRoots(_ root: AXNode, windows: [AXNode]) -> [(node: AXNode, layer: String)] {
        var out: [(node: AXNode, layer: String)] = []
        func add(_ n: AXNode) {
            guard let layer = ElementContext.layer(role: n.role, subrole: n.subrole) else { return }
            guard let f = n.frame, f.width > 1, f.height > 1 else { return }
            if out.contains(where: { CFEqual($0.node.element, n.element) }) { return }
            out.append((n, layer))
        }
        root.children.forEach(add)  // context and pop-up menus
        for w in windows {
            add(w)  // a dialog or alert window
            w.children.forEach(add)  // its sheet or popover
        }
        // An open menu bar menu hangs off its selected item.
        if let bar = root.node(kAXMenuBarAttribute) {
            for item in bar.children where (item.attr(kAXSelectedAttribute) as? Bool) == true { item.children.forEach(add) }
        }
        // Focus sits in what just opened (a menu item, a popover's field).
        var p = root.focused
        for _ in 0..<16 {
            guard let n = p else { break }
            let role = n.role
            if ElementContext.layer(role: role, subrole: n.subrole) != nil {
                add(n)
                break
            }
            if role == "AXApplication" || role == "AXWindow" { break }
            p = n.parent
        }
        return out
    }

    /// A dialog's title and the text in it (static texts, a bounded walk,
    /// never under a password field), for the gate: "Delete “Report 12”?
    /// This cannot be undone."
    static func dialogText(_ d: AXNode, title: String, maxNodes: Int = 80) -> String {
        ElementContext.dialogText(of: d, title: title, maxNodes: maxNodes)
    }

    /// The focused element of the app AX may read (`app(target:bound:)`):
    /// its role, name (title, description, placeholder, help, else its
    /// nearest named ancestor) and the dialog around it. Never a value.
    /// Call it off the main thread: an app that hangs answers late.
    public static func focus(of a: NSRunningApplication?) -> (role: String, title: String, context: String)? {
        guard let a else { return nil }
        let root = AXNode.application(pid: a.processIdentifier)
        AXUIElementSetMessagingTimeout(root.element, 0.1)
        guard let f = root.focused else { return nil }
        let role = isSecure(role: f.role, subrole: f.subrole) ? "AXSecureTextField" : reportedRole(role: f.role, subrole: f.subrole)
        var title = ElementContext.name(title: f.title, label: f.label, placeholder: f.string("AXPlaceholderValue") ?? "",
                                        help: f.string(kAXHelpAttribute) ?? "")
        var context = ""
        var p = f.parent
        var depth = 0
        while let n = p, depth < 12, n.role != "AXApplication" {
            depth += 1
            let own = n.title.isEmpty ? n.label : n.title
            if title.isEmpty, n.role != "AXWindow", !own.isEmpty { title = String(own.prefix(ElementContext.nameLimit)) }
            if context.isEmpty, ElementContext.isDialog(role: n.role, subrole: n.subrole, title: own) {
                context = dialogText(n, title: own)
            }
            if !title.isEmpty && !context.isEmpty { break }
            p = n.parent
        }
        return (role, title, context)
    }

    /// The app's on-screen window rectangles in frame pixels (the same
    /// rectangles the capture mask keeps), so the brain can check that a
    /// frame shows nothing outside them.
    public static func windowRects(of a: NSRunningApplication?, mapping: Mapping?) -> [[Int]] {
        guard let a, let m = mapping else { return [] }
        return CaptureSource.maskRects(windows: ScreenCapturer.windowBounds(pid: a.processIdentifier), mapping: m)
    }
}

extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}

protocol VoiceAudioDriver: AnyObject {
    var engineRunning: Bool { get }
    var nodePlaying: Bool { get }
    var onConfigChange: (() -> Void)? { get set }
    func ensureStarted(format: AVAudioFormat, reconnect: Bool) throws -> Bool
    func schedule(_ buffer: AVAudioPCMBuffer, onPlayed: @escaping @Sendable () -> Void)
    func stopNode()
    func stopEngine()
}

final class AVAudioEngineVoiceDriver: VoiceAudioDriver {
    private let engine: AVAudioEngine
    private let node: AVAudioPlayerNode
    private let ownsEngine: Bool
    private var attached = false
    private var connected = false
    private var everStarted = false
    private var observer: NSObjectProtocol?
    var onConfigChange: (() -> Void)?

    init(shared: (engine: AVAudioEngine, node: AVAudioPlayerNode)? = nil) {
        if let shared {
            engine = shared.engine
            node = shared.node
            ownsEngine = false
            attached = true
            connected = true
            everStarted = shared.engine.isRunning
        } else {
            engine = AVAudioEngine()
            node = AVAudioPlayerNode()
            ownsEngine = true
        }
        observer = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: engine,
            queue: nil
        ) { [weak self] _ in
            self?.onConfigChange?()
        }
    }

    deinit {
        if let observer { NotificationCenter.default.removeObserver(observer) }
    }

    var engineRunning: Bool { engine.isRunning }
    var nodePlaying: Bool { node.engine != nil && node.isPlaying }

    func ensureStarted(format: AVAudioFormat, reconnect: Bool) throws -> Bool {
        let wasEverStarted = everStarted
        var restarted = false
        if !attached {
            engine.attach(node)
            attached = true
        }
        if reconnect && connected {
            node.stop()
            engine.disconnectNodeOutput(node)
            connected = false
        }
        if !connected {
            engine.connect(node, to: engine.mainMixerNode, format: format)
            connected = true
        }
        if !engine.isRunning {
            engine.prepare()
            try engine.start()
            if wasEverStarted { restarted = true }
        }
        if !node.isPlaying {
            node.play()
            if wasEverStarted { restarted = true }
        }
        everStarted = true
        return restarted
    }

    func schedule(_ buffer: AVAudioPCMBuffer, onPlayed: @escaping @Sendable () -> Void) {
        node.scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack) { _ in onPlayed() }
    }

    func stopNode() {
        if attached { node.stop() }
    }

    func stopEngine() {
        if attached { node.stop() }
        if ownsEngine && engine.isRunning { engine.stop() }
    }
}

/// Plays the live agent's voice (PCM16 24 kHz mono chunks) as it streams in.
public final class VoicePlayer {
    public struct Stats: Equatable, Sendable {
        public var chunksIn: Int
        public var bytesIn: Int
        public var scheduled: Int
        public var played: Int
        public var active: Int
        public var flushes: Int
        public var restarts: Int
        public var configChanges: Int
        public var engineRunning: Bool
        public var nodePlaying: Bool
        public var lastError: String?
    }

    public static let playbackFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 24_000, channels: 1, interleaved: false)!
    public static let prebufferBytes = 4_800  // 100 ms at 24 kHz mono PCM16
    public static let prebufferTimeout: TimeInterval = 0.12

    let driver: VoiceAudioDriver
    let prebufferBytes: Int
    let prebufferTimeout: TimeInterval
    let format = VoicePlayer.playbackFormat

    private let lock = NSLock()
    private let driverLock = NSLock()
    private let timerQueue = DispatchQueue(label: "freefall.voice.timer")

    private var pendingPCM = Data()
    private var pendingDiagnostics: LivePlaybackDiagnostics?
    private var oddByte: UInt8?
    private var prebuffering = true
    private var needsReconnect = false
    private var recoveryNeeded = false
    private var generation: UInt64 = 0
    private var activeBuffers = 0
    private var flushWork: DispatchWorkItem?

    private var chunksIn = 0
    private var bytesIn = 0
    private var scheduled = 0
    private var played = 0
    private var flushes = 0
    private var restarts = 0
    private var configChanges = 0
    private var lastError: String?

    public var onLevel: ((Double) -> Void)?
    public var onState: ((String, Stats) -> Void)?

    public convenience init() {
        self.init(driver: AVAudioEngineVoiceDriver())
    }

    /// Play through an existing `AVAudioEngine` (e.g. `MicStreamer`'s
    /// VoiceProcessingIO engine) so speaker playback feeds hardware AEC.
    public convenience init(sharedEngine: AVAudioEngine, sharedNode: AVAudioPlayerNode) {
        self.init(driver: AVAudioEngineVoiceDriver(shared: (sharedEngine, sharedNode)))
    }

    init(
        driver: VoiceAudioDriver,
        prebufferBytes: Int = VoicePlayer.prebufferBytes,
        prebufferTimeout: TimeInterval = VoicePlayer.prebufferTimeout
    ) {
        self.driver = driver
        self.prebufferBytes = max(2, prebufferBytes - (prebufferBytes % 2))
        self.prebufferTimeout = prebufferTimeout
        driver.onConfigChange = { [weak self] in
            self?.handleConfigChange()
        }
    }

    public var stats: Stats {
        let engineRunning = driver.engineRunning
        let nodePlaying = driver.nodePlaying
        lock.lock()
        defer { lock.unlock() }
        return snapshotLocked(engineRunning: engineRunning, nodePlaying: nodePlaying)
    }

    private func snapshotLocked(engineRunning: Bool, nodePlaying: Bool) -> Stats {
        Stats(
            chunksIn: chunksIn,
            bytesIn: bytesIn,
            scheduled: scheduled,
            played: played,
            active: activeBuffers,
            flushes: flushes,
            restarts: restarts,
            configChanges: configChanges,
            engineRunning: engineRunning,
            nodePlaying: nodePlaying,
            lastError: lastError
        )
    }

    public func play(_ pcm: Data) {
        play(pcm, diagnostics: nil)
    }

    func play(_ pcm: Data, diagnostics: LivePlaybackDiagnostics?) {
        guard !pcm.isEmpty else {
            diagnostics?.drop()
            return
        }

        var level: Double?
        var levelCb: ((Double) -> Void)?
        var toSchedule: Data?
        var scheduleGen: UInt64 = 0
        var startedEvent: String?

        lock.lock()
        if let diagnostics { pendingDiagnostics = diagnostics }
        var combined = Data()
        if let b = oddByte {
            combined.append(b)
            oddByte = nil
        }
        combined.append(pcm)
        if combined.count % 2 == 1 {
            oddByte = combined.removeLast()
        }
        chunksIn += 1
        bytesIn += pcm.count

        if !combined.isEmpty {
            let n = combined.count / 2
            var samples = [Int16](repeating: 0, count: n)
            _ = samples.withUnsafeMutableBytes { combined.copyBytes(to: $0) }
            for i in 0..<n { samples[i] = Int16(littleEndian: samples[i]) }
            level = AudioLevel.level(samples)
            levelCb = onLevel

            pendingPCM.append(combined)
            if !prebuffering {
                toSchedule = pendingPCM
                pendingPCM.removeAll(keepingCapacity: true)
                scheduleGen = generation
            } else if pendingPCM.count >= prebufferBytes {
                flushWork?.cancel()
                flushWork = nil
                prebuffering = false
                toSchedule = pendingPCM
                pendingPCM.removeAll(keepingCapacity: true)
                scheduleGen = generation
                startedEvent = "start"
            } else if flushWork == nil {
                let gen = generation
                let work = DispatchWorkItem { [weak self] in
                    self?.flushPrebuffer(gen: gen)
                }
                flushWork = work
                timerQueue.asyncAfter(deadline: .now() + prebufferTimeout, execute: work)
            }
        }
        let diag = diagnostics ?? pendingDiagnostics
        lock.unlock()

        if let level { levelCb?(level) }
        if let toSchedule {
            schedulePCM(toSchedule, gen: scheduleGen, eventIfStarted: startedEvent, diagnostics: diag)
        }
    }

    private func flushPrebuffer(gen: UInt64) {
        lock.lock()
        guard gen == generation, prebuffering, !pendingPCM.isEmpty else {
            flushWork = nil
            lock.unlock()
            return
        }
        flushWork = nil
        prebuffering = false
        let data = pendingPCM
        pendingPCM.removeAll(keepingCapacity: true)
        let diag = pendingDiagnostics
        lock.unlock()

        schedulePCM(data, gen: gen, eventIfStarted: "start", diagnostics: diag)
    }

    private func schedulePCM(_ data: Data, gen: UInt64, eventIfStarted: String?, diagnostics: LivePlaybackDiagnostics?) {
        let n = data.count / 2
        guard n > 0, let buf = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(n)) else {
            diagnostics?.drop()
            return
        }
        buf.frameLength = AVAudioFrameCount(n)
        var samples = [Int16](repeating: 0, count: n)
        _ = samples.withUnsafeMutableBytes { data.copyBytes(to: $0) }
        let dst = buf.floatChannelData![0]
        for i in 0..<n { dst[i] = Float(Int16(littleEndian: samples[i])) / 32768 }

        var emitEvent: String?
        var emitStats: Stats?
        var stateCb: ((String, Stats) -> Void)?

        driverLock.lock()
        lock.lock()
        let stillValid = (gen == generation)
        let reconnect = needsReconnect
        lock.unlock()

        guard stillValid else {
            driverLock.unlock()
            return
        }

        do {
            let restarted = try driver.ensureStarted(format: format, reconnect: reconnect)
            let engineRunning = driver.engineRunning
            let nodePlaying = driver.nodePlaying

            lock.lock()
            guard gen == generation else {
                lock.unlock()
                driverLock.unlock()
                return
            }
            if reconnect {
                needsReconnect = false
                recoveryNeeded = false
            }
            if restarted { restarts += 1 }
            activeBuffers += 1
            scheduled += 1
            lastError = nil
            stateCb = onState
            if restarted {
                emitEvent = "restart"
                emitStats = snapshotLocked(engineRunning: engineRunning, nodePlaying: nodePlaying)
            } else if let eventIfStarted {
                emitEvent = eventIfStarted
                emitStats = snapshotLocked(engineRunning: engineRunning, nodePlaying: nodePlaying)
            }
            lock.unlock()

            let ticket = diagnostics?.scheduled(engineRunning: engineRunning, nodePlaying: nodePlaying)
            driver.schedule(buf) { [weak self, weak diagnostics] in
                if let ticket { diagnostics?.playedBack(ticket) }
                self?.bufferPlayed(gen: gen)
            }
            driverLock.unlock()
        } catch {
            let engineRunning = driver.engineRunning
            let nodePlaying = driver.nodePlaying
            driverLock.unlock()

            diagnostics?.drop(startFailed: true)
            lock.lock()
            if gen == generation {
                lastError = error.localizedDescription
                needsReconnect = true
                prebuffering = true
                stateCb = onState
                emitEvent = "error"
                emitStats = snapshotLocked(engineRunning: engineRunning, nodePlaying: nodePlaying)
            }
            lock.unlock()
        }

        if let emitEvent, let emitStats {
            stateCb?(emitEvent, emitStats)
        }
    }

    private func bufferPlayed(gen: UInt64) {
        var emitDrained: Stats?
        var stateCb: ((String, Stats) -> Void)?

        lock.lock()
        guard gen == generation else {
            lock.unlock()
            return
        }
        played += 1
        activeBuffers = max(0, activeBuffers - 1)
        let drained = (activeBuffers == 0 && pendingPCM.isEmpty)
        if drained {
            prebuffering = true
            stateCb = onState
        }
        lock.unlock()

        if drained {
            emitDrained = stats
            stateCb?("drained", emitDrained!)
        }
    }

    private func handleConfigChange() {
        let engineRunning = driver.engineRunning
        let nodePlaying = driver.nodePlaying
        lock.lock()
        configChanges += 1
        needsReconnect = true
        let shouldRecover = activeBuffers > 0 || !pendingPCM.isEmpty
        if shouldRecover { recoveryNeeded = true }
        generation &+= 1
        activeBuffers = 0
        let gen = generation
        let stateCb = onState
        let snap = snapshotLocked(engineRunning: engineRunning, nodePlaying: nodePlaying)
        lock.unlock()

        stateCb?("config_change", snap)

        if shouldRecover {
            timerQueue.async { [weak self] in
                self?.recoverAfterConfigChange(gen: gen)
            }
        }
    }

    private func recoverAfterConfigChange(gen: UInt64) {
        var emitEvent: String?
        var emitStats: Stats?
        var stateCb: ((String, Stats) -> Void)?

        driverLock.lock()
        lock.lock()
        let shouldRecover = (gen == generation && needsReconnect && recoveryNeeded)
        lock.unlock()

        guard shouldRecover else {
            driverLock.unlock()
            return
        }

        do {
            let restarted = try driver.ensureStarted(format: format, reconnect: true)
            let engineRunning = driver.engineRunning
            let nodePlaying = driver.nodePlaying

            lock.lock()
            if gen == generation {
                needsReconnect = false
                recoveryNeeded = false
                if restarted {
                    restarts += 1
                    stateCb = onState
                    emitEvent = "restart"
                    emitStats = snapshotLocked(engineRunning: engineRunning, nodePlaying: nodePlaying)
                }
            }
            lock.unlock()
        } catch {
            let engineRunning = driver.engineRunning
            let nodePlaying = driver.nodePlaying
            lock.lock()
            if gen == generation {
                lastError = error.localizedDescription
                needsReconnect = true
                recoveryNeeded = false
                stateCb = onState
                emitEvent = "error"
                emitStats = snapshotLocked(engineRunning: engineRunning, nodePlaying: nodePlaying)
            }
            lock.unlock()
        }
        driverLock.unlock()

        if let emitEvent, let emitStats {
            stateCb?(emitEvent, emitStats)
        }
    }

    /// Barge-in: drop whatever is still queued.
    public func flush() {
        lock.lock()
        flushWork?.cancel()
        flushWork = nil
        pendingPCM.removeAll()
        oddByte = nil
        generation &+= 1
        activeBuffers = 0
        recoveryNeeded = false
        prebuffering = true
        flushes += 1
        let stateCb = onState
        lock.unlock()

        driverLock.lock()
        driver.stopNode()
        let engineRunning = driver.engineRunning
        let nodePlaying = driver.nodePlaying
        driverLock.unlock()

        lock.lock()
        let snap = snapshotLocked(engineRunning: engineRunning, nodePlaying: nodePlaying)
        lock.unlock()

        stateCb?("flush", snap)
    }

    public func stop() {
        lock.lock()
        flushWork?.cancel()
        flushWork = nil
        pendingPCM.removeAll()
        oddByte = nil
        generation &+= 1
        activeBuffers = 0
        recoveryNeeded = false
        pendingDiagnostics = nil
        prebuffering = true
        let stateCb = onState
        lock.unlock()

        driverLock.lock()
        driver.stopEngine()
        let engineRunning = driver.engineRunning
        let nodePlaying = driver.nodePlaying
        driverLock.unlock()

        lock.lock()
        let snap = snapshotLocked(engineRunning: engineRunning, nodePlaying: nodePlaying)
        lock.unlock()

        stateCb?("stop", snap)
    }
}
