import Foundation
import AppKit
import CoreGraphics
import os

/// Receiver side: while active, swallows every keyboard / mouse / trackpad event on this Mac
/// (incl. gestures and system shortcuts like ⌘-Tab) and hands the raw serialized CGEvent over
/// for forwarding. ⌃⌥⌘D and ⌃⌥⌘P are never forwarded – they switch modes / picture-in-picture.
/// The volume keys stay on this Mac while `volumeKeysStayHere` is set (MacBook sound plays here),
/// the brightness keys while `brightnessKeysStayHere` is set and the MacBook's pointer is on this screen.
final class InputCapture {
    /// Called on the tap thread with CGEventCreateData() bytes.
    var onEvent: ((Data) -> Void)?
    /// Called on the tap thread when ⌃⌥⌘D is pressed.
    var onHotkey: (() -> Void)?
    /// Called on the tap thread when ⌃⌥⌘P is pressed (picture-in-picture on / off).
    var onPiPHotkey: (() -> Void)?
    /// Called on the tap thread for every pointer move or drag with this Mac's pointer position and
    /// the event's delta; returns the delta to forward.
    var pointerMotion: ((CGPoint, CGVector) -> CGVector)?

    private var tapThread: EventTapThread?
    /// Key code of a hotkey whose key-up is still to be swallowed.
    private var swallowHotkeyUp: Int64?
    /// Brightness keys held down, by where their key-down went (tap thread). Repeats and the key-up
    /// follow the key-down, so a key is never split across both Macs while the pointer moves.
    private var brightnessHeldHere = Set<Int>()
    private var brightnessHeldThere = Set<Int>()
    /// Recently forwarded pointer motion (event timestamp, delta), written on the tap thread.
    private struct Motion { var time: UInt64; var received: UInt64; var dx: Double; var dy: Double }

    struct Carry {
        var motion = CGVector.zero
        var events = 0
        /// How long ago the event that pushed the pointer out passed through here (nil = not found).
        var exitAgeMs: Double?
    }
    private let recentMotion = OSAllocatedUnfairLock(initialState: [Motion]())
    private let volumeHereBox = OSAllocatedUnfairLock(initialState: false)
    private struct BrightnessState { var enabled = false; var pointerHere = false }
    private let brightnessBox = OSAllocatedUnfairLock(initialState: BrightnessState())

    /// Volume up / down / mute act on this Mac instead of being forwarded (any thread).
    var volumeKeysStayHere: Bool {
        get { volumeHereBox.withLock { $0 } }
        set { volumeHereBox.withLock { $0 = newValue } }
    }

    /// Display mode: brightness up / down act on this Mac's screen while the MacBook's pointer is on
    /// it (`pointerOnThisScreen`), like macOS does for the display under the pointer (any thread).
    var brightnessKeysStayHere: Bool {
        get { brightnessBox.withLock { $0.enabled } }
        set { brightnessBox.withLock { $0.enabled = newValue } }
    }

    /// The MacBook reports its pointer on the extra display shown here (any thread).
    var pointerOnThisScreen: Bool {
        get { brightnessBox.withLock { $0.pointerHere } }
        set { brightnessBox.withLock { $0.pointerHere = newValue } }
    }

    var isInstalled: Bool { tapThread?.isInstalled ?? false }

    /// Installs the (initially disabled) tap. Needs the Accessibility permission.
    @discardableResult
    func install() -> Bool {
        if isInstalled { return true }
        let thread = EventTapThread { [weak self] _, type, event in
            guard let self else { return Unmanaged.passUnretained(event) }
            return self.handle(type: type.rawValue, event: event)
        }
        // HID level = before WindowServer hotkeys, Dock gestures and Universal Control see the event.
        if thread.install(location: .cghidEventTap, options: .defaultTap, types: EventTypes.allInput, enabled: false)
            || thread.install(location: .cgSessionEventTap, options: .defaultTap, types: EventTypes.allInput, enabled: false) {
            tapThread = thread
            return true
        }
        return false
    }

