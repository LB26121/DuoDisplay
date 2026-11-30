import Foundation
import AppKit
import Carbon.HIToolbox
import ApplicationServices
import os

// MARK: - Permissions

enum Permissions {
    /// Needed to read (receiver) and inject (sender) keyboard / trackpad events.
    static var accessibilityGranted: Bool { AXIsProcessTrusted() }

    static func requestAccessibility() {
        let options = ["AXTrustedCheckOptionPrompt": true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(options)
    }

    static func openAccessibilitySettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }
}

// MARK: - Global hotkeys ⌃⌥⌘D and ⌃⌥⌘P

/// Registers ⌃⌥⌘D (switch modes) and ⌃⌥⌘P (picture-in-picture of the MacBook) system-wide.
///
/// Two independent paths, so one failing does not silently kill the shortcut:
/// - Carbon `RegisterEventHotKey` (works in the background, no permission needed). It fails when
///   another app already owns the combo, and loses silently to system shortcuts.
/// - A listen-only session event tap (needs the Accessibility permission). It sees the keys before
///   hotkeys are dispatched, so it still works when another app or a system shortcut owns the combo.
/// Both report through `claim`, which lets one press through only once. While the receiver captures
/// all input, its own tap recognises the combos (`matches`, `matchesPiP`) and claims them as well.
final class GlobalHotKey: ObservableObject {
    static let keyCode = UInt32(kVK_ANSI_D)
    static let label = "⌃⌥⌘D"
    static let pipKeyCode = UInt32(kVK_ANSI_P)
    static let pipLabel = "⌃⌥⌘P"
    private static let carbonModifiers = UInt32(cmdKey | optionKey | controlKey)
    private static let relevantFlags: CGEventFlags = [.maskCommand, .maskAlternate, .maskControl, .maskShift]
    private static let requiredFlags: CGEventFlags = [.maskCommand, .maskAlternate, .maskControl]
    private static let signature = OSType(0x4455_4F44)  // 'DUOD'
    private static let switchID = UInt32(1)
    private static let pipID = UInt32(2)

    /// ⌃⌥⌘D
    var action: (() -> Void)?
    /// ⌃⌥⌘P
    var pipAction: (() -> Void)?

    /// Shortcuts (labels) the Carbon registration was refused for.
    @Published private(set) var carbonFailures: [String] = []
    /// The listen-only tap is running (the shortcuts work even if Carbon lost them).
    @Published private(set) var tapActive = false
    /// Last known state of the Accessibility permission (checked by the timer).
    @Published private(set) var accessibilityGranted = Permissions.accessibilityGranted

    /// The shortcut cannot be relied on: Carbon was refused and the tap is not running.
    var problem: String? {
        guard !carbonFailures.isEmpty, !tapActive else { return nil }
        let keys = carbonFailures.joined(separator: " and ")
        let verb = carbonFailures.count > 1 ? "are" : "is"
        let used = "\(keys) \(verb) already used by another app or a system shortcut."
        return accessibilityGranted
            ? "\(used) Free the shortcut in the other app, then restart DuoDisplay."
            : "\(used) Allow DuoDisplay under Accessibility so it works anyway, or free the shortcut in the other app."
    }

    private var hotKeyRefs: [EventHotKeyRef] = []
    private var handlerRef: EventHandlerRef?
    private var tapThread: EventTapThread?
    private var retryTimer: Timer?

    init() {
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        let installStatus = InstallEventHandler(GetApplicationEventTarget(), { _, event, userData in
            guard let userData else { return noErr }
            let me = Unmanaged<GlobalHotKey>.fromOpaque(userData).takeUnretainedValue()
            var id = EventHotKeyID()
            GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                              nil, MemoryLayout<EventHotKeyID>.size, nil, &id)
            me.fire(id: id.id, via: "carbon")
            return noErr
        }, 1, &spec, Unmanaged.passUnretained(self).toOpaque(), &handlerRef)
        if installStatus != noErr {
            ddLog.error("hotkey: InstallEventHandler failed (\(installStatus))")
        }

