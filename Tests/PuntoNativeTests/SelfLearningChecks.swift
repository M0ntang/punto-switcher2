import AppKit
import Carbon
import PuntoCore

private final class MockCapsLockRemapper: CapsLockRemapping {
    var enabledCalls: [Bool] = []
    var reapplyCalls: [Bool] = []
    var verifyCalls = 0
    var disabledSyncCount = 0
    var toggledCount = 0
    func setRemapEnabled(_ enabled: Bool) { enabledCalls.append(enabled) }
    func reapplyIfEnabled(clearHardwareCapsLock: Bool) { reapplyCalls.append(clearHardwareCapsLock) }
    func verifyAndReapplyIfMissing() { verifyCalls += 1 }
    func disableRemapSynchronously() { disabledSyncCount += 1 }
    func toggleHardwareCapsLock() { toggledCount += 1 }
}

// This check target feeds events directly to KeyboardEngine without changing macOS.
private var secureInputEnabled = false
func IsSecureEventInputEnabled() -> Bool { secureInputEnabled }

@main
struct SelfLearningChecks {
    let folder: URL
    let resources: URL

    static func main() {
        _ = NSApplication.shared
        let folder = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
        let resources = URL(fileURLWithPath: CommandLine.arguments[2], isDirectory: true)
        let checks = SelfLearningChecks(folder: folder, resources: resources)
        do {
            try checks.testEarlyCorrectionKeepsPunctuationInUndo()
            try checks.testModifierChordFiresOnlyOnFinalRelease()
            try checks.testTapInterruptionDiscardsIncompleteShortcut()
            try checks.testObsoleteReplayDoesNotCompleteNewReplay()
            try checks.testReplayKeepsQueueOrderWhenBusyAgain()
            try checks.testMissingReplayReleasesInput()
            try checks.testMissingReplayKeepsInputAtTheOriginalDestination()
            try checks.testStaleOperationCannotReleaseNewOperation()
            try checks.testReplayDoesNotPostIntoSecureInput()
            try checks.testSecureInputBypassesRecording()
            try checks.testEnabledLearningPersistsCountAndPreventsConversionAfterSecondCancellation()
            try checks.testLearningPromptDeliversOnceAndAcceptingItCreatesAnException()
            try checks.testDecliningResetsCountAndSuppressionStopsFuturePrompts()
            try checks.testLearnedRussianSpellingKeepsMatchingAfterReload()
            try checks.testReadbackDistinguishesDeliveryFromEditorChange()
            try checks.testRememberedManualCorrectionBecomesAnExactRule()
            try checks.testConversionDiagnosticsAreOptInAndExportInOrder()
            try checks.testCapsLockStuckKeyRecoveryAndDoubleTapPreservesBuffer()
            try checks.testCapsLockRemapperNeedsReapplyParsing()
            try checks.testRecoverTapAndRawCapsLockTriggerRemapReapply()
            try checks.testStuckOperationWatchdogAndStaleModifierRelease()
            try checks.testSettingsFlushOnlyWritesWhenDirty()
            print("PASS: modifier chords, event tap recovery, Secure Input, self-learning, Caps Lock recovery and diagnostic export")
        } catch {
            FileHandle.standardError.write(Data("\(error)\n".utf8))
            exit(EXIT_FAILURE)
        }
    }

    private let word = "ghbdtn"

    func testEarlyCorrectionKeepsPunctuationInUndo() throws {
        let engine = try makeEngine(learning: true, showPrompt: false)
        let focus = Focus(pid: ProcessInfo.processInfo.processIdentifier, element: nil, window: nil, appID: "test.fixture")
        for russian in ["com.apple.keylayout.Russian", "com.apple.keylayout.RussianWin"] {
            engine.settings.value.russian = russian
            for toRussian in [true, false] {
                let source = toRussian ? engine.settings.value.english : russian
                engine.ownerSource = source
                engine.undo = (toRussian ? "ghb" : "рудд", toRussian ? "при" : "hell", "", focus, source, true, nil)
                for character in (toRussian ? "вет,..." : "o,...") {
                    engine.extendUndo(with: String(character))
                }
                try check(engine.undo?.before == (toRussian ? "ghbdtn,..." : "руддщ,..."))
                try check(engine.undo?.after == (toRussian ? "привет,..." : "hello,..."))
                try check(engine.undo?.learningWord == (toRussian ? "ghbdtn" : "руддщ"))
                engine.registerCancellation(engine.undo!.learningWord!)
                try check(engine.settings.value.learningCounts[engine.undo!.before] == nil)
                // Input following a delivered boundary must invalidate the previous edit.
                engine.undo!.suffix = " "
                engine.extendUndo(with: "x")
                try check(engine.undo == nil)
            }
        }
    }