    func setActive(_ active: Bool) {
        swallowHotkeyUp = nil
        brightnessHeldHere.removeAll()
        brightnessHeldThere.removeAll()
        if active { recentMotion.withLock { $0.removeAll(keepingCapacity: true) } }
        tapThread?.setEnabled(active)
    }

    /// Pointer motion forwarded after the event with timestamp `time` (any thread). Used when the
    /// pointer comes back from the MacBook: these moves were still underway and are replayed here.
    func motion(after time: UInt64) -> Carry {
        let now = hostTimeNs()
        return recentMotion.withLock { list in
            var carry = Carry()
            for m in list {
                if m.time > time {
                    carry.motion.dx += m.dx
                    carry.motion.dy += m.dy
                    carry.events += 1
                } else if m.time == time {
                    carry.exitAgeMs = Double(now &- m.received) / 1e6
                }
            }
            return carry
        }
    }

    /// Whether a brightness key event acts on this Mac: a key-down while enabled and the pointer is
    /// here, repeats and the key-up wherever the key-down went.
    private func brightnessStaysHere(_ press: BrightnessKey.Press) -> Bool {
        if press.down {
            if brightnessHeldThere.contains(press.key) { return false }
            if brightnessHeldHere.contains(press.key) || brightnessBox.withLock({ $0.enabled && $0.pointerHere }) {
                brightnessHeldHere.insert(press.key)
                return true
            }
            brightnessHeldThere.insert(press.key)
            return false
        }
        brightnessHeldThere.remove(press.key)
        return brightnessHeldHere.remove(press.key) != nil
    }

    private func handle(type: UInt32, event: CGEvent) -> Unmanaged<CGEvent>? {
        if type == EventTypes.keyDown, GlobalHotKey.matches(event) || GlobalHotKey.matchesPiP(event) {
            let keyCode = event.getIntegerValueField(.keyboardEventKeycode)
            swallowHotkeyUp = keyCode
            if event.getIntegerValueField(.keyboardEventAutorepeat) == 0, GlobalHotKey.claim(UInt32(keyCode)) {
                keyCode == Int64(GlobalHotKey.pipKeyCode) ? onPiPHotkey?() : onHotkey?()
            }
            return nil
        }
        if volumeHereBox.withLock({ $0 }), VolumeKey.matches(type: type, event: event) {
            return Unmanaged.passUnretained(event)   // this Mac's own volume (with its on-screen display)
        }
        if let press = BrightnessKey.press(type: type, event: event), brightnessStaysHere(press) {
            return Unmanaged.passUnretained(event)   // this Mac's own screen brightness
        }
        if type == EventTypes.keyUp, let swallow = swallowHotkeyUp,
           event.getIntegerValueField(.keyboardEventKeycode) == swallow {
            swallowHotkeyUp = nil
            return nil
        }
        if type == EventTypes.mouseMoved {
            let m = Motion(time: event.timestamp, received: hostTimeNs(),
                           dx: event.getDoubleValueField(.mouseEventDeltaX),
                           dy: event.getDoubleValueField(.mouseEventDeltaY))
            recentMotion.withLock { list in
                if list.count >= 256 { list.removeFirst(128) }
                list.append(m)
            }
        }
        if type == EventTypes.mouseMoved || type == EventTypes.leftDragged
            || type == EventTypes.rightDragged || type == EventTypes.otherDragged {
            if let pointerMotion {
                let raw = CGVector(dx: event.getDoubleValueField(.mouseEventDeltaX),
                                   dy: event.getDoubleValueField(.mouseEventDeltaY))
                let move = pointerMotion(event.location, raw)
                if move != raw {   // whole points: the event keeps no fraction
                    event.setIntegerValueField(.mouseEventDeltaX, value: Int64(move.dx.rounded()))
                    event.setIntegerValueField(.mouseEventDeltaY, value: Int64(move.dy.rounded()))
                }
            }
        }
        if let data = event.data {
            onEvent?(data as Data)
        }
        return nil   // swallow: this Mac must not react while it acts as a display
    }
}