        var failures: [String] = []
        for (keyCode, id, label) in [(Self.keyCode, Self.switchID, Self.label),
                                     (Self.pipKeyCode, Self.pipID, Self.pipLabel)] {
            var ref: EventHotKeyRef?
            let status = RegisterEventHotKey(keyCode, Self.carbonModifiers,
                                             EventHotKeyID(signature: Self.signature, id: id),
                                             GetApplicationEventTarget(), 0, &ref)
            if status == noErr, let ref {
                hotKeyRefs.append(ref)
                ddLog.info("hotkey: \(label, privacy: .public) registered")
            } else {
                failures.append(label)
                ddLog.error("hotkey: \(label, privacy: .public) refused (\(status)), \(Int(status) == Int(eventHotKeyExistsErr) ? "already registered by another app" : "unknown reason", privacy: .public)")
            }
        }
        if installStatus != noErr { failures = [Self.label, Self.pipLabel] }
        carbonFailures = failures

        updateTap()
        // The Accessibility permission can be granted or revoked at any time.
        retryTimer = Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { [weak self] timer in
            guard let self else { timer.invalidate(); return }
            self.updateTap()
        }
    }

    deinit {
        retryTimer?.invalidate()
        tapThread?.uninstall()
        hotKeyRefs.forEach { UnregisterEventHotKey($0) }
        if let handlerRef { RemoveEventHandler(handlerRef) }
    }

    /// Installs the tap when the permission is there, drops it when the permission was revoked
    /// (macOS then stops delivering events to it). Main thread.
    private func updateTap() {
        let granted = Permissions.accessibilityGranted
        if granted != accessibilityGranted { accessibilityGranted = granted }
        if !granted, let tapThread {
            tapThread.uninstall()
            self.tapThread = nil
            tapActive = false
            ddLog.info("hotkey: listen-only tap removed, Accessibility revoked")
        }
        guard tapThread == nil, granted else { return }
        let thread = EventTapThread { [weak self] _, _, event in
            if event.getIntegerValueField(.keyboardEventAutorepeat) == 0 {
                if Self.matches(event) { self?.fire(id: Self.switchID, via: "tap") }
                else if Self.matchesPiP(event) { self?.fire(id: Self.pipID, via: "tap") }
            }
            return Unmanaged.passUnretained(event)
        }
        // Session level: after the receiver's HID tap, which swallows the combos while it captures
        // input (they would otherwise be seen twice), but before hotkeys are dispatched.
        guard thread.install(location: .cgSessionEventTap, options: .listenOnly,
                             types: [EventTypes.keyDown], enabled: true) else { return }
        tapThread = thread
        tapActive = true
        ddLog.info("hotkey: listen-only tap active")
    }

    /// Any thread.
    private func fire(id: UInt32, via path: String) {
        let keyCode = id == Self.pipID ? Self.pipKeyCode : Self.keyCode
        guard Self.claim(keyCode) else { return }
        ddLog.info("hotkey: \(id == Self.pipID ? Self.pipLabel : Self.label, privacy: .public) via \(path, privacy: .public)")
        DispatchQueue.main.async { [weak self] in
            id == Self.pipID ? self?.pipAction?() : self?.action?()
        }
    }

    /// Last accepted press per key code (host time in ns).
    private static let lastFired = OSAllocatedUnfairLock(initialState: [UInt32: UInt64]())

    /// One physical press can arrive on several paths (Carbon, the listen-only tap, the receiver's
    /// capture tap). Returns true for the first one only (any thread).
    static func claim(_ keyCode: UInt32) -> Bool {
        let now = hostTimeNs()
        return lastFired.withLock { last in
            if let previous = last[keyCode], now &- previous < 400_000_000 { return false }
            last[keyCode] = now
            return true
        }
    }

    /// ⌃⌥⌘D
    static func matches(_ event: CGEvent) -> Bool { matches(event, keyCode: keyCode) }

    /// ⌃⌥⌘P
    static func matchesPiP(_ event: CGEvent) -> Bool { matches(event, keyCode: pipKeyCode) }

    private static func matches(_ event: CGEvent, keyCode: UInt32) -> Bool {
        event.getIntegerValueField(.keyboardEventKeycode) == Int64(keyCode)
            && event.flags.intersection(relevantFlags) == requiredFlags
    }
}

