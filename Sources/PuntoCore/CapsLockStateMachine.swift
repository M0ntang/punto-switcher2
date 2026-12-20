import Foundation

public struct CapsLockConfig: Codable, Equatable, Sendable {
    public var tapSwitch: Bool
    public var holdSwitch: Bool
    public var doubleTapConvert: Bool

    public init(tapSwitch: Bool = true, holdSwitch: Bool = true, doubleTapConvert: Bool = true) {
        self.tapSwitch = tapSwitch
        self.holdSwitch = holdSwitch
        self.doubleTapConvert = doubleTapConvert
    }

    public var anyEnabled: Bool { tapSwitch || holdSwitch || doubleTapConvert }
}

public struct CapsLockAction: Equatable, Sendable {
    public var suppressKey: Bool
    public var switchToLayout: String?
    public var silentSwitch: Bool
    public var triggerDoubleTap: Bool
    public var doubleTapRevertLayout: String?
    public var toggleNativeCapsLock: Bool
    public var resetBuffer: Bool
    public var skipAutoConvert: Bool

    public init(
        suppressKey: Bool = false,
        switchToLayout: String? = nil,
        silentSwitch: Bool = false,
        triggerDoubleTap: Bool = false,
        doubleTapRevertLayout: String? = nil,
        toggleNativeCapsLock: Bool = false,
        resetBuffer: Bool = false,
        skipAutoConvert: Bool = false
    ) {
        self.suppressKey = suppressKey
        self.switchToLayout = switchToLayout
        self.silentSwitch = silentSwitch
        self.triggerDoubleTap = triggerDoubleTap
        self.doubleTapRevertLayout = doubleTapRevertLayout
        self.toggleNativeCapsLock = toggleNativeCapsLock
        self.resetBuffer = resetBuffer
        self.skipAutoConvert = skipAutoConvert
    }
}

/// Pure value-type state machine for Caps Lock tap, hold, double-tap, and native passthrough.
public struct CapsLockStateMachine: Sendable {
    public static let holdThresholdMs: UInt64 = 200
    public static let doubleTapMinMs: UInt64 = 30
    public static let doubleTapMaxMs: UInt64 = 500

    public private(set) var isPressed = false
    private var nativeCapsPassthrough = false
    private var holdSwitched = false
    private var usedWhileHeld = false
    private var bufferResetForHold = false
    private var origLayout: String?
    private var targetLayout: String?
    private var pressTimeMs: UInt64 = 0
    private var lastTapMs: UInt64 = 0
    private var lastTapOrigLayout: String?

    public init() {}

    public var activeHoldTargetLayout: String? {
        (isPressed && holdSwitched) ? targetLayout : nil
    }

    public var activeHoldOriginLayout: String? {
        (isPressed && holdSwitched) ? origLayout : nil
    }

    public mutating func onCapsDown(
        nowMs: UInt64,
        isShift: Bool,
        isCtrl: Bool,
        isOpt: Bool,
        isCmd: Bool,
        currentLayout: String,
        alternateLayout: String,
        config: CapsLockConfig,
        isRepeat: Bool = false
    ) -> CapsLockAction {
        if (isCmd || isOpt) && !isCtrl {
            if !isRepeat {
                nativeCapsPassthrough = false
            }
            if !nativeCapsPassthrough {
                nativeCapsPassthrough = true
                lastTapMs = 0
                lastTapOrigLayout = nil
                return CapsLockAction(suppressKey: true, toggleNativeCapsLock: true, resetBuffer: true)
            }
            return CapsLockAction(suppressKey: true)
        }

        nativeCapsPassthrough = false

        if isCtrl {
            return CapsLockAction(suppressKey: true)
        }

        if !config.anyEnabled {
            return CapsLockAction()
        }

        if isPressed {
            return CapsLockAction(suppressKey: true)
        }

        isPressed = true
        pressTimeMs = nowMs
        holdSwitched = false
        usedWhileHeld = isShift
        bufferResetForHold = false

        if !isShift && config.doubleTapConvert {
            let diff = (lastTapMs != 0 && nowMs >= lastTapMs) ? (nowMs - lastTapMs) : UInt64.max
            if diff >= Self.doubleTapMinMs && diff <= Self.doubleTapMaxMs {
                let revert = lastTapOrigLayout
                lastTapMs = 0
                lastTapOrigLayout = nil
                return CapsLockAction(
                    suppressKey: true,
                    triggerDoubleTap: true,
                    doubleTapRevertLayout: revert
                )
            }
        }

        lastTapMs = isShift ? 0 : nowMs

        if config.tapSwitch || config.holdSwitch {
            origLayout = currentLayout
            targetLayout = alternateLayout
            holdSwitched = true
            lastTapOrigLayout = isShift ? nil : currentLayout
            return CapsLockAction(
                suppressKey: true,
                switchToLayout: alternateLayout,
                silentSwitch: !config.tapSwitch
            )
        }

        lastTapOrigLayout = nil
        return CapsLockAction(suppressKey: true)
    }

    public mutating func onCapsUp(nowMs: UInt64, config: CapsLockConfig) -> CapsLockAction {
        if isPressed {
            isPressed = false
            nativeCapsPassthrough = false
            if holdSwitched {
                holdSwitched = false
                let heldMs = nowMs >= pressTimeMs ? (nowMs - pressTimeMs) : 0
                let wasActualHold = usedWhileHeld || heldMs >= Self.holdThresholdMs
                let shouldRevert = config.holdSwitch && (wasActualHold || !config.tapSwitch)
                let revertTo = origLayout
                origLayout = nil
                targetLayout = nil

                if shouldRevert {
                    if wasActualHold {
                        lastTapMs = 0
                    }
                    lastTapOrigLayout = nil
                    return CapsLockAction(
                        suppressKey: true,
                        switchToLayout: revertTo,
                        silentSwitch: true,
                        resetBuffer: wasActualHold
                    )
                }
            }
            return CapsLockAction(suppressKey: true)
        }

        if nativeCapsPassthrough {
            nativeCapsPassthrough = false
            return CapsLockAction(suppressKey: true)
        }

        return CapsLockAction()
    }

    public mutating func onShiftDownWhileHeld() {
        guard isPressed else { return }
        usedWhileHeld = true
        lastTapMs = 0
        lastTapOrigLayout = nil
    }

    public mutating func onOtherKeyDown(config: CapsLockConfig) -> CapsLockAction {
        if !isPressed {
            lastTapMs = 0
            lastTapOrigLayout = nil
            return CapsLockAction()
        }

        usedWhileHeld = true
        lastTapMs = 0
        lastTapOrigLayout = nil

        guard config.holdSwitch else {
            return CapsLockAction()
        }

        var action = CapsLockAction(skipAutoConvert: true)
        if !bufferResetForHold {
            bufferResetForHold = true
            action.resetBuffer = true
        }
        return action
    }

    public mutating func cancelPendingDoubleTap() {
        lastTapMs = 0
        lastTapOrigLayout = nil
    }

    @discardableResult
    public mutating func reset() -> String? {
        let revert = (isPressed && holdSwitched) ? origLayout : nil
        isPressed = false
        nativeCapsPassthrough = false
        holdSwitched = false
        usedWhileHeld = false
        bufferResetForHold = false
        origLayout = nil
        targetLayout = nil
        pressTimeMs = 0
        lastTapMs = 0
        lastTapOrigLayout = nil
        return revert
    }
}