/// The volume keys (also with ⇧⌥ for fine steps): a system-defined event of subtype 8 (aux control
/// button, key in the upper 16 bits of data1) on Apple keyboards; some keyboards send key codes instead.
enum VolumeKey {
    static let systemDefined: UInt32 = 14
    /// NX_KEYTYPE_SOUND_UP, NX_KEYTYPE_SOUND_DOWN, NX_KEYTYPE_MUTE (IOKit ev_keymap.h).
    static let auxKeys: Set<Int> = [0, 1, 7]
    /// kVK_VolumeUp, kVK_VolumeDown, kVK_Mute.
    static let keyCodes: Set<Int64> = [0x48, 0x49, 0x4A]

    static func matches(type: UInt32, event: CGEvent) -> Bool {
        AuxKey.matches(type: type, event: event, auxKeys: auxKeys, keyCodes: keyCodes)
    }
}

/// The display brightness keys, sent the same ways as the volume keys.
enum BrightnessKey {
    /// NX_KEYTYPE_BRIGHTNESS_UP, NX_KEYTYPE_BRIGHTNESS_DOWN (IOKit ev_keymap.h).
    static let auxKeys: Set<Int> = [2, 3]
    /// Brightness up / down as key codes (Apple keyboards on some Macs).
    static let keyCodes: Set<Int64> = [0x90, 0x91]

    static func matches(type: UInt32, event: CGEvent) -> Bool {
        AuxKey.matches(type: type, event: event, auxKeys: auxKeys, keyCodes: keyCodes)
    }

    /// Which key (aux keys as 1000 + key) and whether it went down (also a repeat) or up.
    struct Press { var key: Int; var down: Bool }

    static func press(type: UInt32, event: CGEvent) -> Press? {
        switch type {
        case EventTypes.keyDown, EventTypes.keyUp:
            let code = event.getIntegerValueField(.keyboardEventKeycode)
            return keyCodes.contains(code) ? Press(key: Int(code), down: type == EventTypes.keyDown) : nil
        case VolumeKey.systemDefined:
            guard let data1 = AuxKey.data1(event) else { return nil }
            let key = (data1 >> 16) & 0xFFFF
            guard auxKeys.contains(key) else { return nil }
            return Press(key: 1000 + key, down: (data1 >> 8) & 0xFF != 0xB)   // 0xA down, 0xB up
        default:
            return nil
        }
    }
}

private enum AuxKey {
    static func matches(type: UInt32, event: CGEvent, auxKeys: Set<Int>, keyCodes: Set<Int64>) -> Bool {
        switch type {
        case EventTypes.keyDown, EventTypes.keyUp:
            return keyCodes.contains(event.getIntegerValueField(.keyboardEventKeycode))
        case VolumeKey.systemDefined:
            guard let data1 = data1(event) else { return false }
            return auxKeys.contains((data1 >> 16) & 0xFFFF)
        default:
            return false
        }
    }

    /// data1 of a system-defined event of subtype 8 (aux control button), read straight from the
    /// CGEvent. Not through NSEvent(cgEvent:): that runs HIToolbox's Caps Lock handling, which must
    /// run on the main thread and traps on the event tap's thread (crash on pressing Caps Lock).
    static func data1(_ event: CGEvent) -> Int? {
        guard event.getIntegerValueField(subtypeField) == 8 else { return nil }
        return Int(event.getIntegerValueField(data1Field))
    }
    /// The event record's subtype and data1 (undocumented CGEventField numbers, as NSEvent reads them).
    private static let subtypeField = CGEventField(rawValue: 99)!
    private static let data1Field = CGEventField(rawValue: 149)!
}