// MARK: - Event tap on its own thread

/// Raw CGEvent types we care about (some are private gesture types without a Swift case).
enum EventTypes {
    static let leftMouseDown: UInt32 = 1
    static let rightMouseDown: UInt32 = 3
    static let otherMouseDown: UInt32 = 25
    static let mouseMoved: UInt32 = 5
    static let leftDragged: UInt32 = 6
    static let rightDragged: UInt32 = 7
    static let otherDragged: UInt32 = 27
    static let keyDown: UInt32 = 10
    static let keyUp: UInt32 = 11

    /// Everything a keyboard, mouse or trackpad can produce, incl. gestures (29 gesture,
    /// 30 dock swipe, 31 fluid touch, 18–20 rotate/begin/end, 32 smart zoom, 34 force touch).
    static let allInput: [UInt32] = [1, 2, 3, 4, 5, 6, 7, 10, 11, 12, 14, 18, 19, 20, 22, 23, 24,
                                     25, 26, 27, 29, 30, 31, 32, 33, 34, 37]
    static let pointerMotion: [UInt32] = [5, 6, 7, 27]

    static func mask(_ types: [UInt32]) -> CGEventMask {
        types.reduce(CGEventMask(0)) { $0 | (CGEventMask(1) << CGEventMask($1)) }
    }
}

/// Owns a CGEventTap serviced by a dedicated high-priority run loop thread, so the main
/// thread (UI) can never delay input.
final class EventTapThread {
    typealias Handler = (CGEventTapProxy, CGEventType, CGEvent) -> Unmanaged<CGEvent>?

    private let handler: Handler
    private var tap: CFMachPort?
    private var runLoop: CFRunLoop?
    private let wantEnabled = OSAllocatedUnfairLock(initialState: false)

    init(handler: @escaping Handler) { self.handler = handler }

    /// Returns false if macOS refused the tap (missing Accessibility permission).
    func install(location: CGEventTapLocation, options: CGEventTapOptions, types: [UInt32], enabled: Bool) -> Bool {
        guard tap == nil else { return true }
        let callback: CGEventTapCallBack = { proxy, type, event, refcon in
            let me = Unmanaged<EventTapThread>.fromOpaque(refcon!).takeUnretainedValue()
            if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
                if me.wantEnabled.withLock({ $0 }), let tap = me.tap { CGEvent.tapEnable(tap: tap, enable: true) }
                return Unmanaged.passUnretained(event)
            }
            return me.handler(proxy, type, event)
        }
        guard let tap = CGEvent.tapCreate(tap: location, place: .headInsertEventTap, options: options,
                                          eventsOfInterest: EventTypes.mask(types), callback: callback,
                                          userInfo: Unmanaged.passUnretained(self).toOpaque()) else { return false }
        self.tap = tap
        wantEnabled.withLock { $0 = enabled }
        CGEvent.tapEnable(tap: tap, enable: enabled)

        let ready = DispatchSemaphore(value: 0)
        let thread = Thread { [weak self] in
            let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
            CFRunLoopAddSource(CFRunLoopGetCurrent(), source, .commonModes)
            self?.runLoop = CFRunLoopGetCurrent()
            ready.signal()
            CFRunLoopRun()
        }
        thread.name = "duodisplay.eventtap"
        thread.qualityOfService = .userInteractive
        thread.start()
        ready.wait()
        return true
    }

    var isInstalled: Bool { tap != nil }

    func setEnabled(_ enabled: Bool) {
        wantEnabled.withLock { $0 = enabled }
        if let tap { CGEvent.tapEnable(tap: tap, enable: enabled) }
    }

    func uninstall() {
        guard let tap else { return }
        setEnabled(false)
        CFMachPortInvalidate(tap)
        if let runLoop { CFRunLoopStop(runLoop) }
        self.tap = nil
        runLoop = nil
    }
}
