import AppKit
import Carbon
import Combine
import OSLog
import PuntoCore

enum KeyboardStartBlocker: Equatable {
    case originalPuntoRunning
    case permission(KeyboardPermission)
    case eventTapUnavailable
}

final class KeyboardEngine {
    private final class WeakBox {
        weak var value: KeyboardEngine?
        init(_ value: KeyboardEngine) { self.value = value }
    }
    private static let tapOwnersLock = NSLock()
    private static var tapOwners: [UnsafeMutableRawPointer: WeakBox] = [:]
    private static let tapEventMask: CGEventMask = [
        CGEventType.keyDown, .keyUp, .flagsChanged, .leftMouseDown, .rightMouseDown, .otherMouseDown,
        .leftMouseUp, .rightMouseUp, .otherMouseUp, .leftMouseDragged, .rightMouseDragged,
        .otherMouseDragged, .scrollWheel, .null
    ].reduce(CGEventMask(0)) { $0 | (1 << $1.rawValue) }
    private static let russianToPC: [Character: Character] = Dictionary(
        uniqueKeysWithValues: zip(Array(LayoutConversion.russian), Array(LayoutConversion.russianPC))
    )

    private let log = Logger(subsystem:"dev.rshagiev.PuntoNative",category:"Keyboard")
    let settings: Settings
    let access: TextAccess
    let feedback = ConversionFeedback()
    let conversionDiagnostics = ConversionDiagnostics()
    var pendingFeedback: (pid:pid_t,source:String)?
    let rules: AutoRules
    let endings: TrailingPunctuation.Endings
    var tap: CFMachPort?
    var tapSource: CFRunLoopSource?
    var buffer = TypingBuffer()
    var chord = ChordTracker()
    var owner: Focus?
    var ownerPID: pid_t = 0
    var ownerSource = ""
    var undo: (before: String, after: String, suffix: String, focus: Focus, source: String, automatic: Bool, learningWord: String?)?
    var justConverted = false
    private var operationCounter: UInt64 = 0
    private var inputOperation: UInt64?
    var busy: Bool { inputOperation != nil }
    private(set) var deferredEvents: [(event: CGEvent, ignoreModifierGesture: Bool)] = []
    private let captureReplayDestination: () -> (() -> Bool)
    private var replayDestinationMatches: (() -> Bool)?
    private(set) var pendingReplay: Int64?
    private var replayCounter: UInt32 = 0
    private var replayTimeout: DispatchWorkItem?
    private let replayWait: DispatchTimeInterval
    private var waitingForModifierRelease = false
    private let currentModifierFlags: () -> CGEventFlags
    var fenceCounter: Int64 = 0
    private enum EditPurpose {
        case automatic, manual(UserRule?), undo(learn: String?)

        var isAutomatic: Bool {
            if case .automatic = self { return true }
            return false
        }

        var diagnosticReason: String {
            switch self {
            case .automatic: return "automaticReplacementScheduled"
            case .manual: return "manualReplacementScheduled"
            case .undo: return "undoScheduled"
            }
        }
    }

