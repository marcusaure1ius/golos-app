import AppKit
import CoreGraphics
import IOKit.hidsystem
import Foundation

enum HotkeyEvent: Equatable {
    case pttPressed
    case pttReleased
    case pttCancelled
    case toggleTriggered
}

/// Чистая логика распознавания паттернов на правом ⌥.
/// `tick(timeMs:)` вызывается из main loop / периодического таймера, чтобы
/// детектор мог триггерить hold-событие, когда клавиша держится > threshold.
struct HotkeyPatternDetector {
    let holdThresholdMs: Int
    let doubleTapWindowMs: Int
    var emit: (HotkeyEvent) -> Void

    private var keyDownAt: Int? = nil
    private var holdEmitted: Bool = false
    private var lastTapEndAt: Int? = nil
    // Only compare the system key-down count. We never inspect characters,
    // register a key-down monitor or need to know which other key was pressed.
    private var lastKeyCount: UInt32?
    var isHolding: Bool { keyDownAt != nil }

    init(holdThresholdMs: Int, doubleTapWindowMs: Int, emit: @escaping (HotkeyEvent) -> Void) {
        self.holdThresholdMs = holdThresholdMs
        self.doubleTapWindowMs = doubleTapWindowMs
        self.emit = emit
    }

    mutating func onKeyDown(timeMs: Int, keyCount: UInt32 = 0) {
        guard keyDownAt == nil else { return }
        if lastKeyCount != keyCount { lastTapEndAt = nil }
        lastKeyCount = keyCount
        keyDownAt = timeMs
        holdEmitted = false
    }

    mutating func reset() {
        keyDownAt = nil
        holdEmitted = false
        lastTapEndAt = nil
        lastKeyCount = nil
    }

    mutating func interrupt() {
        if holdEmitted { emit(.pttCancelled) }
        reset()
    }

    mutating func onKeyUp(timeMs: Int, keyCount: UInt32 = 0) {
        guard let down = keyDownAt else { return }
        guard keyCount == lastKeyCount else { interrupt(); return }
        let duration = timeMs - down

        if holdEmitted {
            emit(.pttReleased)
            holdEmitted = false
            lastTapEndAt = nil
        } else if duration < holdThresholdMs {
            // Короткий tap — может быть второй из double-tap.
            if let lastEnd = lastTapEndAt, down - lastEnd <= doubleTapWindowMs {
                emit(.toggleTriggered)
                lastTapEndAt = nil
            } else {
                lastTapEndAt = timeMs
            }
        } else {
            // Долгое нажатие, но hold ещё не emit'нулся — это значит tick не успел.
            // Эмулируем PTT-сессию.
            emit(.pttPressed)
            emit(.pttReleased)
            lastTapEndAt = nil
        }
        keyDownAt = nil
    }

    mutating func tick(timeMs: Int, keyCount: UInt32 = 0) {
        guard let down = keyDownAt else { return }
        guard keyCount == lastKeyCount else { interrupt(); return }
        guard !holdEmitted else { return }
        if timeMs - down >= holdThresholdMs {
            holdEmitted = true
            emit(.pttPressed)
        }
    }
}

/// Менеджер глобальных хоткеев на основе CGEventTap.
/// Слушает Right Option (kVK_RightOption = 0x3D) по умолчанию, не трогает левый.
@MainActor
final class HotkeyManager {
    fileprivate nonisolated(unsafe) var eventTap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    private var ticker: Timer?
    private var generation = UUID()
    private var paused = false
    private var detector: HotkeyPatternDetector
    private let onEvent: (HotkeyEvent) -> Void
    private(set) var boundKeycode: Int64

    init(holdThresholdMs: Int = 200, doubleTapWindowMs: Int = 300,
         boundKeycode: Int64 = 0x3D,
         onEvent: @escaping (HotkeyEvent) -> Void) {
        self.boundKeycode = boundKeycode
        self.onEvent = onEvent
        self.detector = HotkeyPatternDetector(
            holdThresholdMs: holdThresholdMs,
            doubleTapWindowMs: doubleTapWindowMs,
            emit: { _ in }
        )
        self.detector.emit = { [weak self] e in
            guard let self else { return }
            let current = self.generation
            DispatchQueue.main.async { [weak self] in
                guard let self, self.generation == current, !self.paused else { return }
                self.onEvent(e)
            }
        }
    }

    func updateBinding(keycode: Int64, holdMs: Int, doubleTapMs: Int) {
        guard Self.modifierFlag(forKeycode: keycode) != nil else { return }
        generation = UUID()
        boundKeycode = keycode
        detector = HotkeyPatternDetector(holdThresholdMs: holdMs, doubleTapWindowMs: doubleTapMs, emit: detector.emit)
    }

    func pause(_ value: Bool) {
        guard value != paused else { return }
        paused = value
        generation = UUID()
        detector.reset()
    }

    func stop() {
        generation = UUID()
        detector.reset()
        ticker?.invalidate()
        ticker = nil
        if let src = runLoopSource { CFRunLoopRemoveSource(CFRunLoopGetMain(), src, .commonModes) }
        if let tap = eventTap {
            CGEvent.tapEnable(tap: tap, enable: false)
            CFMachPortInvalidate(tap)
        }
        eventTap = nil
        runLoopSource = nil
        paused = false
    }

    deinit {
        ticker?.invalidate()
        if let src = runLoopSource { CFRunLoopRemoveSource(CFRunLoopGetMain(), src, .commonModes) }
        if let tap = eventTap { CFMachPortInvalidate(tap) }
    }

