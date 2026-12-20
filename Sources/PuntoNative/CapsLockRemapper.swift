import AppKit
import Foundation
import IOKit
import IOKit.hid
import IOKit.hidsystem

protocol CapsLockRemapping: AnyObject {
    func setRemapEnabled(_ enabled: Bool)
    func reapplyIfEnabled(clearHardwareCapsLock: Bool)
    func verifyAndReapplyIfMissing()
    func disableRemapSynchronously()
    func toggleHardwareCapsLock()
}

final class CapsLockRemapper: CapsLockRemapping, @unchecked Sendable {
    static let shared = CapsLockRemapper()

    static let capsLockUsage: UInt64 = 0x700000039
    static let f18Usage: UInt64 = 0x70000006D
    private static let keyboardMatching = #"{"PrimaryUsagePage":1,"PrimaryUsage":6}"#

    struct MappingPair: Equatable, Hashable, Sendable {
        let src: UInt64
        let dst: UInt64
    }

    private let lock = NSLock()
    private let hidQueue = DispatchQueue(label: "dev.rshagiev.PuntoNative.hidutil", qos: .userInitiated)
    private var isRemapped = false
    private var hooksInstalled = false
    private var signalSources: [DispatchSourceSignal] = []
    private var workspaceObservers: [NSObjectProtocol] = []
    private var distributedObservers: [NSObjectProtocol] = []
    private var hidManager: IOHIDManager?
    private var pendingReapplyWorkItem: DispatchWorkItem?
    private var pendingFollowUpWorkItem: DispatchWorkItem?

    private init() {}

    func installTerminationSafetyHooks() {
        lock.lock()
        let shouldInstall = !hooksInstalled
        hooksInstalled = true
        lock.unlock()

        guard shouldInstall else { return }

        atexit {
            CapsLockRemapper.shared.restoreSyncOnExit()
        }

        // Safe GCD signal sources instead of unsafe async-signal-unsafe POSIX handlers
        for sig in [SIGTERM, SIGINT, SIGHUP] {
            signal(sig, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: sig, queue: DispatchQueue.global(qos: .userInitiated))
            source.setEventHandler {
                CapsLockRemapper.shared.restoreSyncOnExit()
                exit(0)
            }
            source.resume()
            lock.lock()
            signalSources.append(source)
            lock.unlock()
        }

        let wsCenter = NSWorkspace.shared.notificationCenter
        let wakeObs = wsCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.scheduleReapplyIfEnabled(staggeredRetry: true)
        }
        let screensWakeObs = wsCenter.addObserver(
            forName: NSWorkspace.screensDidWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.scheduleReapplyIfEnabled(staggeredRetry: true)
        }
        let sessionActiveObs = wsCenter.addObserver(
            forName: NSWorkspace.sessionDidBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.scheduleReapplyIfEnabled(staggeredRetry: true)
        }
        let powerOffObs = wsCenter.addObserver(
            forName: NSWorkspace.willPowerOffNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.restoreSyncOnExit()
        }
        let unlockedObs = DistributedNotificationCenter.default().addObserver(
            forName: Notification.Name("com.apple.screenIsUnlocked"),
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.scheduleReapplyIfEnabled(staggeredRetry: true)
        }
        lock.lock()
        workspaceObservers.append(contentsOf: [wakeObs, screensWakeObs, sessionActiveObs, powerOffObs])
        distributedObservers.append(unlockedObs)
        lock.unlock()