    private var pendingEdit: (tag: Int64, operation: UInt64, purpose: EditPurpose, focus: Focus, readback: TextEditReadback?)?
    var pendingFence: Int64? { pendingEdit?.tag }
    private var readbackEpoch: UInt64 = 0
    private var manualRuleRevision: UInt64 = 0
    private(set) var lastManualRule: UserRule?
    var pendingLearningPrompt: String?
    var generation: UInt64 = 0
    var shortcutRecorder = ShortcutRecorder()
    var appLayouts: [String: String] = [:]
    var lastApp = ""
    private var workspaceObservers: [NSObjectProtocol] = []
    private var distributedObservers: [NSObjectProtocol] = []
    var lastInputSource = ""
    var silentSourceChange: String?
    var capsState = CapsLockStateMachine()
    private let capsRemapper: any CapsLockRemapping
    private let monotonicMs: () -> UInt64
    private let isCapsKeyPhysicallyDown: () -> Bool
    private var capsPreservesBufferUntilMs: UInt64 = 0
    private var lastNativeCapsToggleMs: UInt64 = 0
    private var lastCapsRemapRecoveryMs: UInt64 = 0
    private var inputOperationStartedMs: UInt64 = 0
    private var shouldBeRunning = false
    private var wakeRecoveryWorkItem: DispatchWorkItem?
    private var maintenanceTick = 0
    private var settingsCancellable: AnyCancellable?
    var maintenance: Timer?
    var diagnosticTimer: Timer?
    var lastTag: Int64 = 0
    var lastFence: Int64 = 0
    var maxCallbackSeconds: Double = 0
    var tapDisableCount = 0
    var onProofread: ((Bool) -> Void)?
    var onLayoutConversion: (() -> Void)?
    var onUserInteraction: (() -> Void)?
    var onStatus: (() -> Void)?
    var onLearning: ((String) -> Void)?
    var suppressedKeys: Set<UInt16> = []
    var soundCache: [String: NSSound] = [:]
    init(settings: Settings, resources: URL? = Bundle.main.resourceURL,
         currentModifierFlags: @escaping () -> CGEventFlags = { CGEventSource.flagsState(.combinedSessionState) },
         access: TextAccess = TextAccess(), replayWait: DispatchTimeInterval = .milliseconds(250),
         capsRemapper: any CapsLockRemapping = CapsLockRemapper.shared,
         monotonicMs: @escaping () -> UInt64 = { DispatchTime.now().uptimeNanoseconds / 1_000_000 },
         isCapsKeyPhysicallyDown: @escaping () -> Bool = {
             CGEventSource.keyState(.hidSystemState, key: CGKeyCode(kVK_F18))
                 || CGEventSource.keyState(.combinedSessionState, key: CGKeyCode(kVK_F18))
         },
         captureReplayDestination: @escaping () -> (() -> Bool) = {
             let focus = Focus.current()
             return { focus?.stillFocused() == true }
         }) {
        self.settings = settings
        self.currentModifierFlags = currentModifierFlags
        self.access = access
        self.replayWait = replayWait
        self.capsRemapper = capsRemapper
        self.monotonicMs = monotonicMs
        self.isCapsKeyPhysicallyDown = isCapsKeyPhysicallyDown
        self.captureReplayDestination = captureReplayDestination
        let root = resources ?? URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent("Resources")
        endings = .init(resources: root)
        rules = AutoRules(dictionary: (try? String(contentsOf: root.appendingPathComponent("ps.dat.txt"), encoding: .utf8)) ?? "", triggers: (try? String(contentsOf: root.appendingPathComponent("triggers.dat.txt"), encoding: .utf8)) ?? "")
        lastApp = NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? ""
        lastInputSource = Layouts.currentID
        let distCenter = DistributedNotificationCenter.default()
        distributedObservers.append(distCenter.addObserver(forName: Notification.Name(kTISNotifySelectedKeyboardInputSourceChanged as String), object: nil, queue: .main) { [weak self] _ in self?.inputSourceChanged() })
        distributedObservers.append(distCenter.addObserver(forName: Notification.Name(kTISNotifyEnabledKeyboardInputSourcesChanged as String), object: nil, queue: .main) { [weak self] _ in
            Layouts.invalidateCache()
            self?.syncConfiguredLayoutsIfMissing()
        })
        distributedObservers.append(distCenter.addObserver(forName: Notification.Name("com.apple.screenIsUnlocked"), object: nil, queue: .main) { [weak self] _ in
            self?.systemDidWakeOrUnlock()
        })
        let wsCenter = NSWorkspace.shared.notificationCenter
        workspaceObservers.append(wsCenter.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { [weak self] _ in self?.appChanged() })
        workspaceObservers.append(wsCenter.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in self?.systemWillSleepOrLock() })
        workspaceObservers.append(wsCenter.addObserver(forName: NSWorkspace.sessionDidResignActiveNotification, object: nil, queue: .main) { [weak self] _ in self?.systemWillSleepOrLock() })
        workspaceObservers.append(wsCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in self?.systemDidWakeOrUnlock() })
        workspaceObservers.append(wsCenter.addObserver(forName: NSWorkspace.screensDidWakeNotification, object: nil, queue: .main) { [weak self] _ in self?.systemDidWakeOrUnlock() })
        workspaceObservers.append(wsCenter.addObserver(forName: NSWorkspace.sessionDidBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in self?.systemDidWakeOrUnlock() })
        settingsCancellable = settings.$value.map(\.capsLockConfig).removeDuplicates().sink { [weak self] config in
            self?.syncCapsRemap(config: config)
        }
    }
    deinit {
        maintenance?.invalidate()
        diagnosticTimer?.invalidate()
        replayTimeout?.cancel()
        wakeRecoveryWorkItem?.cancel()
        let wsCenter = NSWorkspace.shared.notificationCenter
        for observer in workspaceObservers { wsCenter.removeObserver(observer) }
        let distCenter = DistributedNotificationCenter.default()
        for observer in distributedObservers { distCenter.removeObserver(observer) }
        teardownTap()
    }
    private func installTap() -> Bool {
        guard let tap = createTap(mask: Self.tapEventMask) else { return false }
        guard let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0) else {
            CFMachPortInvalidate(tap)
            return false
        }
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        guard CFMachPortIsValid(tap), CGEvent.tapIsEnabled(tap: tap) else {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
            CFMachPortInvalidate(tap)
            return false
        }
        let key = Unmanaged.passUnretained(tap).toOpaque()
        Self.tapOwnersLock.lock()
        Self.tapOwners[key] = WeakBox(self)
        Self.tapOwnersLock.unlock()
        CFMachPortSetInvalidationCallBack(tap) { port, _ in
            guard let port else { return }
            let key = Unmanaged.passUnretained(port).toOpaque()
            KeyboardEngine.tapOwnersLock.lock()
            let box = KeyboardEngine.tapOwners.removeValue(forKey: key)
            KeyboardEngine.tapOwnersLock.unlock()
            guard let engine = box?.value else { return }
            DispatchQueue.main.async { [weak engine] in
                engine?.handleTapInvalidated(port)
            }
        }
        self.tap = tap
        tapSource = source
        return true
    }
    private func teardownTap() {
        let oldTap = tap
        let oldSource = tapSource
        tap = nil
        tapSource = nil
        if let oldTap {
            let key = Unmanaged.passUnretained(oldTap).toOpaque()
            Self.tapOwnersLock.lock()
            Self.tapOwners.removeValue(forKey: key)
            Self.tapOwnersLock.unlock()
        }
        if let oldSource { CFRunLoopRemoveSource(CFRunLoopGetMain(), oldSource, .commonModes) }
        if let oldTap { CFMachPortInvalidate(oldTap) }
    }
    private func handleTapInvalidated(_ port: CFMachPort) {
        guard tap === port, shouldBeRunning else { return }
        tapDisableCount += 1
        conversionDiagnostics.record(.keyboard, "tapInvalidated")
        log.error("Event tap Mach port was invalidated by the system; recreating")
        _ = recreateTap()
    }
    @discardableResult
    func recreateTap() -> Bool {
        guard shouldBeRunning else { return false }
        if let revert = capsState.reset() {
            switchToLayout(revert, silent: true, fromCaps: false)
        }
        capsPreservesBufferUntilMs = 0
        resetAfterTapGap()
        teardownTap()
        if installTap() {
            waitingForModifierRelease = currentModifierFlags().rawValue & Shortcut.mask != 0
            settings.keyboardBlocker = nil
            if !settings.running {
                settings.running = true
                settings.message = "Готов к работе"
                onStatus?()
            }
            syncCapsRemap()
            if settings.value.capsLockConfig.anyEnabled {
                capsRemapper.reapplyIfEnabled(clearHardwareCapsLock: false)
            }
            DispatchQueue.main.async { [weak self] in self?.drainInput() }
            return true
        }
        log.error("Failed to recreate event tap; will retry during maintenance")
        if settings.running {
            settings.running = false
            onStatus?()
        }
        return false
    }
    func start() {
        syncConfiguredLayoutsIfMissing()
        guard tap == nil else { return }
        guard NSRunningApplication.runningApplications(withBundleIdentifier: "ru.yandex.desktop.PuntoSwitcher").isEmpty else {
            settings.keyboardBlocker = .originalPuntoRunning
            return
        }
        if let permission = KeyboardPermission.firstMissing(canTapKeys: canTapKeys) {
            settings.keyboardBlocker = .permission(permission)
            return
        }

        shouldBeRunning = true
        guard installTap() else {
            shouldBeRunning = false
            settings.keyboardBlocker = .eventTapUnavailable
            return
        }

        waitingForModifierRelease = currentModifierFlags().rawValue & Shortcut.mask != 0
        settings.keyboardBlocker = nil
        settings.running = true; settings.message = "Готов к работе"; onStatus?()
        syncCapsRemap()
        if CommandLine.arguments.contains("--diagnostics") {
            diagnosticTimer = Timer.scheduledTimer(withTimeInterval:0.1,repeats:true) { [weak self] _ in
                guard let self else { return }
                let state: [String:Any] = ["feedback":self.feedback.diagnostics,"maxCallbackMilliseconds":self.maxCallbackSeconds * 1000,"tapDisableCount":self.tapDisableCount,"pid":ProcessInfo.processInfo.processIdentifier,"busy":self.busy,"queued":self.deferredEvents.count,"inFlight":self.pendingReplay != nil,"pendingFence":String(self.pendingFence ?? 0,radix:16),"lastTag":String(self.lastTag,radix:16),"lastFence":String(self.lastFence,radix:16)]
                if let data = try? JSONSerialization.data(withJSONObject:state) { try? data.write(to:self.settings.folder.appendingPathComponent("diagnostics.json"),options:.atomic) }
            }
        }
        maintenanceTick = 0
        maintenance?.invalidate()
        maintenance = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
            guard let self else { return }
            self.maintenanceTick &+= 1
            self.verifyHealth()
            if self.maintenanceTick % 3 == 0 {
                self.settings.flush()
            }
            if self.maintenanceTick % 6 == 0, self.tap != nil, self.settings.value.capsLockConfig.anyEnabled {
                self.capsRemapper.verifyAndReapplyIfMissing()
            }
        }
    }
    private func canTapKeys() -> Bool {
        // Quartz can return a mixed tap with its keyboard bits removed. Probe a single key event
        // before adding the live tap, and only when the listening permission reports false.
        guard let probe = createTap(mask: 1 << CGEventType.keyDown.rawValue) else { return false }
        CFMachPortInvalidate(probe)
        return true
    }

    private func createTap(mask: CGEventMask) -> CFMachPort? {
        CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap,
                          eventsOfInterest: mask, callback: { _, type, event, context in
            guard let context else { return Unmanaged.passUnretained(event) }
            let engine = Unmanaged<KeyboardEngine>.fromOpaque(context).takeUnretainedValue()
            guard let result = engine.handle(type, event) else { return nil }
            return result === event ? Unmanaged.passUnretained(result) : Unmanaged.passRetained(result)
        }, userInfo: Unmanaged.passUnretained(self).toOpaque())
    }

    func stop() {
        shouldBeRunning = false
        wakeRecoveryWorkItem?.cancel(); wakeRecoveryWorkItem = nil
        feedback.hide(); pendingFeedback = nil
        lastManualRule = nil
        diagnosticTimer?.invalidate(); diagnosticTimer = nil
        maintenance?.invalidate(); maintenance = nil
        if let revert = capsState.reset() {
            switchToLayout(revert, silent: true, fromCaps: false)
        }
        capsPreservesBufferUntilMs = 0
        capsRemapper.disableRemapSynchronously()
        teardownTap()
        resetAfterTapGap(); settings.running = false; onStatus?()
        releaseDeferredInput()
    }
    func verifyHealth() {
        if busy {
            let now = monotonicMs()
            if now >= inputOperationStartedMs && now - inputOperationStartedMs >= 5_000 {
                log.error("Input operation stayed busy for over 5s; resetting engine state")
                conversionDiagnostics.record(.keyboard, "operationTimeout")
                resetAfterTapGap()
                drainInput()
            }
        } else if pendingReplay == nil && !deferredEvents.isEmpty {
            drainInput()
        }
        guard shouldBeRunning else { return }
        if let tap = self.tap {
            if !CFMachPortIsValid(tap) || !CGEvent.tapIsEnabled(tap: tap) {
                recoverTap()
            }
        } else {
            _ = recreateTap()
        }
    }
    private func systemWillSleepOrLock() {
        if let revert = capsState.reset() {
            switchToLayout(revert, silent: true, fromCaps: false)
        }
        capsPreservesBufferUntilMs = 0
        resetAfterTapGap()
    }
    private func systemDidWakeOrUnlock() {
        Layouts.invalidateCache()
        lastInputSource = Layouts.currentID
        wakeRecoveryWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.wakeRecoveryWorkItem = nil
            if self.shouldBeRunning {
                _ = self.recreateTap()
            } else if self.tap != nil, self.settings.value.capsLockConfig.anyEnabled {
                self.capsRemapper.reapplyIfEnabled(clearHardwareCapsLock: false)
            }
        }
        wakeRecoveryWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25, execute: item)
    }
    private func syncConfiguredLayoutsIfMissing() {
        if let fallback = Layouts.fallbackID(for: settings.value.english, isRussian: false) {
            settings.value.english = fallback
        }
        if let fallback = Layouts.fallbackID(for: settings.value.russian, isRussian: true) {
            settings.value.russian = fallback
        }
    }
    func syncCapsRemap(config: CapsLockConfig? = nil) {
        let activeConfig = config ?? settings.value.capsLockConfig
        let shouldEnable = (tap != nil) && activeConfig.anyEnabled
        capsRemapper.setRemapEnabled(shouldEnable)
        if !shouldEnable, let revert = capsState.reset() {
            switchToLayout(revert, silent: true, fromCaps: false)
        }
    }
    private func reconcileStuckCapsLockIfNeeded() {
        guard capsState.isPressed, !isCapsKeyPhysicallyDown() else { return }
        let act = capsState.onCapsUp(nowMs: monotonicMs(), config: settings.value.capsLockConfig)
        if !busy, act.resetBuffer { reset() }
        if let target = act.switchToLayout {
            switchToLayout(target, silent: act.silentSwitch, fromCaps: false)
        }
    }
    func reset() {
        generation &+= 1
        justConverted = false
        capsPreservesBufferUntilMs = 0
        buffer.reset()
        undo = nil
        owner = nil
        ownerPID = 0
        ownerSource = ""
    }
    private func resetKeyboardState() {
        reset()
        chord.reset()
        shortcutRecorder.reset()
    }
    private func resyncModifiers() {
        resetKeyboardState()
        waitingForModifierRelease = currentModifierFlags().rawValue & Shortcut.mask != 0
        for index in deferredEvents.indices where deferredEvents[index].event.type == .flagsChanged {
            deferredEvents[index].ignoreModifierGesture = true
        }
    }
    private func resetAfterTapGap() {
        resyncModifiers()
        readbackEpoch &+= 1
        pendingEdit = nil; pendingFeedback = nil
        inputOperation = nil
        clearPendingReplay()
        access.finish()
    }
    private func recoverTap() {
        if let revert = capsState.reset() {
            switchToLayout(revert, silent: true, fromCaps: false)
        }
        capsPreservesBufferUntilMs = 0
        resetAfterTapGap()
        if let tap, CFMachPortIsValid(tap) {
            CGEvent.tapEnable(tap: tap, enable: true)
            if CGEvent.tapIsEnabled(tap: tap) {
                syncCapsRemap()
                if settings.value.capsLockConfig.anyEnabled {
                    capsRemapper.reapplyIfEnabled(clearHardwareCapsLock: false)
                }
                DispatchQueue.main.async { [weak self] in self?.drainInput() }
                return
            }
        }
        if shouldBeRunning {
            _ = recreateTap()
            return
        }
        syncCapsRemap()
        if settings.value.capsLockConfig.anyEnabled {
            capsRemapper.reapplyIfEnabled(clearHardwareCapsLock: false)
        }
        DispatchQueue.main.async { [weak self] in self?.drainInput() }
    }
    func appChanged() {
        feedback.hide(); pendingFeedback = nil
        capsPreservesBufferUntilMs = 0
        capsState.cancelPendingDoubleTap()
        reconcileStuckCapsLockIfNeeded()
        if !deferredEvents.isEmpty, replayDestinationMatches?() == false {
            clearPendingReplay()
            discardDeferredInput()
        }
        if NSWorkspace.shared.frontmostApplication?.bundleIdentifier != Bundle.main.bundleIdentifier { settings.recording = nil; shortcutRecorder.reset() }
        if settings.value.rememberLayout, !excluded(manual:true) {
            if let app = NSWorkspace.shared.frontmostApplication?.bundleIdentifier {
                lastApp = app
                if let id = appLayouts[app], id != Layouts.currentID { silentSourceChange = id; _ = Layouts.select(id) }
                else { appLayouts[app] = Layouts.currentID }
            }
        }
        resyncModifiers()
    }
    func inputSourceChanged() {
        let id = Layouts.currentID
        guard id != lastInputSource else { return }
        lastInputSource = id
        let fromCaps = monotonicMs() <= capsPreservesBufferUntilMs
        guard !excluded(manual:true) else { silentSourceChange = nil; return }
        if settings.value.rememberLayout, capsState.activeHoldTargetLayout == nil, let app = NSWorkspace.shared.frontmostApplication?.bundleIdentifier {
            appLayouts[app] = id
        }
        let silent = silentSourceChange == id
        silentSourceChange = nil
        if !silent {
            if id == settings.value.russian { sound("ru") }
            else if id == settings.value.english { sound("en") }
        }
        if !busy && !fromCaps && !ownerSource.isEmpty && ownerSource != id { reset() }
    }
    func sound(_ event: String) {
        guard settings.value.sound, settings.value.sounds.contains(event) else { return }
        let names = ["ru":"ru", "en":"en", "selection":"replace", "auto":"switch", "undo":"reverse", "keystroke": Layouts.currentID == settings.value.russian ? "typerus" : "typeeng", "misprint":"misprint"]
        let name = names[event] ?? event
        if soundCache[name] == nil, let url = Bundle.main.url(forResource:name,withExtension:"wav") { soundCache[name] = NSSound(contentsOf:url,byReference:true) }
        if let s = soundCache[name] {
            s.stop()
            s.currentTime = 0
            s.play()
        }
    }
    func switchLayout(silent: Bool = false) {
        let target = Layouts.currentID == settings.value.english ? settings.value.russian : settings.value.english
        switchToLayout(target, silent: silent, fromCaps: false)
    }
    private func switchToLayout(_ target: String, silent: Bool, fromCaps: Bool) {
        if silent { silentSourceChange = target }
        if fromCaps {
            capsPreservesBufferUntilMs = monotonicMs() + CapsLockStateMachine.doubleTapMaxMs + 200
        }
        if !Layouts.select(target) {
            silentSourceChange = nil
            capsPreservesBufferUntilMs = 0
            settings.message = "Выбранная раскладка недоступна"
        }
    }
    private func layoutMatching(_ text: String) -> String {
        let hasRussian = text.unicodeScalars.contains { (0x0400...0x04FF).contains($0.value) }
        let hasLatin = text.unicodeScalars.contains { ("A"..."Z").contains($0) || ("a"..."z").contains($0) }
        if hasRussian && !hasLatin { return settings.value.russian }
        if hasLatin && !hasRussian { return settings.value.english }
        return Layouts.currentID == settings.value.english ? settings.value.russian : settings.value.english
    }
    func beginInputOperation() -> UInt64? {
        guard !busy else { return nil }
        operationCounter &+= 1
        inputOperation = operationCounter
        inputOperationStartedMs = monotonicMs()
        return operationCounter
    }
    @discardableResult
    func endInputOperation(_ operation: UInt64) -> Bool {
        guard inputOperation == operation else { return false }
        inputOperation = nil
        return true
    }
    func drainInput() {
        guard !busy, pendingReplay == nil else { return }
        // A protected destination must not receive synthetic input from the old queue.
        if IsSecureEventInputEnabled() {
            if !deferredEvents.isEmpty { discardDeferredInput() }
            return
        }
        if let tag = prepareReplay() {
            let timeout = DispatchWorkItem { [weak self] in self?.expireReplay(tag) }
            replayTimeout = timeout
            DispatchQueue.main.asyncAfter(deadline: .now() + replayWait, execute: timeout)
            if !access.postControl(tag) { expireReplay(tag) }
        } else if let word = pendingLearningPrompt {
            pendingLearningPrompt = nil
            DispatchQueue.main.async { [weak self] in self?.onLearning?(word) }
        }
    }
    func prepareReplay() -> Int64? {
        guard !busy, pendingReplay == nil, !deferredEvents.isEmpty else { return nil }
        replayCounter &+= 1
        let tag = TextAccess.replayBase + Int64(replayCounter)
        pendingReplay = tag
        return tag
    }
    private func clearPendingReplay() {
        pendingReplay = nil
        replayTimeout?.cancel()
        replayTimeout = nil
    }
    private func discardDeferredInput() {
        for entry in deferredEvents where entry.event.type == .keyUp {
            _ = handleKeyUp(entry.event)
        }
        deferredEvents.removeAll(keepingCapacity: true)
        replayDestinationMatches = nil
        resyncModifiers()
    }

    private func releaseDeferredInput() {
        guard !deferredEvents.isEmpty else { return }
        guard !IsSecureEventInputEnabled(), replayDestinationMatches?() == true else {
            discardDeferredInput()
            return
        }
        let pending = deferredEvents
        deferredEvents.removeAll()
        replayDestinationMatches = nil
        resyncModifiers()
        for entry in pending {
            switch entry.event.type {
            case .keyUp:
                if UInt16(entry.event.getIntegerValueField(.keyboardEventKeycode)) == UInt16(kVK_F18),
                   settings.value.capsLockConfig.anyEnabled {
                    continue
                }
                guard handleKeyUp(entry.event) != nil else { continue }
            case .keyDown:
                if UInt16(entry.event.getIntegerValueField(.keyboardEventKeycode)) == UInt16(kVK_F18),
                   settings.value.capsLockConfig.anyEnabled {
                    continue
                }
                if entry.event.getIntegerValueField(.keyboardEventAutorepeat) == 0 {
                    suppressedKeys.remove(UInt16(entry.event.getIntegerValueField(.keyboardEventKeycode)))
                }
            default: break
            }
            access.forward(entry.event)
        }
    }

    private func expireReplay(_ tag: Int64) {
        guard pendingReplay == tag else { return }
        log.error("Replay wake-up timed out; releasing input without conversion where the destination still matches")
        conversionDiagnostics.record(.keyboard, "replayTimeout")
        clearPendingReplay()
        // A late wake-up contains no user input. The original head is still in the queue.
        releaseDeferredInput()
        drainInput()
    }
    func finishEdit(_ tag: Int64, completed: Bool) {
        guard let edit = pendingEdit, edit.tag == tag, endInputOperation(edit.operation) else { return }
        pendingEdit = nil
        if completed, let pendingFeedback, NSWorkspace.shared.frontmostApplication?.processIdentifier == pendingFeedback.pid {
            switch edit.purpose {
            case .automatic: recordConversion(automatic: true)
            case .manual(let rule):
                completeManualConversion(rule, after: edit.readback, in: edit.focus)
            case .undo(let word):
                if let word {
                    verifyEdit(edit.readback, in: edit.focus) { [weak self] in
                        guard let self else { return }
                        self.registerCancellation(word)
                        self.drainInput()
                    }
                } else {
                    clearManualRule()
                }
            }
        }
        conversionDiagnostics.record(.replacement, completed ? "fenceReceived" : "fenceTimeout")
        if let request = pendingFeedback { pendingFeedback = nil; showFeedback(pid:request.pid,source:request.source) }
        drainInput()
    }

    private func verifyEdit(_ readback: TextEditReadback?, in focus: Focus, confirmed: @escaping () -> Void) {
        guard let readback else {
            conversionDiagnostics.record(.replacement, "editorUnverifiable")
            return
        }
        let epoch = readbackEpoch
        // The fence runs in the tap. The application handles the posted keys on its own queue.
        let started = DispatchTime.now()
        let delays: [TimeInterval] = [0, 0.025, 0.075, 0.18]
        func check(attempt: Int) {
            DispatchQueue.main.asyncAfter(deadline: started + delays[attempt]) { [weak self] in
                guard let self, self.readbackEpoch == epoch,
                      !IsSecureEventInputEnabled(), focus.stillFocused() else { return }
                if let value = focus.value, readback.confirms(value) {
                    self.conversionDiagnostics.record(.replacement, "editorConfirmed")
                    confirmed()
                } else if delays.indices.contains(attempt + 1) {
                    check(attempt: attempt + 1)
                } else {
                    self.conversionDiagnostics.record(.replacement, "editorUnconfirmed")
                }
            }
        }
        check(attempt: 0)
    }

    private func clearManualRule() {
        manualRuleRevision &+= 1
        lastManualRule = nil
    }

    private func completeManualConversion(_ rule: UserRule?, after readback: TextEditReadback?, in focus: Focus) {
        guard let readback else {
            // Some editors expose no readable buffer. Keep conversion available there,
            // and require actual text evidence before offering to train a rule.
            recordConversion(automatic: false)
            if rule != nil { conversionDiagnostics.record(.replacement, "editorUnverifiable") }
            return
        }
        let revision = manualRuleRevision
        verifyEdit(readback, in: focus) { [weak self] in
            guard let self else { return }
            self.recordConversion(automatic: false)
            if self.manualRuleRevision == revision { self.lastManualRule = rule }
        }
    }

    private func recordConversion(automatic: Bool) {
        settings.activity.converted(automatic: automatic)
        DispatchQueue.main.async { [weak self] in self?.onLayoutConversion?() }
    }
    func showFeedback(pid:pid_t,source:String) {
        guard settings.value.showConversionFeedback else { return }
        let text = source == settings.value.russian ? "РУ" : "A"
        DispatchQueue.main.asyncAfter(deadline:.now()+0.04) { [weak self] in
            guard let self, self.settings.running, self.settings.value.showConversionFeedback, Layouts.currentID == source, !self.excluded(manual:true) else { return }
            self.feedback.show(text,pid:pid)
        }
    }
    private func handleKeyUp(_ event: CGEvent) -> CGEvent? {
        let key = UInt16(event.getIntegerValueField(.keyboardEventKeycode))
        if suppressedKeys.remove(key) != nil { return nil }
        return event
    }
    func handle(_ type: CGEventType, _ event: CGEvent) -> CGEvent? {
        let started = CFAbsoluteTimeGetCurrent()
        defer {
            let elapsed = CFAbsoluteTimeGetCurrent() - started
            maxCallbackSeconds = max(maxCallbackSeconds,elapsed)
            if elapsed > 0.05 { log.warning("Keyboard callback exceeded 50 ms") }
        }
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            tapDisableCount += 1
            conversionDiagnostics.record(.keyboard, type == .tapDisabledByTimeout ? "tapTimeout" : "tapDisabled")
            log.error("Event tap was disabled by the system")
            recoverTap()
            return event
        }
        let tag = event.getIntegerValueField(.eventSourceUserData)
        lastTag = tag
        if type == .null, tag >= TextAccess.fenceBase && tag < TextAccess.fenceBase + 0x100000000 {
            lastFence = tag
            finishEdit(tag, completed: true)
            return nil
        }
        if type == .null, TextAccess.replayRange.contains(tag) {
            guard tag == pendingReplay else { return nil }
            clearPendingReplay()
            guard !busy else { return nil }
            guard !IsSecureEventInputEnabled() else {
                discardDeferredInput()
                return nil
            }
            guard !deferredEvents.isEmpty else { return nil }
            let next = deferredEvents.removeFirst()
            if deferredEvents.isEmpty { replayDestinationMatches = nil }
            defer { DispatchQueue.main.async { [weak self] in self?.drainInput() } }
            guard let restored = access.forwardedEvent(next.event) else {
                return next.event
            }
            return handleInput(restored.type, restored, replayed: true, ignoreModifierGesture: next.ignoreModifierGesture)
        }
        if tag == TextAccess.marker || type == .null { return event }
        return handleInput(type, event, replayed: false, ignoreModifierGesture: false)
    }

    private func handleInput(_ type: CGEventType, _ event: CGEvent, replayed: Bool, ignoreModifierGesture: Bool) -> CGEvent? {
        if [.keyDown,.leftMouseDown,.rightMouseDown,.otherMouseDown,.scrollWheel].contains(type) { onUserInteraction?() }
        var ignoreModifierGesture = ignoreModifierGesture
        if !replayed, type == .flagsChanged, waitingForModifierRelease || IsSecureEventInputEnabled() {
            ignoreModifierGesture = true
            waitingForModifierRelease = event.flags.rawValue & Shortcut.mask != 0
        } else if !replayed, type != .flagsChanged, waitingForModifierRelease, event.flags.rawValue & Shortcut.mask == 0 {
            waitingForModifierRelease = false
        }
        if (type == .keyDown || type == .keyUp),
           UInt16(event.getIntegerValueField(.keyboardEventKeycode)) == UInt16(kVK_F18),
           settings.value.capsLockConfig.anyEnabled,
           !(busy && !capsState.isPressed) {
            if settings.recording != nil { return nil }
            let cfg = settings.value.capsLockConfig
            if type == .keyDown {
                if busy { return nil }
                let isRepeat = event.getIntegerValueField(.keyboardEventAutorepeat) != 0
                if !isRepeat && capsState.isPressed {
                    _ = capsState.onCapsUp(nowMs: monotonicMs(), config: cfg)
                }
                let isShift = event.flags.contains(.maskShift)
                let isCtrl = event.flags.contains(.maskControl)
                let isOpt = event.flags.contains(.maskAlternate)
                let isCmd = event.flags.contains(.maskCommand)
                let current = Layouts.currentID
                let alternate = (current == settings.value.english) ? settings.value.russian : settings.value.english
                let act = capsState.onCapsDown(
                    nowMs: monotonicMs(),
                    isShift: isShift,
                    isCtrl: isCtrl,
                    isOpt: isOpt,
                    isCmd: isCmd,
                    currentLayout: current,
                    alternateLayout: alternate,
                    config: cfg,
                    isRepeat: isRepeat
                )
                chord.reset()
                if act.resetBuffer { reset() }
                if act.toggleNativeCapsLock {
                    lastNativeCapsToggleMs = monotonicMs()
                    DispatchQueue.global(qos: .userInteractive).async { [capsRemapper] in
                        capsRemapper.toggleHardwareCapsLock()
                    }
                } else if act.triggerDoubleTap {
                    if !excluded(manual: true) && !IsSecureEventInputEnabled() {
                        triggerDoubleCapsConversion(revertLayoutIfUnconverted: act.doubleTapRevertLayout)
                    } else if let revert = act.doubleTapRevertLayout {
                        switchToLayout(revert, silent: true, fromCaps: true)
                    }
                } else if let target = act.switchToLayout {
                    switchToLayout(target, silent: act.silentSwitch, fromCaps: true)
                }
                return act.suppressKey ? nil : event
            } else {
                let act = capsState.onCapsUp(nowMs: monotonicMs(), config: cfg)
                if !busy, act.resetBuffer { reset() }
                if let target = act.switchToLayout {
                    switchToLayout(target, silent: act.silentSwitch, fromCaps: true)
                }
                return act.suppressKey ? nil : event
            }
        }
        if busy && (type == .keyDown || type == .keyUp) && UInt16(event.getIntegerValueField(.keyboardEventKeycode)) == UInt16(kVK_F18) && settings.value.capsLockConfig.anyEnabled && type == .keyDown && event.getIntegerValueField(.keyboardEventAutorepeat) != 0 {
            return nil
        }
        if busy || (!replayed && (pendingReplay != nil || !deferredEvents.isEmpty)) {
            if let copy = event.copy() {
                let entry = (copy, ignoreModifierGesture)
                if deferredEvents.isEmpty { replayDestinationMatches = captureReplayDestination() }
                deferredEvents.append(entry)
                return nil
            }
        }
        if [.leftMouseDown,.rightMouseDown,.otherMouseDown,.scrollWheel].contains(type) {
            capsPreservesBufferUntilMs = 0
            capsState.cancelPendingDoubleTap()
            reconcileStuckCapsLockIfNeeded()
            if !buffer.text.isEmpty { diagnose(.buffer, "pointerReset", word: buffer.text) }
            reset(); chord.reset(); return event
        }
        if type == .keyUp { return handleKeyUp(event) }
        let secure = IsSecureEventInputEnabled()
        if ignoreModifierGesture || secure {
            if secure { conversionDiagnostics.record(.keyboard, "secureInput") }
            resetKeyboardState(); return event
        }
        let key = UInt16(event.getIntegerValueField(.keyboardEventKeycode)), flags = event.flags.rawValue & Shortcut.mask
        if type == .keyDown, event.getIntegerValueField(.keyboardEventAutorepeat) == 0 { suppressedKeys.remove(key) }
        if settings.recording != nil {
            if type == .flagsChanged {
                if let shortcut = shortcutRecorder.changed(flags) { saveShortcut(shortcut) }
                // Keep the session's modifier state in sync while recording.
                return event
            } else if type == .keyDown {
                if key == 53 { settings.recording = nil; shortcutRecorder.reset() }
                else { saveShortcut(shortcutRecorder.keyPressed(key,flags:flags)); suppressedKeys.insert(key) }
            }
            return nil
        }
        let boundary = WordBoundary(key: key)
        if excluded(manual:true) {
            if type == .keyDown, let boundary { diagnose(.boundary, "appPaused", boundary: boundary.rawValue) }
            reset(); chord.reset(); return event
        }
        if type == .flagsChanged {
            reconcileStuckCapsLockIfNeeded()
            if key == UInt16(kVK_CapsLock), settings.value.capsLockConfig.anyEnabled {
                let now = monotonicMs()
                if lastNativeCapsToggleMs == 0 || now < lastNativeCapsToggleMs || now - lastNativeCapsToggleMs > 600 {
                    if lastCapsRemapRecoveryMs == 0 || now < lastCapsRemapRecoveryMs || now - lastCapsRemapRecoveryMs >= 1500 {
                        lastCapsRemapRecoveryMs = now
                        log.warning("Detected unmapped Caps Lock key; reapplying HID remap")
                        conversionDiagnostics.record(.keyboard, "capsRemapRecovered")
                        capsRemapper.reapplyIfEnabled(clearHardwareCapsLock: true)
                        if settings.value.capsLockConfig.tapSwitch, !busy, !excluded(manual: true), !IsSecureEventInputEnabled() {
                            switchLayout()
                        }
                    }
                }
                return event
            }
            if capsState.isPressed {
                if (key == UInt16(kVK_Shift) || key == UInt16(kVK_RightShift)) && event.flags.contains(.maskShift) {
                    capsState.onShiftDownWhileHeld()
                }
                return event
            }
            if let combo = chord.changed(flags), let index = settings.value.shortcuts.firstIndex(where: { $0.key == nil && $0.modifiers == combo && $0.enabled }) { command(index) }
            return event
        }
        guard type == .keyDown else { return event }
        reconcileStuckCapsLockIfNeeded()
        let capsAct = capsState.onOtherKeyDown(config: settings.value.capsLockConfig)
        if capsAct.resetBuffer { reset() }
        if capsAct.skipAutoConvert {
            capsPreservesBufferUntilMs = 0
            if let holdTarget = capsState.activeHoldTargetLayout,
               !event.flags.contains(.maskCommand),
               !event.flags.contains(.maskControl),
               !event.flags.contains(.maskAlternate) {
                let translated = Layouts.text(key, flags: event.flags, sourceID: holdTarget)
                if !translated.isEmpty,
                   !translated.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) {
                    let units = Array(translated.utf16)
                    event.keyboardSetUnicodeString(stringLength: units.count, unicodeString: units)
                }
            }
            chord.keyPressed()
            return event
        }
        chord.keyPressed()
        if let index = settings.value.shortcuts.firstIndex(where: { $0.key == key && $0.modifiers == flags && $0.enabled }) {
            suppressedKeys.insert(key)
            if event.getIntegerValueField(.keyboardEventAutorepeat) == 0 { command(index) }
            return nil
        }
        guard flags & (Shortcut.command | Shortcut.control) == 0 else {
            if !buffer.text.isEmpty { diagnose(.buffer, "modifiedKeyReset", word: buffer.text) }
            reset(); return event
        }
        let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier ?? 0
        let source = Layouts.currentID
        if ownerPID != pid || (!ownerSource.isEmpty && ownerSource != source) {
            if !buffer.text.isEmpty { diagnose(.buffer, "inputContextChanged", word: buffer.text, source: source) }
            reset()
        }
        if key == 51 { justConverted = false; buffer.backspace(cancelAuto: settings.value.cancelKeys.contains(key)); undo = nil; return event }
        if [117,123,124,125,126,53,115,119,116,121].contains(key) {
            if !buffer.text.isEmpty { diagnose(.buffer, "navigationReset", word: buffer.text, source: source) }
            reset()
            if settings.value.cancelKeys.contains(key) { buffer.cancelAuto(); ownerPID = pid; ownerSource = source }
            return event
        }
        if buffer.text.isEmpty {
            owner = Focus.current(preferSpotlight: true); ownerPID = pid; ownerSource = source
            if owner?.secure == true {
                conversionDiagnostics.record(.keyboard, "secureInput")
                reset(); return event
            }
        }
        guard source == settings.value.english || source == settings.value.russian else {
            if let boundary { diagnose(.boundary, "unsupportedInputSource", boundary: boundary.rawValue, source: source) }
            reset(); return event
        }
        if let boundary {
            if boundary == .space { settings.activity.typed(1) }
            let word = buffer.text
            if convertAtBoundary(word, key: key, flags: event.flags, boundary: boundary, source: source) {
                suppressedKeys.insert(key)
                return nil
            }
            buffer.boundary(boundary.separator)
            if var previous = undo, previous.suffix.isEmpty { previous.suffix = boundary.separator; undo = previous } else { undo = nil }
            if boundary != .space {
                let lastEdit = undo
                reset()
                undo = lastEdit
            }
            return event
        }
        // CGEvent's Unicode payload can be empty or left in the previous layout.
        // The original obtains text from keycode + modifiers + the active TIS layout.
        let text = Layouts.text(key, flags: event.flags)
        guard !text.isEmpty, !text.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else { reset(); return event }
        extendUndo(with: text)
        justConverted = false
        buffer.append(text); settings.activity.typed(text.count); sound("keystroke")
        // The triggering key has not reached the editor yet. Suppress it and replay
        // the complete converted word, deleting only the already-delivered prefix.
        // Scheduling this after the callback raced the editor's input queue and could
        // discard the buffer or duplicate the triggering character.
        if automaticEnabled, !buffer.cancelled,
           shouldAutomaticallyConvert(buffer.text,completed:false,source:source), let owner {
            let word = buffer.text, after = convert(word)
            let delivered = String(word.dropLast(text.count))
            if word != after, performTyped(before:delivered,after:after,suffix:"",appendKey:nil,focus:owner,purpose:.automatic,undoBefore:word) {
                suppressedKeys.insert(key)
                return nil
            }
        }
        return event
    }
    func extendUndo(with text: String) {
        if var previous = undo, previous.suffix.isEmpty {
            let toRussian = previous.source == settings.value.russian
            let pc = settings.value.russian.contains("Win")
            let restore = { LayoutConversion.convert($0,toRussian:toRussian,pc:pc) }
            previous.before += previous.automatic ? TrailingPunctuation.originalContinuation(text, convert: restore) : restore(text)
            previous.after += text
            if previous.automatic {
                previous.learningWord = String(previous.before.dropLast(TrailingPunctuation.split(previous.after).suffix.count))
            }
            undo = previous
        } else { undo = nil }
    }

    private enum WordBoundary: String {
        case space, enter, tab

        init?(key: UInt16) {
            switch key {
            case 49: self = .space
            case 36,76: self = .enter
            case 48: self = .tab
            default: return nil
            }
        }

        var separator: String {
            switch self {
            case .space: return " "
            case .enter: return "\n"
            case .tab: return "\t"
            }
        }
    }

    private func convertAtBoundary(_ word: String, key: UInt16, flags: CGEventFlags, boundary: WordBoundary, source: String) -> Bool {
        guard !word.isEmpty else { return false }
        let reason: String?
        if justConverted { reason = "justConverted" }
        else if buffer.cancelled { reason = "cancelled" }
        else if settings.value.noTabEnter && boundary != .space { reason = "disabledBoundary" }
        else if !automaticEnabled { reason = "automaticDisabled" }
        else { reason = nil }
        if let reason {
            diagnose(.boundary, reason, word: word, boundary: boundary.rawValue, source: source)
            return false
        }
        guard word.count < 32 else {
            diagnose(.boundary, "wordTooLong", word: word, boundary: boundary.rawValue, source: source)
            return false
        }
        guard let candidate = TrailingPunctuation.conversionCandidate(word, isRussianWord: {
                  ownerSource == settings.value.english && endings.contains(convert($0))
              }, decision: {
                  rules.decision(for:normalize($0),completed:true,userRules:settings.value.rules,typedWord:$0)
              }, shouldConvert: {
                  shouldAutomaticallyConvert($0,completed:true,boundary:boundary.rawValue,source:source)
              }) else { return false }
        guard let owner, owner.stillFocused() else {
            diagnose(.boundary, "focusChanged", word: word, boundary: boundary.rawValue, source: source)
            return false
        }
        let converted = convert(candidate.word) + candidate.suffix
        guard converted != word else {
            diagnose(.boundary, "unchangedAfterMapping", word: word, boundary: boundary.rawValue, source: source)
            return false
        }
        return performTyped(before:word,after:converted,suffix:"",appendKey:key,appendFlags:flags,focus:owner,purpose:.automatic,learningWord:candidate.word)
    }

    func shouldAutomaticallyConvert(_ word: String, completed: Bool, boundary: String? = nil, source: String? = nil) -> Bool {
        guard !word.isEmpty else { return false }
        guard word.count < 32 else {
            if completed { diagnose(.boundary, "wordTooLong", word: word, boundary: boundary, source: source) }
            return false
        }
        let normalized = normalize(word)
        let decision = rules.decision(for:normalized,completed:completed,userRules:settings.value.rules,typedWord:word)
        if completed || decision != .triggerMissing {
            diagnose(completed ? .boundary : .whileTyping, decision.rawValue, word: word, boundary: boundary, source: source)
        }
        guard decision.converts else { return false }
        if completed, decision == .dictionaryAllows {
            let target = ownerSource == settings.value.english ? settings.value.russian : settings.value.english
            // Original autocorrectWordLayout rejects a word that is also incorrect
            // in the destination layout, and plays the misprint sound (0x10003eec3).
            if rules.shouldConvert(normalize(convert(word),source:target),completed:true,userRules:[]) {
                diagnose(.boundary, "destinationRuleAlsoConverts", word: word, boundary: boundary, source: source)
                sound("misprint"); return false
            }
        }
        return true
    }

    private func diagnose(_ stage: ConversionDiagnostics.Stage, _ reason: String, word: String? = nil,
                          boundary: String? = nil, source: String? = nil) {
        guard conversionDiagnostics.isRecording else { return }
        guard !IsSecureEventInputEnabled() else {
            conversionDiagnostics.record(.keyboard, "secureInput")
            return
        }
        let application = NSWorkspace.shared.frontmostApplication
        guard application?.processIdentifier != ProcessInfo.processInfo.processIdentifier else { return }
        let mode = application?.bundleIdentifier.map(settings.appMode(for:)) ?? .global
        let context = ConversionDiagnostics.Context(
            application: application?.bundleIdentifier, inputSource: source ?? Layouts.currentID,
            appMode: mode.rawValue,
            automaticEnabled: settings.value.canConvertLayout && mode.automaticEnabled(global: settings.value.automatic),
            focusedElementExposed: owner.map { $0.element != nil })
        conversionDiagnostics.record(stage, reason, context: context, boundary: boundary, wordLength: word?.count,
                                     endsInPunctuation: word?.last.map(\.isPunctuation))
    }

    func conversionReport(example: String) throws -> Data {
        try conversionDiagnostics.report(configuration: .init(
            englishInputSource: settings.value.english, russianInputSource: settings.value.russian,
            automaticByDefault: settings.value.automatic, noTabEnter: settings.value.noTabEnter,
            noRepeatCorrection: settings.value.noRepeatCorrection, cancellationKeys: settings.value.cancelKeys.sorted(),
            bundledRuleCount: rules.count, enabledUserRuleCount: settings.value.rules.filter(\.enabled).count,
            keyboardRunning: settings.running, keyboardBlocker: settings.keyboardBlocker.map { String(describing: $0) },
            tapDisableCount: tapDisableCount, maxKeyboardCallbackMilliseconds: maxCallbackSeconds * 1000), example: example)
    }
    func normalize(_ word: String, source: String? = nil) -> String {
        guard (source ?? ownerSource) == settings.value.russian, settings.value.russian == "com.apple.keylayout.Russian" else { return word }
        return String(word.map { Self.russianToPC[$0] ?? $0 })
    }
    func convert(_ word: String) -> String { LayoutConversion.convert(word,toRussian:ownerSource == settings.value.english,pc:settings.value.russian.contains("Win")) }
    var currentMode: AppMode {
        if owner?.spotlightSearch == true {
            return settings.appMode(for: "com.apple.Spotlight")
        }
        return settings.appMode(for: NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? "")
    }
    var automaticEnabled: Bool {
        settings.value.canConvertLayout && currentMode.automaticEnabled(global:settings.value.automatic)
    }
    func excluded(manual: Bool) -> Bool {
        manual ? !currentMode.manualEnabled : !automaticEnabled
    }
    func saveShortcut(_ shortcut: Shortcut) {
        defer { settings.recording = nil; shortcutRecorder.reset(); chord.reset() }
        guard let index = settings.recording else { return }
        if settings.value.shortcuts.enumerated().contains(where: { $0.offset != index && $0.element == shortcut }) { settings.message = "Это сочетание уже назначено другой команде"; return }
        settings.value.shortcuts[index] = shortcut
    }
    func command(_ index: Int) {
        guard !busy, !excluded(manual:true), !IsSecureEventInputEnabled() else { return }
        switch index {
        case 0: settings.value.automatic.toggle(); reset(); onStatus?()
        case 3: switchLayout(); reset()
        case 4,5:
            guard settings.value.lunaEnabled else { return }
            let generation = self.generation
            let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier
            DispatchQueue.main.async { [weak self] in
                guard let self, self.generation == generation, !IsSecureEventInputEnabled(),
                      NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else { return }
                self.onProofread?(index == 4)
            }
        default:
            // A focus change or a new keystroke must invalidate a delayed command.
            guard let operation = beginInputOperation() else { return }
            let generation = self.generation
            let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier
            DispatchQueue.main.asyncAfter(deadline:.now()+0.025) { [weak self] in
                guard let self, self.endInputOperation(operation) else { return }
                if self.generation == generation, NSWorkspace.shared.frontmostApplication?.processIdentifier == pid {
                    self.manualConversion(changeCase:index == 2)
                }
                self.drainInput()
            }
        }
    }
    private func triggerDoubleCapsConversion(revertLayoutIfUnconverted: String?) {
        guard let operation = beginInputOperation() else { return }
        let generation = self.generation
        let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.015) { [weak self] in
            guard let self, self.endInputOperation(operation) else { return }
            if self.generation == generation, NSWorkspace.shared.frontmostApplication?.processIdentifier == pid {
                self.manualConversion(changeCase: false) {
                    if let revert = revertLayoutIfUnconverted {
                        self.switchToLayout(revert, silent: true, fromCaps: false)
                    }
                }
            }
            self.drainInput()
        }
    }
    func manualConversion(changeCase: Bool, onNoOp: (() -> Void)? = nil) {
        capsPreservesBufferUntilMs = 0
        guard changeCase || settings.value.canConvertLayout else {
            settings.message = Preferences.unsupportedConversionMessage
            onNoOp?()
            return
        }
        guard !busy, !IsSecureEventInputEnabled(), let focus = Focus.current(preferSpotlight:true), !focus.secure else {
            onNoOp?()
            return
        }
        let isAutocompleteSelection = !changeCase && focus.hasInlineAutocomplete(matching: buffer.convertible)
        if !isAutocompleteSelection,
           let selection = focus.selected, !selection.isEmpty,
           changeCase || !focus.terminal || buffer.convertible.isEmpty {
            replaceSelection(selection, focus:focus, changeCase:changeCase, onNoOp: onNoOp)
            return
        }
        if !changeCase, let undo, (undo.focus.stillFocused() || (focus.spotlightSearch && undo.focus.spotlightSearch)) {
            self.undo = nil
            if performTyped(before:undo.after,after:undo.before,suffix:undo.suffix,appendKey:nil,focus:focus,
                            purpose:.undo(learn:undo.automatic ? (undo.learningWord ?? undo.before) : nil),targetSource:undo.source) {
                return
            }
            onNoOp?()
            return
        }
        if !changeCase, !buffer.convertible.isEmpty,
           (owner?.stillFocused() == true || (focus.spotlightSearch && owner?.spotlightSearch == true) || focus.pid == ownerPID || focus.spotlightSearch) {
            let word = buffer.convertible, suffix = buffer.suffix
            if suffix.isEmpty { diagnose(.whileTyping, "manualBeforeBoundary", word: word) }
            let after = convert(word)
            let rule = manualLearningRule(before: word, after: after)
            if performTyped(before:word,after:after,suffix:suffix,appendKey:nil,focus:focus,purpose:.manual(rule)) {
                return
            }
        }
        if !changeCase,
           let extracted = focus.wordBeforeCaret(),
           let toRussian = TextEditingHelpers.detectToRussian(for: extracted.word) {
            let pc = settings.value.russian.contains("Win")
            let after = LayoutConversion.convert(extracted.word, toRussian: toRussian, pc: pc)
            let targetSource = toRussian ? settings.value.russian : settings.value.english
            let originSource = toRussian ? settings.value.english : settings.value.russian
            let previousOwnerSource = ownerSource
            ownerSource = originSource
            let rule = manualLearningRule(before: extracted.word, after: after)
            if performTyped(before: extracted.word, after: after, suffix: extracted.trailingSpace,
                            appendKey: nil, focus: focus, purpose: .manual(rule), targetSource: targetSource) {
                return
            }
            ownerSource = previousOwnerSource
        }
        // Clicks / navigation invalidate the physical buffer, so a pointer selection
        // in an opaque renderer must use the original's clipboard acquisition path.
        if (changeCase || (undo == nil && buffer.convertible.isEmpty)) && !focus.terminal && !focus.spotlightSearch {
            guard let operation = beginInputOperation() else {
                onNoOp?()
                return
            }
            let generation = self.generation
            access.copySelection(from:focus) { [weak self] selection in
                guard let self, self.endInputOperation(operation) else { return }
                if let selection, self.generation == generation, focus.stillFocused() {
                    self.replaceSelection(selection, focus:focus, changeCase:changeCase, onNoOp: onNoOp)
                } else {
                    onNoOp?()
                }
                self.drainInput()
            }
            return
        }
        settings.message = "Нет выделения или набранного слова для конвертации"
        onNoOp?()
    }
    func manualLearningRule(before: String, after: String) -> UserRule? {
        guard before != after, !before.isEmpty, before.count < 32,
              !after.isEmpty, after.allSatisfy(\.isLetter) else { return nil }
        return UserRule(text:before,caseSensitive:true,switches:true)
    }

    func rememberLastManualCorrection() {
        guard let rule = lastManualRule, !IsSecureEventInputEnabled() else { return }
        lastManualRule = nil
        settings.saveExactRule(rule)
    }
    private func replaceSelection(_ selection: String, focus: Focus, changeCase: Bool, onNoOp: (() -> Void)? = nil) {
        let pc = settings.value.russian.contains("Win")
        let replacement = changeCase ? LayoutConversion.changeCase(selection) : LayoutConversion.selection(selection,pc:pc)
        guard replacement != selection, !IsSecureEventInputEnabled(), focus.stillFocused(),
              let operation = beginInputOperation() else {
            onNoOp?()
            return
        }
        reset()
        let generation = self.generation
        let manualRule = changeCase ? nil : manualLearningRule(before:selection,after:replacement)
        let readback: TextEditReadback?
        if manualRule != nil, let value = focus.value, let range = focus.range, range.length == selection.utf16.count {
            readback = TextEditReadback(value: value, start: range.location, before: selection, after: replacement)
        } else {
            readback = nil
        }
        if !changeCase { clearManualRule() }
        // AX setters can report success without generating editor input events.
        // Command-V follows the same editor path as the original, including undo.
        access.paste(replacement,into:focus) { [weak self] ok in
            guard let self, self.endInputOperation(operation) else { return }
            defer { self.drainInput() }
            if ok {
                self.sound("selection")
                if !changeCase && self.generation == generation && focus.stillFocused() {
                    self.completeManualConversion(manualRule, after: readback, in: focus)
                    if self.settings.value.switchAfterSelection {
                        let target = self.layoutMatching(replacement)
                        self.silentSourceChange = target
                        if Layouts.select(target) {
                            self.showFeedback(pid: focus.pid, source: target)
                        } else {
                            self.silentSourceChange = nil
                        }
                    }
                }
            } else {
                onNoOp?()
            }
        }
    }
    func registerCancellation(_ word: String) {
        // PuntoUndoManager registerCancellation: learns on the second cancellation,
        // ignores words shorter than three UTF-16 units and persists pending counts.
        guard automaticEnabled, settings.value.learning || settings.value.showLearningPrompt else {
            settings.value.learningCounts.removeAll(); return
        }
        guard word.utf16.count >= 3 else { return }
        let count = settings.value.learningCounts[word,default:0] + 1
        settings.value.learningCounts[word] = count
        guard count >= 2 else { return }
        if settings.value.learning { learn(word) }
        else if settings.value.showLearningPrompt { pendingLearningPrompt = word }
    }
    func resolveLearningPrompt(for word: String, accepted: Bool, suppressFuturePrompts: Bool) {
        if accepted {
            settings.value.learning = true
            learn(word)
        } else {
            settings.value.learningCounts.removeValue(forKey: word)
        }
        if suppressFuturePrompts { settings.value.showLearningPrompt = false }
    }
    private func learn(_ word: String) {
        settings.saveExactRule(UserRule(text:word,caseSensitive:true))
    }
    private enum EraseStrategy {
        case backspaces(Int)
        case selectAllThenBackspace
        case axSelectionAlreadySetThenBackspace(originalCaret: CFRange)
        case axSelectionOverwriteOnly(originalCaret: CFRange)
    }
    @discardableResult
    private func performTyped(before: String, after: String, suffix: String, appendKey: UInt16?,
                              appendFlags: CGEventFlags = [], focus: Focus,
                              purpose: EditPurpose, targetSource: String? = nil, undoBefore: String? = nil, learningWord: String? = nil) -> Bool {
        capsPreservesBufferUntilMs = 0
        let automatic = purpose.isAutomatic
        guard !busy, before != after, focus.stillFocused(), !IsSecureEventInputEnabled() else {
            diagnose(.replacement, busy ? "keyboardBusy" : "replacementPreconditionFailed")
            return false
        }
        var actualBefore = before
        var actualAfter = after
        let typedTail = before + suffix
        let inlineAutocomplete = focus.hasInlineAutocomplete(matching: typedTail)
        // Never erase a user selection in a normal editor as though it were the buffered tail.
        if !automatic, let selected = focus.selected, !selected.isEmpty,
           !focus.terminal, !inlineAutocomplete, !focus.spotlightSearch {
            reset(); return false
        }
        var readback: TextEditReadback?
        if !focus.terminal, focus.editable, let value = focus.value, let range = focus.range {
            if let matched = TextEditingHelpers.normalizedCaseInsensitiveMatch(value: value, endUTF16: range.location, expected: typedTail) {
                let matchedWord = String(matched.dropLast(suffix.count))
                if matchedWord != before {
                    actualAfter = TextEditingHelpers.mirrorCapitalization(from: matchedWord, onto: after)
                    actualBefore = matchedWord
                }
                if !automatic && (range.length == 0 || inlineAutocomplete) {
                    readback = TextEditReadback(value: value, start: range.location - matched.utf16.count,
                                                before: matched, after: actualAfter + suffix)
                }
            } else if !automatic && range.length == 0 && range.location >= typedTail.utf16.count && !value.isEmpty {
                let role = focus.attribute(kAXRoleAttribute) as? String
                if focus.spotlightSearch || role == kAXTextFieldRole {
                    return false
                }
                // For multi-line / web / Electron AXTextAreas whose AX state can lag,
                // leave readback nil and proceed with keystroke replacement.
            }
        }
        let source = ownerSource.isEmpty ? Layouts.currentID : ownerSource
        let target = targetSource ?? (source == settings.value.english ? settings.value.russian : settings.value.english)
        let effectiveTypedTail = actualBefore + suffix
        let keepsBoundary = suffix == "\n" || suffix == "\t"
        var originalCaret: CFRange?
        var eraseStrategy: EraseStrategy = .backspaces(effectiveTypedTail.count)
        if !automatic && keepsBoundary {
            // A Return or Tab can submit text or move focus. Undo only a delimiter
            // verified in the same editor, and leave the delimiter in place.
            guard focus.editable,
                  let caret = focus.selectTypedTail(effectiveTypedTail, preserving: suffix) else {
                diagnose(.replacement, "typedTailUnavailable")
                settings.message = "Не удалось отменить исправление в этом поле"
                return false
            }
            originalCaret = caret
            eraseStrategy = .axSelectionOverwriteOnly(originalCaret: caret)
        } else if focus.spotlightSearch || inlineAutocomplete {
            if let mode = focus.prepareAtomicEndErase(typedTail: effectiveTypedTail) {
                switch mode {
                case .selectAllAndBackspace:
                    eraseStrategy = .selectAllThenBackspace
                case .axSelectAndBackspace(let caret):
                    originalCaret = caret
                    eraseStrategy = .axSelectionAlreadySetThenBackspace(originalCaret: caret)
                }
            } else if inlineAutocomplete {
                eraseStrategy = .backspaces(effectiveTypedTail.count + 1)
            }
        }
        if automatic || Layouts.currentID == target { silentSourceChange = target }
        guard Layouts.select(target) else {
            if let originalCaret { _ = focus.setSelection(originalCaret) }
            diagnose(.replacement, "inputSourceUnavailable", source:target)
            silentSourceChange = nil; settings.message = "Выбранная раскладка недоступна"; return false
        }
        guard let operation = beginInputOperation() else {
            if let originalCaret { _ = focus.setSelection(originalCaret) }
            return false
        }
        fenceCounter &+= 1
        let fence = TextAccess.fenceBase + fenceCounter
        if case .manual = purpose { clearManualRule() }
        pendingEdit = (fence, operation, purpose, focus, readback)
        pendingFeedback = (focus.pid,target)
        diagnose(.replacement, purpose.diagnosticReason, word: undoBefore ?? actualBefore, source:source)
        switch eraseStrategy {
        case .selectAllThenBackspace:
            access.key(0, flags: .maskCommand)
            access.key(51)
        case .axSelectionAlreadySetThenBackspace:
            access.key(51)
        case .axSelectionOverwriteOnly:
            break
        case .backspaces(let count):
            access.erase(count)
        }
        access.replay(actualAfter + (keepsBoundary ? "" : suffix), layout:target)
        if keepsBoundary { access.key(124) }
        if let appendKey { access.key(appendKey, flags: appendFlags) }
        buffer.reset(); owner = focus; ownerSource = target
        ownerPID = NSWorkspace.shared.frontmostApplication?.processIdentifier ?? focus.pid
        let ending = suffix + (appendKey.flatMap(WordBoundary.init(key:))?.separator ?? "")
        if appendKey == nil && suffix.isEmpty { buffer.append(actualAfter) }
        else if appendKey == 49 || suffix == " " { buffer.append(actualAfter); buffer.boundary(ending) }
        if settings.value.noRepeatCorrection { buffer.cancelAuto() }
        justConverted = true
        undo = (undoBefore ?? actualBefore,actualAfter,ending,focus,source,automatic,learningWord)
        sound(automatic ? "auto" : "undo")
        settings.message = "Готов к работе"
        if !access.postControl(fence) { finishEdit(fence, completed: false) }
        // A fence passes the same tap after every replacement event. Later physical
        // input is queued until then, so fast typing cannot overtake the replacement.
        DispatchQueue.main.asyncAfter(deadline:.now()+0.8) { [weak self] in
            guard let self, self.pendingFence == fence else { return }
            self.log.error("Replacement fence timed out; releasing queued input")
            self.finishEdit(fence, completed: false)
        }
        return true
    }
}