    func testModifierChordFiresOnlyOnFinalRelease() throws {
        let engine = try makeEngine(learning: false, showPrompt: false)
        let modifiers = Shortcut.command | Shortcut.option | Shortcut.shift
        // Observe command dispatch through a setting in the fixture instead of editing a real field.
        engine.settings.value.shortcuts[1] = Shortcut()
        engine.settings.value.shortcuts[0] = Shortcut(modifiers: modifiers)
        guard let events = ConversionChord.events(source: nil), let release = events.last else {
            throw CheckFailure(line: #line)
        }

        for event in events.dropLast() {
            _ = engine.handle(event.type, event)
            try check(engine.settings.value.automatic)
        }
        _ = engine.handle(release.type, release)
        try check(!engine.settings.value.automatic)
        _ = engine.handle(release.type, release)
        try check(!engine.settings.value.automatic)
    }

    func testTapInterruptionDiscardsIncompleteShortcut() throws {
        guard let events = ConversionChord.events(source: nil),
              let press = events.first else {
            throw CheckFailure(line: #line)
        }
        let shortGesture = Array(events.prefix(2)) + events.suffix(2)
        var held: CGEventFlags = [.maskCommand, .maskAlternate, .maskShift]
        let engine = try makeEngine(learning: false, showPrompt: false, currentModifierFlags: { held })
        engine.settings.value.shortcuts[1] = Shortcut()
        engine.settings.value.shortcuts[0] = Shortcut(modifiers: Shortcut.command | Shortcut.option)

        for interruption: CGEventType in [.tapDisabledByTimeout, .tapDisabledByUserInput] {
            engine.settings.value.automatic = true
            for event in events.prefix(3) { _ = engine.handle(event.type, event) }
            _ = engine.handle(interruption, press)
            for event in events.suffix(3) { _ = engine.handle(event.type, event) }
            try check(engine.settings.value.automatic)
            for event in shortGesture { _ = engine.handle(event.type, event) }
            try check(!engine.settings.value.automatic)
        }

        engine.settings.value.automatic = true
        for event in events.prefix(3) { _ = engine.handle(event.type, event) }
        engine.stop()
        for event in events.suffix(3) { _ = engine.handle(event.type, event) }
        try check(engine.settings.value.automatic)

        held = []
        _ = engine.handle(.tapDisabledByTimeout, press)
        for event in shortGesture { _ = engine.handle(event.type, event) }
        try check(!engine.settings.value.automatic)
    }

    func testObsoleteReplayDoesNotCompleteNewReplay() throws {
        guard let events = ConversionChord.events(source: nil), let release = events.last else {
            throw CheckFailure(line: #line)
        }
        let held: CGEventFlags = [.maskCommand, .maskAlternate, .maskShift]
        let engine = try makeEngine(learning: false, showPrompt: false, currentModifierFlags: { held })
        engine.settings.value.shortcuts[0] = Shortcut(modifiers: Shortcut.command | Shortcut.option)
        guard let operation = engine.beginInputOperation() else { throw CheckFailure(line: #line) }
        try check(engine.handle(release.type, release) == nil)
        try check(engine.handle(events[3].type, events[3]) == nil)
        try check(engine.endInputOperation(operation))
        guard let old = engine.prepareReplay() else { throw CheckFailure(line: #line) }
        _ = engine.handle(.tapDisabledByTimeout, release)
        guard let current = engine.prepareReplay() else { throw CheckFailure(line: #line) }
        try check(old != current)
        try check(replay(old, in: engine) == nil)
        try check(engine.pendingReplay == current)
        try check(replay(current, in: engine) != nil)
        try check(engine.pendingReplay == nil)
        guard let remaining = engine.prepareReplay() else { throw CheckFailure(line: #line) }
        try check(replay(remaining, in: engine) != nil)
        for event in events.suffix(3) { _ = engine.handle(event.type, event) }
        try check(engine.settings.value.automatic)
        for event in Array(events.prefix(2)) + events.suffix(2) { _ = engine.handle(event.type, event) }
        try check(!engine.settings.value.automatic)
    }

    func testSecureInputBypassesRecording() throws {
        guard let events = ConversionChord.events(source: nil), let press = events.first else {
            throw CheckFailure(line: #line)
        }
        let engine = try makeEngine(learning: false, showPrompt: false)
        let original = Shortcut(modifiers: Shortcut.control)
        engine.settings.value.shortcuts[0] = original
        engine.settings.value.shortcuts[1] = Shortcut()
        engine.settings.recording = 0
        _ = engine.handle(.flagsChanged, press)

        secureInputEnabled = true
        defer { secureInputEnabled = false }
        for event in events { try check(engine.handle(event.type, event) != nil) }
        try check(engine.settings.value.shortcuts[0] == original)
        try check(engine.settings.recording == 0)
        try check(engine.shortcutRecorder.changed(0) == nil)

        guard let operation = engine.beginInputOperation() else { throw CheckFailure(line: #line) }
        press.setIntegerValueField(.eventSourceUserData, value: 42)
        for event in events { try check(engine.handle(event.type, event) == nil) }
        secureInputEnabled = false
        try check(engine.endInputOperation(operation))
        for originalEvent in events {
            guard let next = engine.prepareReplay() else { throw CheckFailure(line: #line) }
            try check(replay(next, in: engine)?.flags == originalEvent.flags)
        }
        try check(engine.deferredEvents.isEmpty)
        try check(engine.settings.value.shortcuts[0] == original)
        try check(engine.settings.recording == 0)

        for event in events { _ = engine.handle(event.type, event) }
        try check(engine.settings.value.shortcuts[0] == Shortcut(modifiers: Shortcut.command | Shortcut.option | Shortcut.shift))
        try check(engine.settings.recording == nil)
    }

    func testReplayKeepsQueueOrderWhenBusyAgain() throws {
        guard let down = CGEvent(mouseEventSource: nil, mouseType: .leftMouseDown, mouseCursorPosition: .zero, mouseButton: .left),
              let up = CGEvent(mouseEventSource: nil, mouseType: .leftMouseUp, mouseCursorPosition: .zero, mouseButton: .left) else {
            throw CheckFailure(line: #line)
        }
        let engine = try makeEngine(learning: false, showPrompt: false)
        guard let operation = engine.beginInputOperation() else { throw CheckFailure(line: #line) }
        try check(engine.handle(down.type, down) == nil)
        try check(engine.handle(up.type, up) == nil)
        try check(engine.endInputOperation(operation))
        guard let first = engine.prepareReplay() else { throw CheckFailure(line: #line) }
        try check(engine.beginInputOperation() != nil)
        try check(replay(first, in: engine) == nil)
        try check(engine.deferredEvents.map { $0.event.type } == [.leftMouseDown, .leftMouseUp])
    }

    func testMissingReplayReleasesInput() throws {
        var posted: [CGEvent] = []
        let engine = try makeEngine(learning: false, showPrompt: false,
                                    access: TextAccess { posted.append($0) }, replayWait: .milliseconds(10),
                                    captureReplayDestination: { { false } })
        let key: UInt16 = 47
        guard let up = CGEvent(keyboardEventSource: nil, virtualKey: key, keyDown: false),
              let down = CGEvent(keyboardEventSource: nil, virtualKey: key, keyDown: true),
              let queued = ConversionChord.events(source: nil)?.first else { throw CheckFailure(line: #line) }
        down.flags = [.maskCommand]
        up.flags = [.maskCommand]
        engine.settings.value.shortcuts[0] = Shortcut(key: key, modifiers: Shortcut.command)
        try check(engine.handle(.keyDown, down) == nil)
        guard let operation = engine.beginInputOperation() else { throw CheckFailure(line: #line) }
        try check(engine.handle(.keyUp, up) == nil)
        try check(engine.handle(queued.type, queued) == nil)
        try check(engine.endInputOperation(operation))
        engine.drainInput()
        try check(posted.count == 1 && engine.pendingReplay != nil)
        try waitForReplayToDrain(engine)
        try check(posted.count == 1)

        try check(engine.handle(.keyDown, down) == nil)
        try check(engine.suppressedKeys.contains(key))
        try check(engine.handle(posted[0].type, posted[0]) == nil)
        try check(engine.suppressedKeys.contains(key))
        try check(engine.handle(.keyUp, up) == nil)
        try check(engine.handle(.keyUp, up) != nil)
    }

    func testMissingReplayKeepsInputAtTheOriginalDestination() throws {
        var posted: [CGEvent] = []
        let engine = try makeEngine(learning: false, showPrompt: false,
                                    access: TextAccess { posted.append($0) }, replayWait: .milliseconds(10),
                                    captureReplayDestination: { { true } })
        guard let operation = engine.beginInputOperation() else { throw CheckFailure(line: #line) }
        for key in [UInt16(0),11,8] {
            for down in [true,false] {
                guard let event = CGEvent(keyboardEventSource: nil, virtualKey: key, keyDown: down) else {
                    throw CheckFailure(line: #line)
                }
                try check(engine.handle(event.type, event) == nil)
            }
        }
        try check(engine.endInputOperation(operation))
        engine.drainInput()
        try check(posted.map(\.type) == [.null])
        try waitForReplayToDrain(engine)
        try check(posted.dropFirst().map(\.type) == [.keyDown,.keyUp,.keyDown,.keyUp,.keyDown,.keyUp])
        try check(posted.dropFirst().map { $0.getIntegerValueField(.keyboardEventKeycode) } == [0,0,11,11,8,8])
        try check(engine.handle(.null, posted[0]) == nil)
    }

    func testStaleOperationCannotReleaseNewOperation() throws {
        let engine = try makeEngine(learning: false, showPrompt: false)
        guard let original = engine.beginInputOperation(), let event = CGEvent(source: nil) else {
            throw CheckFailure(line: #line)
        }
        _ = engine.handle(.tapDisabledByTimeout, event)
        guard let current = engine.beginInputOperation() else { throw CheckFailure(line: #line) }
        try check(!engine.endInputOperation(original))
        try check(engine.busy)
        engine.appChanged()
        try check(engine.endInputOperation(current))
        try check(!engine.busy)
    }

    func testReplayDoesNotPostIntoSecureInput() throws {
        var posted = 0
        let engine = try makeEngine(learning: false, showPrompt: false,
                                    access: TextAccess { _ in posted += 1 })
        guard let event = ConversionChord.events(source: nil)?.first,
              let operation = engine.beginInputOperation() else { throw CheckFailure(line: #line) }
        try check(engine.handle(event.type, event) == nil)
        try check(engine.endInputOperation(operation))
        secureInputEnabled = true
        defer { secureInputEnabled = false }
        engine.drainInput()
        try check(posted == 0 && engine.pendingReplay == nil && engine.deferredEvents.isEmpty)
    }

    private func replay(_ tag: Int64, in engine: KeyboardEngine) -> CGEvent? {
        let event = TextAccess.controlEvent(tag)!
        return engine.handle(event.type, event)
    }

    private func waitForReplayToDrain(_ engine: KeyboardEngine) throws {
        let deadline = Date().addingTimeInterval(1)
        while engine.pendingReplay != nil && Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        try check(engine.pendingReplay == nil && engine.deferredEvents.isEmpty)
    }

    func testEnabledLearningPersistsCountAndPreventsConversionAfterSecondCancellation() throws {
        let engine = try makeEngine(learning: true, showPrompt: true)
        try check(engine.shouldAutomaticallyConvert("ghb", completed: false))
        try check(engine.shouldAutomaticallyConvert(word, completed: true))

        engine.registerCancellation(word)
        try check(engine.settings.value.learningCounts[word] == 1)
        try check(engine.settings.value.rules.isEmpty)
        engine.settings.flush()

        let resumed = reload(engine)
        try check(resumed.settings.value.learningCounts[word] == 1)
        resumed.registerCancellation(word)
        try check(resumed.pendingLearningPrompt == nil)
        try check(resumed.settings.value.learningCounts[word] == nil)
        resumed.settings.flush()

        let learned = reload(resumed)
        guard let rule = learned.settings.value.rules.first else {
            throw CheckFailure(line: #line)
        }
        try check(learned.settings.value.rules.count == 1)
        try check(rule.text == word)
        try check(rule.mode == .exact)
        try check(rule.enabled)
        try check(rule.caseSensitive)
        try check(!rule.switches)
        try check(!learned.shouldAutomaticallyConvert("ghb", completed: false))
        try check(!learned.shouldAutomaticallyConvert(word, completed: true))
        try check(learned.shouldAutomaticallyConvert("rfr", completed: true))
    }

    func testLearningPromptDeliversOnceAndAcceptingItCreatesAnException() throws {
        let engine = try makeEngine(learning: false, showPrompt: true)
        var offeredWords: [String] = []
        engine.onLearning = { word in
            offeredWords.append(word)
        }

        engine.registerCancellation(word)
        try check(engine.pendingLearningPrompt == nil)
        engine.registerCancellation(word)
        try check(engine.pendingLearningPrompt == word)
        try check(engine.settings.value.rules.isEmpty)
        engine.drainInput()
        engine.drainInput()
        let delivered = DispatchSemaphore(value: 0)
        DispatchQueue.main.async { delivered.signal() }
        let deadline = Date().addingTimeInterval(2)
        while delivered.wait(timeout: .now()) != .success {
            try check(Date() < deadline)
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        try check(offeredWords == [word])

        engine.resolveLearningPrompt(for: word, accepted: true, suppressFuturePrompts: false)
        try check(engine.settings.value.learning)
        try check(engine.settings.value.learningCounts[word] == nil)
        try check(!engine.shouldAutomaticallyConvert(word, completed: true))
    }

    func testDecliningResetsCountAndSuppressionStopsFuturePrompts() throws {
        let engine = try makeEngine(learning: false, showPrompt: true)
        engine.registerCancellation(word)
        engine.registerCancellation(word)
        try check(engine.pendingLearningPrompt == word)
        engine.drainInput()

        engine.resolveLearningPrompt(for: word, accepted: false, suppressFuturePrompts: false)
        try check(engine.settings.value.learningCounts[word] == nil)
        try check(engine.settings.value.showLearningPrompt)
        engine.registerCancellation(word)
        try check(engine.pendingLearningPrompt == nil)
        engine.registerCancellation(word)
        try check(engine.pendingLearningPrompt == word)
        engine.drainInput()

        engine.resolveLearningPrompt(for: word, accepted: false, suppressFuturePrompts: true)
        engine.registerCancellation(word)
        engine.registerCancellation(word)
        try check(engine.pendingLearningPrompt == nil)
        try check(!engine.settings.value.learning)
        try check(!engine.settings.value.showLearningPrompt)
        try check(engine.settings.value.rules.isEmpty)
        try check(engine.shouldAutomaticallyConvert(word, completed: true))
    }

    func testRememberedManualCorrectionBecomesAnExactRule() throws {
        let engine = try makeEngine(learning: false, showPrompt: false)
        let token = "qzqxq"
        let existing = UserRule(text: token, caseSensitive: true)
        engine.settings.value.rules = [UserRule(text: "qzq", mode: .prefix), existing]
        try check(!engine.shouldAutomaticallyConvert(token, completed: true))
        guard let rule = engine.manualLearningRule(before: token, after: engine.convert(token)) else {
            throw CheckFailure(line: #line)
        }
        try check(engine.manualLearningRule(before: "two words", after: "ецщ цщквы") == nil)
        try check(engine.manualLearningRule(before: "42", after: "42") == nil)
        engine.settings.saveExactRule(rule)
        engine.settings.flush()
        let reloaded = reload(engine)
        try check(reloaded.settings.value.rules.count == 2)
        try check(reloaded.settings.value.rules.first?.id == existing.id)
        try check(reloaded.shouldAutomaticallyConvert(token, completed: true))
        try check(!reloaded.shouldAutomaticallyConvert(token, completed: false))
        try check(!reloaded.shouldAutomaticallyConvert(token + "x", completed: true))
    }

    func testLearnedRussianSpellingKeepsMatchingAfterReload() throws {
        let engine = try makeEngine(learning: true, showPrompt: false)
        engine.ownerSource = engine.settings.value.russian
        let typed = "руддщё"
        let dictionarySpelling = engine.normalize(typed)
        try check(dictionarySpelling != typed)
        try check(engine.shouldAutomaticallyConvert(typed, completed: true))
        engine.registerCancellation(typed)
        engine.registerCancellation(typed)
        engine.settings.flush()

        let reloaded = reload(engine)
        reloaded.ownerSource = reloaded.settings.value.russian
        try check(reloaded.settings.value.rules.first?.text == typed)
        try check(!reloaded.shouldAutomaticallyConvert(typed, completed: true))
        try check(!reloaded.shouldAutomaticallyConvert("рудд", completed: false))

        // Existing rules entered in either spelling keep working.
        reloaded.settings.value.rules = [UserRule(text: dictionarySpelling, caseSensitive: true)]
        try check(!reloaded.shouldAutomaticallyConvert(typed, completed: true))
    }

    func testReadbackDistinguishesDeliveryFromEditorChange() throws {
        let offset = "🙂 ".utf16.count
        let readback = TextEditReadback(value: "🙂 што\u{00a0}", start: offset, before: "што ", after: "inj ")
        try check(readback != nil)
        try check(readback?.confirms("🙂 што ") == false)
        try check(readback?.confirms("🙂 што inj ") == false)
        try check(readback?.confirms("🙂 inj следующий текст") == true)
        try check(TextEditReadback(value: "🙂 unrelated", start: offset, before: "што ", after: "inj ") == nil)
    }

    func testConversionDiagnosticsAreOptInAndExportInOrder() throws {
        let engine = try makeEngine(learning: false, showPrompt: false)
        let diagnostics = engine.conversionDiagnostics
        let privateToken = "privateWordFixture"
        diagnostics.record(.keyboard, "beforeOptIn")
        try check(!diagnostics.hasSession)
        diagnostics.start()
        _ = engine.shouldAutomaticallyConvert(privateToken, completed: true, boundary: "space")
        secureInputEnabled = true
        _ = engine.shouldAutomaticallyConvert(privateToken, completed: true, boundary: "space")
        secureInputEnabled = false
        diagnostics.stop()
        diagnostics.record(.keyboard, "afterStop")
        let report = try engine.conversionReport(example: "test → тест")
        let json = try JSONSerialization.jsonObject(with: report) as? [String: Any]
        let events = json?["events"] as? [[String: Any]] ?? []
        try check(json?["schemaVersion"] as? Int == 1)
        try check(json?["userProvidedExample"] as? String == "test → тест")
        try check(events.contains { $0["reason"] as? String == "secureInput" && $0["context"] == nil && $0["wordLength"] == nil })
        let encoded = String(decoding: report, as: UTF8.self)
        try check(!encoded.contains(privateToken))
        try check(!encoded.contains("beforeOptIn"))
        try check(!encoded.contains("afterStop"))

        diagnostics.start()
        for index in 0..<410 { diagnostics.record(.keyboard, "event\(index)") }
        diagnostics.record(.keyboard, "secureInput")
        diagnostics.record(.keyboard, "secureInput")
        let wrapped = try engine.conversionReport(example: "")
        let wrappedJSON = try JSONSerialization.jsonObject(with: wrapped) as? [String: Any]
        let wrappedEvents = wrappedJSON?["events"] as? [[String: Any]] ?? []
        try check(wrappedJSON?["overwrittenEvents"] as? Int == 11)
        try check(wrappedJSON?["userProvidedExample"] == nil)
        try check(wrappedEvents.count == 400)
        try check(wrappedEvents.first?["reason"] as? String == "event11")
        try check(wrappedEvents.last?["reason"] as? String == "secureInput")
    }

    func testCapsLockStuckKeyRecoveryAndDoubleTapPreservesBuffer() throws {
        var nowMs: UInt64 = 1000
        var capsDown = false
        let remapper = MockCapsLockRemapper()
        let folder = self.folder.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let originalLayout = Layouts.currentID
        defer { _ = Layouts.select(originalLayout) }
        let installedIDs = Layouts.all.compactMap { Layouts.property($0, kTISPropertyInputSourceID) }
        var preferences = Preferences()
        preferences.automatic = true
        if let ru = installedIDs.first(where: { $0.contains("RussianWin") }) ?? installedIDs.first(where: { $0.contains("Russian") }) {
            preferences.russian = ru
        }
        if let en = installedIDs.first(where: { $0 == "com.apple.keylayout.ABC" }) ?? installedIDs.first(where: { $0 == "com.apple.keylayout.US" }) {
            preferences.english = en
        }
        try JSONEncoder().encode(preferences).write(to: folder.appendingPathComponent("settings.json"))
        let engine = KeyboardEngine(
            settings: Settings(folder: folder),
            resources: resources,
            capsRemapper: remapper,
            monotonicMs: { nowMs },
            isCapsKeyPhysicallyDown: { capsDown }
        )
        engine.ownerSource = engine.settings.value.english
        _ = Layouts.select(engine.settings.value.english)

        // 1. Stuck Caps Lock (missed keyUp) recovers on the next regular keyDown
        guard let f18Down = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(kVK_F18), keyDown: true),
              let letterA = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(kVK_ANSI_A), keyDown: true) else {
            throw CheckFailure(line: #line)
        }
        capsDown = true
        _ = engine.handle(.keyDown, f18Down)
        try check(engine.capsState.isPressed)
        // Simulate missed keyUp: hardware key is no longer down
        capsDown = false
        nowMs += 300
        _ = engine.handle(.keyDown, letterA)
        try check(!engine.capsState.isPressed)
        try check(!engine.buffer.text.isEmpty)

        // 2. Fresh non-autorepeat kVK_F18 keyDown recovers even if capsState was stuck true
        nowMs += 1000
        capsDown = true
        _ = engine.handle(.keyDown, f18Down)
        try check(engine.capsState.isPressed)
        nowMs += 600
        f18Down.setIntegerValueField(.keyboardEventAutorepeat, value: 0)
        _ = engine.handle(.keyDown, f18Down)
        try check(engine.capsState.isPressed)
        // Verify buffer was preserved during the Caps Lock window even across duplicate inputSourceChanged calls
        let savedBuffer = engine.buffer.text
        try check(!savedBuffer.isEmpty)
        engine.ownerSource = engine.settings.value.english
        engine.lastInputSource = ""
        engine.inputSourceChanged()
        engine.lastInputSource = ""
        engine.inputSourceChanged()
        try check(engine.buffer.text == savedBuffer)

        // 3. Releasing Caps Lock cleanly clears pressed state
        guard let f18Up = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(kVK_F18), keyDown: false) else {
            throw CheckFailure(line: #line)
        }
        capsDown = false
        nowMs += 50
        _ = engine.handle(.keyUp, f18Up)
        try check(!engine.capsState.isPressed)
    }

    func testCapsLockRemapperNeedsReapplyParsing() throws {
        let mappedSingle = """
        RegistryID  Key                   Value
        100000b4f   UserKeyMapping   (
                {
                HIDKeyboardModifierMappingDst = 30064771181;
                HIDKeyboardModifierMappingSrc = 30064771129;
            }
        )
        """
        try check(!CapsLockRemapper.keyboardMappingNeedsReapply(from: mappedSingle))

        let nullSingle = """
        RegistryID  Key                   Value
        100000b4f   UserKeyMapping   (null)
        """
        try check(CapsLockRemapper.keyboardMappingNeedsReapply(from: nullSingle))

        let twoWithSecondNull = """
        RegistryID  Key                   Value
        100000b4f   UserKeyMapping   (
                {
                HIDKeyboardModifierMappingDst = 30064771181;
                HIDKeyboardModifierMappingSrc = 30064771129;
            }
        )
        100000c10   UserKeyMapping   (null)
        """
        try check(CapsLockRemapper.keyboardMappingNeedsReapply(from: twoWithSecondNull))

        let unrelatedMapping = """
        RegistryID  Key                   Value
        100000b4f   UserKeyMapping   (
                {
                HIDKeyboardModifierMappingDst = 30064771130;
                HIDKeyboardModifierMappingSrc = 30064771129;
            }
        )
        """
        try check(CapsLockRemapper.keyboardMappingNeedsReapply(from: unrelatedMapping))
        try check(CapsLockRemapper.keyboardMappingNeedsReapply(from: ""))
    }

    func testRecoverTapAndRawCapsLockTriggerRemapReapply() throws {
        var nowMs: UInt64 = 10_000
        let remapper = MockCapsLockRemapper()
        let folder = self.folder.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        var preferences = Preferences()
        preferences.automatic = true
        try JSONEncoder().encode(preferences).write(to: folder.appendingPathComponent("settings.json"))
        let engine = KeyboardEngine(
            settings: Settings(folder: folder),
            resources: resources,
            capsRemapper: remapper,
            monotonicMs: { nowMs },
            isCapsKeyPhysicallyDown: { false }
        )

        guard let rawCaps = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(kVK_CapsLock), keyDown: true),
              let f18Cmd = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(kVK_F18), keyDown: true),
              let dummy = CGEvent(source: nil) else {
            throw CheckFailure(line: #line)
        }
        rawCaps.type = .flagsChanged
        f18Cmd.flags = [.maskCommand]

        // 1. tapDisabledByTimeout triggers reapplyIfEnabled(clearHardwareCapsLock: false)
        _ = engine.handle(.tapDisabledByTimeout, dummy)
        try check(remapper.reapplyCalls == [false])

        // 2. Raw kVK_CapsLock flagsChanged triggers reapplyIfEnabled(clearHardwareCapsLock: true)
        _ = engine.handle(.flagsChanged, rawCaps)
        try check(remapper.reapplyCalls == [false, true])

        // 3. Rate limit suppresses immediate duplicate raw kVK_CapsLock within 1500ms
        nowMs += 500
        _ = engine.handle(.flagsChanged, rawCaps)
        try check(remapper.reapplyCalls == [false, true])

        // 4. After 1500ms, raw kVK_CapsLock triggers reapply again
        nowMs += 1100
        _ = engine.handle(.flagsChanged, rawCaps)
        try check(remapper.reapplyCalls == [false, true, true])

        // 5. Cmd+CapsLock followed immediately by raw kVK_CapsLock within 600ms does NOT falsely trigger reapply
        nowMs += 2000
        _ = engine.handle(.keyDown, f18Cmd)
        nowMs += 100
        _ = engine.handle(.flagsChanged, rawCaps)
        try check(remapper.reapplyCalls == [false, true, true])

        // 6. After 600ms past Cmd+CapsLock toggle, raw kVK_CapsLock triggers reapply again
        nowMs += 600
        _ = engine.handle(.flagsChanged, rawCaps)
        try check(remapper.reapplyCalls == [false, true, true, true])
    }

    func testStuckOperationWatchdogAndStaleModifierRelease() throws {
        var nowMs: UInt64 = 1000
        var posted: [CGEvent] = []
        let engine = KeyboardEngine(
            settings: Settings(folder: self.folder.appendingPathComponent(UUID().uuidString)),
            resources: resources,
            currentModifierFlags: { [.maskCommand, .maskAlternate, .maskShift] },
            access: TextAccess { posted.append($0) },
            monotonicMs: { nowMs },
            isCapsKeyPhysicallyDown: { false },
            captureReplayDestination: { { false } }
        )
        engine.settings.value.automatic = true
        engine.settings.value.shortcuts[1] = Shortcut()
        engine.settings.value.shortcuts[0] = Shortcut(modifiers: Shortcut.command | Shortcut.option | Shortcut.shift)

        // 1. Stuck input operation > 5000ms is cleared by verifyHealth() and queued input is drained
        guard let op = engine.beginInputOperation(),
              let keyA = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(kVK_ANSI_A), keyDown: true) else {
            throw CheckFailure(line: #line)
        }
        try check(engine.busy)
        try check(engine.handle(.keyDown, keyA) == nil)
        try check(engine.deferredEvents.count == 1)
        nowMs += 4_999
        engine.verifyHealth()
        try check(engine.busy)
        nowMs += 2
        engine.verifyHealth()
        try check(!engine.busy)
        try check(!engine.endInputOperation(op))
        try check(engine.pendingReplay != nil || engine.deferredEvents.isEmpty)

        // 2. Non-modifier keyDown with 0 modifiers clears stale waitingForModifierRelease
        let engine2 = KeyboardEngine(
            settings: Settings(folder: self.folder.appendingPathComponent(UUID().uuidString)),
            resources: resources,
            currentModifierFlags: { [.maskCommand, .maskAlternate, .maskShift] },
            monotonicMs: { nowMs },
            isCapsKeyPhysicallyDown: { false }
        )
        engine2.settings.value.automatic = true
        engine2.settings.value.shortcuts[1] = Shortcut()
        engine2.settings.value.shortcuts[0] = Shortcut(modifiers: Shortcut.command | Shortcut.option | Shortcut.shift)
        guard let events = ConversionChord.events(source: nil),
              let letterB = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(kVK_ANSI_B), keyDown: true) else {
            throw CheckFailure(line: #line)
        }
        // Trigger resyncModifiers while currentModifierFlags reports held modifiers
        _ = engine2.handle(.tapDisabledByTimeout, letterB)
        // Next normal keyDown arrives with empty flags, clearing waitingForModifierRelease
        letterB.flags = []
        _ = engine2.handle(.keyDown, letterB)
        // Now the modifier chord should fire immediately on final release
        for event in events {
            _ = engine2.handle(event.type, event)
        }
        try check(!engine2.settings.value.automatic)
    }

    func testSettingsFlushOnlyWritesWhenDirty() throws {
        let dir = self.folder.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        let settingsFile = dir.appendingPathComponent("settings.json")
        let settings = Settings(folder: dir)

        // Fresh unmutated Settings should not write on plain flush()
        settings.flush()
        try check(!FileManager.default.fileExists(atPath: settingsFile.path))

        // force: true writes even when not dirty
        settings.flush(force: true)
        try check(FileManager.default.fileExists(atPath: settingsFile.path))

        // Removing the file and calling plain flush() does not rewrite when clean
        try FileManager.default.removeItem(at: settingsFile)
        settings.flush()
        try check(!FileManager.default.fileExists(atPath: settingsFile.path))

        // Mutating value marks dirty and plain flush() writes it
        settings.value.automatic.toggle()
        settings.flush()
        try check(FileManager.default.fileExists(atPath: settingsFile.path))

        // Subsequent clean flush() does not rewrite
        try FileManager.default.removeItem(at: settingsFile)
        settings.flush()
        try check(!FileManager.default.fileExists(atPath: settingsFile.path))
    }

    private func makeEngine(learning: Bool, showPrompt: Bool,
                            currentModifierFlags: @escaping () -> CGEventFlags = { [] },
                            access: TextAccess = TextAccess(), replayWait: DispatchTimeInterval = .milliseconds(250),
                            captureReplayDestination: @escaping () -> (() -> Bool) = { { false } }) throws -> KeyboardEngine {
        let folder = self.folder.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)

        var preferences = Preferences()
        preferences.automatic = true
        preferences.learning = learning
        preferences.showLearningPrompt = showPrompt
        try JSONEncoder().encode(preferences).write(to: folder.appendingPathComponent("settings.json"))
        return makeEngine(folder: folder, currentModifierFlags: currentModifierFlags, access: access, replayWait: replayWait,
                          captureReplayDestination: captureReplayDestination)
    }

    private func reload(_ engine: KeyboardEngine) -> KeyboardEngine {
        makeEngine(folder: engine.settings.folder)
    }

    private func makeEngine(folder: URL, currentModifierFlags: @escaping () -> CGEventFlags = { [] },
                            access: TextAccess = TextAccess(), replayWait: DispatchTimeInterval = .milliseconds(250),
                            captureReplayDestination: @escaping () -> (() -> Bool) = { { false } }) -> KeyboardEngine {
        let engine = KeyboardEngine(settings: Settings(folder: folder), resources: resources,
                                    currentModifierFlags: currentModifierFlags, access: access, replayWait: replayWait,
                                    captureReplayDestination: captureReplayDestination)
        engine.ownerSource = engine.settings.value.english
        return engine
    }
}

private struct CheckFailure: Error, CustomStringConvertible {
    let line: UInt
    var description: String { "Self-learning check failed at SelfLearningChecks.swift:\(line)" }
}

private func check(_ condition: @autoclosure () -> Bool, line: UInt = #line) throws {
    guard condition() else { throw CheckFailure(line: line) }
}