        installHIDKeyboardObserverOnMain()
    }

    func setRemapEnabled(_ enabled: Bool) {
        lock.lock()
        let currentlyRemapped = isRemapped
        if enabled == currentlyRemapped {
            lock.unlock()
            return
        }
        isRemapped = enabled
        lock.unlock()

        if enabled {
            installTerminationSafetyHooks()
        }

        hidQueue.async { [weak self] in
            guard let self else { return }
            self.lock.lock()
            let desired = self.isRemapped
            self.lock.unlock()
            guard desired == enabled else { return }
            if enabled {
                self.setHardwareCapsLockState(false)
                self.applyCapsToF18PreservingOtherMappings()
            } else {
                self.removeCapsToF18PreservingOtherMappings()
            }
        }
    }

    func reapplyIfEnabled(clearHardwareCapsLock: Bool) {
        hidQueue.async { [weak self] in
            guard let self else { return }
            self.lock.lock()
            let active = self.isRemapped
            self.lock.unlock()
            guard active else { return }
            if clearHardwareCapsLock {
                self.setHardwareCapsLockState(false)
            }
            self.applyCapsToF18PreservingOtherMappings()
        }
    }

    func verifyAndReapplyIfMissing() {
        hidQueue.async { [weak self] in
            guard let self else { return }
            self.lock.lock()
            let active = self.isRemapped
            self.lock.unlock()
            guard active else { return }
            if let out = self.runHidutilOutput(arguments: ["property", "--matching", Self.keyboardMatching, "--get", "UserKeyMapping"]),
               Self.keyboardMappingNeedsReapply(from: out) {
                self.applyCapsToF18PreservingOtherMappings()
            }
        }
    }

    func disableRemapSynchronously() {
        if Thread.isMainThread {
            pendingReapplyWorkItem?.cancel()
            pendingReapplyWorkItem = nil
            pendingFollowUpWorkItem?.cancel()
            pendingFollowUpWorkItem = nil
        }
        lock.lock()
        let wasRemapped = isRemapped
        isRemapped = false
        lock.unlock()

        guard wasRemapped else { return }
        hidQueue.sync {
            self.removeCapsToF18PreservingOtherMappings()
        }
    }

    func toggleHardwareCapsLock() {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching(kIOHIDSystemClass))
        guard service != 0 else { return }
        defer { IOObjectRelease(service) }

        var connect: io_connect_t = 0
        let openRes = IOServiceOpen(service, mach_task_self_, UInt32(kIOHIDParamConnectType), &connect)
        guard openRes == KERN_SUCCESS else { return }
        defer { IOServiceClose(connect) }

        var state = false
        if IOHIDGetModifierLockState(connect, Int32(kIOHIDCapsLockState), &state) == KERN_SUCCESS {
            IOHIDSetModifierLockState(connect, Int32(kIOHIDCapsLockState), !state)
        }
    }

    func setHardwareCapsLockState(_ enabled: Bool) {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching(kIOHIDSystemClass))
        guard service != 0 else { return }
        defer { IOObjectRelease(service) }

        var connect: io_connect_t = 0
        let openRes = IOServiceOpen(service, mach_task_self_, UInt32(kIOHIDParamConnectType), &connect)
        guard openRes == KERN_SUCCESS else { return }
        defer { IOServiceClose(connect) }

        IOHIDSetModifierLockState(connect, Int32(kIOHIDCapsLockState), enabled)
    }

    static func parseExistingMappings(from output: String) -> [MappingPair] {
        var seen = Set<MappingPair>()
        var result: [MappingPair] = []

        let pattern = #"\{[^}]*\}"#
        guard let blockRegex = try? NSRegularExpression(pattern: pattern, options: [.dotMatchesLineSeparators]) else {
            return []
        }

        let nsOut = output as NSString
        let matches = blockRegex.matches(in: output, range: NSRange(location: 0, length: nsOut.length))
        for match in matches {
            let block = nsOut.substring(with: match.range)
            guard let src = extractUInt64Value(key: "HIDKeyboardModifierMappingSrc", in: block),
                  let dst = extractUInt64Value(key: "HIDKeyboardModifierMappingDst", in: block) else {
                continue
            }
            let pair = MappingPair(src: src, dst: dst)
            if seen.insert(pair).inserted {
                result.append(pair)
            }
        }
        return result
    }

    private static func extractUInt64Value(key: String, in text: String) -> UInt64? {
        let pattern = "\(NSRegularExpression.escapedPattern(for: key))\\s*=\\s*(0x[0-9A-Fa-f]+|\\d+)"
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: text, range: NSRange(location: 0, length: (text as NSString).length)),
              match.numberOfRanges >= 2 else {
            return nil
        }
        let raw = (text as NSString).substring(with: match.range(at: 1))
        if raw.lowercased().hasPrefix("0x") {
            return UInt64(raw.dropFirst(2), radix: 16)
        }
        return UInt64(raw)
    }

    static func keyboardMappingNeedsReapply(from output: String) -> Bool {
        let target = MappingPair(src: capsLockUsage, dst: f18Usage)
        let headerPattern = #"^[0-9A-Fa-f]+\s+UserKeyMapping\b"#
        guard let headerRegex = try? NSRegularExpression(pattern: headerPattern, options: [.anchorsMatchLines]) else {
            return !parseExistingMappings(from: output).contains(target)
        }
        let nsOut = output as NSString
        let headers = headerRegex.matches(in: output, range: NSRange(location: 0, length: nsOut.length))
        guard !headers.isEmpty else {
            return !parseExistingMappings(from: output).contains(target)
        }
        for index in headers.indices {
            let start = headers[index].range.location
            let end = index + 1 < headers.count ? headers[index + 1].range.location : nsOut.length
            let block = nsOut.substring(with: NSRange(location: start, length: end - start))
            if !parseExistingMappings(from: block).contains(target) {
                return true
            }
        }
        return false
    }

    private func applyCapsToF18PreservingOtherMappings() {
        guard let current = readExistingMappings() else { return }
        var existing = current.filter {
            !($0.src == Self.capsLockUsage && $0.dst == Self.f18Usage)
        }
        existing.append(MappingPair(src: Self.capsLockUsage, dst: Self.f18Usage))
        setMappings(existing)
    }

    private func removeCapsToF18PreservingOtherMappings() {
        if let existing = readExistingMappings() {
            let remaining = existing.filter {
                !($0.src == Self.capsLockUsage && $0.dst == Self.f18Usage)
            }
            setMappings(remaining)
        } else {
            setMappings([])
        }
    }

    private func readExistingMappings() -> [MappingPair]? {
        guard let out = runHidutilOutput(arguments: ["property", "--matching", Self.keyboardMatching, "--get", "UserKeyMapping"]) else {
            return nil
        }
        return Self.parseExistingMappings(from: out)
    }

    private func setMappings(_ pairs: [MappingPair]) {
        let dicts: [[String: UInt64]] = pairs.map {
            [
                "HIDKeyboardModifierMappingSrc": $0.src,
                "HIDKeyboardModifierMappingDst": $0.dst
            ]
        }
        runHidutilSet(mappings: dicts)
    }

    private func scheduleReapplyIfEnabled(staggeredRetry: Bool = false) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.pendingReapplyWorkItem?.cancel()
            self.pendingFollowUpWorkItem?.cancel()
            self.pendingFollowUpWorkItem = nil
            let item = DispatchWorkItem { [weak self] in
                self?.reapplyIfEnabled(clearHardwareCapsLock: false)
            }
            self.pendingReapplyWorkItem = item
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4, execute: item)
            if staggeredRetry {
                let followUp = DispatchWorkItem { [weak self] in
                    self?.verifyAndReapplyIfMissing()
                }
                self.pendingFollowUpWorkItem = followUp
                DispatchQueue.main.asyncAfter(deadline: .now() + 2.0, execute: followUp)
            }
        }
    }

    private func installHIDKeyboardObserverOnMain() {
        let setup = { [weak self] in
            guard let self else { return }
            let manager = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
            let matching: [String: Any] = [
                kIOHIDDeviceUsagePageKey as String: kHIDPage_GenericDesktop,
                kIOHIDDeviceUsageKey as String: kHIDUsage_GD_Keyboard
            ]
            IOHIDManagerSetDeviceMatching(manager, matching as CFDictionary)
            let context = Unmanaged.passUnretained(self).toOpaque()
            IOHIDManagerRegisterDeviceMatchingCallback(manager, { ctx, _, _, _ in
                guard let ctx else { return }
                let remapper = Unmanaged<CapsLockRemapper>.fromOpaque(ctx).takeUnretainedValue()
                remapper.scheduleReapplyIfEnabled(staggeredRetry: false)
            }, context)
            IOHIDManagerScheduleWithRunLoop(manager, CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue)
            _ = IOHIDManagerOpen(manager, IOOptionBits(kIOHIDOptionsTypeNone))
            self.lock.lock()
            self.hidManager = manager
            self.lock.unlock()
        }

        if Thread.isMainThread {
            setup()
        } else {
            DispatchQueue.main.async(execute: setup)
        }
    }

    private func restoreSyncOnExit() {
        lock.lock()
        let wasRemapped = isRemapped
        isRemapped = false
        lock.unlock()

        guard wasRemapped else { return }
        removeCapsToF18PreservingOtherMappings()
    }

    private func runHidutilOutput(arguments: [String]) -> String? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/hidutil")
        process.arguments = arguments
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice

        do {
            try process.run()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            guard process.terminationStatus == 0 else { return nil }
            return String(data: data, encoding: .utf8)
        } catch {
            return nil
        }
    }

    @discardableResult
    private func runHidutilSet(mappings: [[String: UInt64]]) -> Bool {
        let payload: [String: Any] = ["UserKeyMapping": mappings]
        guard let data = try? JSONSerialization.data(withJSONObject: payload),
              let json = String(data: data, encoding: .utf8) else {
            return false
        }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/hidutil")
        process.arguments = ["property", "--set", json]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice

        do {
            try process.run()
            process.waitUntilExit()
            return process.terminationStatus == 0
        } catch {
            return false
        }
    }
}