    /// Запуск перехвата. Требует Input Monitoring permission. Идемпотентно:
    /// если tap уже создан — no-op (можно безопасно ретраить после выдачи доступа).
    func start() throws {
        guard eventTap == nil else { return }
        Log.hotkeys.info("perms — mic: \(String(describing: Permissions.microphoneStatus().rawValue), privacy: .public), ax: \(Permissions.accessibilityGranted(), privacy: .public), input: \(Permissions.inputMonitoringGranted(), privacy: .public)")
        let mask: CGEventMask = 1 << CGEventType.flagsChanged.rawValue
        let info = Unmanaged.passUnretained(self).toOpaque()
        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .listenOnly,
            eventsOfInterest: mask,
            callback: hotkeyCallback,
            userInfo: info
        ) else {
            throw NSError(domain: "HotkeyManager", code: -1,
                          userInfo: [NSLocalizedDescriptionKey: "CGEvent.tapCreate failed"])
        }
        let src = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), src, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        self.eventTap = tap
        self.runLoopSource = src

        // Тикер каждые 30ms — чтобы hold ловился вовремя.
        ticker = Timer.scheduledTimer(withTimeInterval: 0.03, repeats: true) { [weak self] _ in
            guard let self else { return }
            Task { @MainActor in
                guard self.eventTap != nil, !self.paused, self.detector.isHolding else { return }
                self.detector.tick(timeMs: Self.nowMs(), keyCount: Self.keyCount())
            }
        }
        Log.hotkeys.info("HotkeyManager started")
    }

    nonisolated static func keyCount() -> UInt32 {
        CGEventSource.counterForEventType(.combinedSessionState, eventType: .keyDown)
    }

    fileprivate func interrupt() {
        detector.interrupt()
    }

    static func isSolo(_ keycode: Int64, flags: CGEventFlags) -> Bool {
        guard let expected = modifierFlag(forKeycode: keycode) else { return false }
        let mask: CGEventFlags = [.maskAlternate, .maskCommand, .maskShift, .maskControl, .maskSecondaryFn]
        return flags.intersection(mask) == expected && pressed(keycode, flags: flags, allowTwin: false)
    }

    fileprivate func handleFlagsChanged(rawKeycode: Int64, flags: CGEventFlags, count: UInt32, at time: Int) {
        guard eventTap != nil, !paused else { return }
        guard rawKeycode == boundKeycode else { return interrupt() }
        if Self.pressed(rawKeycode, flags: flags) {
            guard Self.isSolo(rawKeycode, flags: flags) else { return interrupt() }
            detector.onKeyDown(timeMs: time, keyCount: count)
        } else {
            detector.onKeyUp(timeMs: time, keyCount: count)
        }
    }

    nonisolated static func nowMs() -> Int { Int(ProcessInfo.processInfo.systemUptime * 1000) }

    /// Generic flags stay set when the opposite key is held. Prefer the side
    /// bits from the event when present, with a fallback for virtual keyboards.
    static func pressed(_ key: Int64, flags: CGEventFlags, allowTwin: Bool = true) -> Bool {
        guard let generic = modifierFlag(forKeycode: key), flags.contains(generic) else { return false }
        let pair: (left: Int, right: Int, isLeft: Bool)
        switch key {
        case 0x3D, 0x3A: pair = (Int(NX_DEVICELALTKEYMASK), Int(NX_DEVICERALTKEYMASK), key == 0x3A)
        case 0x3C, 0x38: pair = (Int(NX_DEVICELSHIFTKEYMASK), Int(NX_DEVICERSHIFTKEYMASK), key == 0x38)
        case 0x3E, 0x3B: pair = (Int(NX_DEVICELCTLKEYMASK), Int(NX_DEVICERCTLKEYMASK), key == 0x3B)
        case 0x36, 0x37: pair = (Int(NX_DEVICELCMDKEYMASK), Int(NX_DEVICERCMDKEYMASK), key == 0x37)
        default: return false
        }
        let pressed = flags.rawValue & UInt64(pair.left | pair.right)
        if !allowTwin && pressed == UInt64(pair.left | pair.right) { return false }
        return pressed == 0 || pressed & UInt64(pair.isLeft ? pair.left : pair.right) != 0
    }

    /// Maps a modifier keycode to its corresponding CGEventFlags mask.
    static func modifierFlag(forKeycode kc: Int64) -> CGEventFlags? {
        switch kc {
        case 0x3D, 0x3A: return .maskAlternate
        case 0x3C, 0x38: return .maskShift
        case 0x3E, 0x3B: return .maskControl
        case 0x36, 0x37: return .maskCommand
        default: return nil
        }
    }
}

// CGEventTap callback — C function, можем хранить self через userInfo.
private let hotkeyCallback: CGEventTapCallBack = { _, type, event, refcon in
    guard let refcon = refcon else { return Unmanaged.passUnretained(event) }
    let manager = Unmanaged<HotkeyManager>.fromOpaque(refcon).takeUnretainedValue()
    if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
        DispatchQueue.main.async { manager.interrupt() }
        if let tap = manager.eventTap {
            CGEvent.tapEnable(tap: tap, enable: true)
            Log.hotkeys.warning("event tap re-enabled after disable type=\(String(describing: type), privacy: .public)")
        }
        return nil
    }
    guard type == .flagsChanged else { return Unmanaged.passUnretained(event) }
    let keycode = event.getIntegerValueField(.keyboardEventKeycode)
    // Для flagsChanged: модификатор «нажат», если соответствующий flag установлен.
    // Захватываем flags до dispatch, так как CGEventFlags — value type.
    let flags = event.flags
    let count = HotkeyManager.keyCount()
    let time = HotkeyManager.nowMs()
    DispatchQueue.main.async {
        manager.handleFlagsChanged(rawKeycode: keycode, flags: flags, count: count, at: time)
    }
    return Unmanaged.passUnretained(event)
}
