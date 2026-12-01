import AppKit
import CoreGraphics
import os

/// Display mode with "draw pointer locally": this Mac's own pointer stands in for the MacBook's.
///
/// It moves with the mouse right away (the system's hardware pointer, no network round trip, no
/// Core Animation transaction, no compositing) and wears the MacBook's pointer image. Every move is
/// still forwarded; the MacBook stays in charge of where its pointer really is. Its reports only
/// correct this pointer when the two disagree while the mouse here rests – the MacBook clamped,
/// moved its pointer itself, or someone uses its trackpad – and put it back where the MacBook's
/// pointer re-enters the extra display. While that pointer is on the MacBook's own screen, the
/// pointer here is invisible.
///
/// With nothing drawn above the video, the stream window stays a single opaque Metal layer, which
/// macOS may show directly instead of compositing it (a whole refresh less).
final class HardwarePointer {
    /// Main thread: the stream window shows this cursor (cursor rects).
    var onCursor: ((NSCursor) -> Void)?

    private struct State {
        var active = false
        var screen = CGRect.zero          // stream screen, global display coordinates (top-left origin)
        var contentPoints = CGSize(width: 16, height: 10)
        var topInset: CGFloat = 0
        var visible = false               // the MacBook's pointer is on the extra display
        var target: CGPoint?              // where it is, mapped to this screen
        var lastLocalMotionNs: UInt64 = 0
        var lastLocal: CGPoint?           // this Mac's pointer at the last forwarded move
        var carry = CGVector.zero         // fraction not forwarded yet (event deltas are whole points)
        var image: CGImage?
        var sizePoints = CGSize.zero
        var hotspot = CGPoint.zero
        var corrections = 0
        var warp: Warp?                   // last correction, until the first event after it
    }
    private struct Warp { var from: CGPoint; var to: CGPoint; var ns: UInt64 }
    private let state = OSAllocatedUnfairLock(uncheckedState: State())
    private var timer: DispatchSourceTimer?
    private let queue = DispatchQueue(label: "duodisplay.pointer", qos: .userInteractive)

    /// After this long without a local move the MacBook's position wins.
    static let restNs: UInt64 = 80_000_000
    /// Differences below this are rounding (an event carries whole points only).
    static let tolerance: CGFloat = 1.5
    /// Events this soon after a warp may still carry the position from before it.
    static let staleNs: UInt64 = 20_000_000

    /// Off with `defaults write <bundle id> receiver.layerPointer -bool YES` (or DD_LAYER_POINTER=1):
    /// then the MacBook's pointer is drawn as a layer above the video, as before.
    static var enabled: Bool {
        !UserDefaults.standard.bool(forKey: "receiver.layerPointer")
            && ProcessInfo.processInfo.environment["DD_LAYER_POINTER"] == nil
    }

    var isActive: Bool { state.withLockUnchecked { $0.active } }
    var corrections: Int { state.withLockUnchecked { $0.corrections } }

    /// Main thread. `screen` in global display coordinates (CGDisplayBounds).
    func begin(screen: CGRect, contentPoints: CGSize, topInset: CGFloat) {
        let wasActive = state.withLockUnchecked { s -> Bool in
            let was = s.active
            s.active = true
            s.screen = screen
            s.contentPoints = contentPoints
            s.topInset = topInset
            if !was { s.visible = false; s.target = nil; s.lastLocal = nil; s.warp = nil }
            return was
        }
        applyCursor()
        guard !wasActive else { return }
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + .milliseconds(50), repeating: .milliseconds(50))
        timer.setEventHandler { [weak self] in self?.settle() }
        timer.resume()
        self.timer = timer
    }

    /// Main thread.
    func end() {
        timer?.cancel()
        timer = nil
        state.withLockUnchecked { $0.active = false; $0.visible = false; $0.target = nil; $0.warp = nil }
        NSCursor.arrow.set()
    }

    /// Main thread: shows the current cursor again (NSCursor.set() only takes while DuoDisplay is active).
    func refresh() {
        applyCursor()
    }

    /// Any thread.
    func setImage(_ image: CGImage, sizePoints: CGSize, hotspot: CGPoint) {
        state.withLockUnchecked {
            $0.image = image
            $0.sizePoints = sizePoints
            $0.hotspot = hotspot
        }
        DispatchQueue.main.async { [self] in applyCursor() }
    }

    /// Tap thread: the mouse here moved to `location`; returns the move to forward to the MacBook.
    ///
    /// The event's own delta is the mouse's motion before this Mac's pointer acceleration, so the
    /// MacBook's pointer would cover less ground than the one shown here and every stop would
    /// snap back. Forwarded instead: how far the pointer here really moved (in the MacBook's
    /// points). Where it is stopped by this screen's edge, or while the MacBook's pointer is on its
    /// own screen, the raw delta goes on, so the MacBook's pointer can still leave the extra display.
    func forwardedMove(at location: CGPoint, raw: CGVector) -> CGVector {
        let (move, fix) = state.withLockUnchecked { s -> (CGVector, CGPoint?) in
            guard s.active else { return (raw, nil) }
            let now = hostTimeNs()
            s.lastLocalMotionNs = now
            // A second screen on this Mac: the MacBook's pointer cannot follow there.
            let here = s.screen.contains(location) ? location : Self.clamp(location, to: s.screen)
            // Events already underway when this pointer was warped still carry the position from
            // before: their motion goes on as it came, the warp target stays the base (no jump there
            // and back, no clamp warp undoing the correction).
            if let warp = s.warp {
                if now &- warp.ns < Self.staleNs,
                   Self.distanceSquared(here, warp.from) < Self.distanceSquared(here, warp.to) {
                    return (raw, nil)
                }
                s.warp = nil
            }
            let fix = here == location ? nil : here
            defer { s.lastLocal = here }
            guard s.visible, let last = s.lastLocal else { s.carry = .zero; return (raw, fix) }
            let fit = Self.fit(s)
            var exact = CGVector(dx: (here.x - last.x) / fit + s.carry.dx, dy: (here.y - last.y) / fit + s.carry.dy)
            let atLeft = here.x <= s.screen.minX, atRight = here.x >= s.screen.maxX - 1
            let atTop = here.y <= s.screen.minY, atBottom = here.y >= s.screen.maxY - 1
            if (atLeft && raw.dx < 0) || (atRight && raw.dx > 0) { exact.dx = raw.dx }
            if (atTop && raw.dy < 0) || (atBottom && raw.dy > 0) { exact.dy = raw.dy }
            let move = CGVector(dx: exact.dx.rounded(), dy: exact.dy.rounded())
            s.carry = CGVector(dx: exact.dx - move.dx, dy: exact.dy - move.dy)
            return (move, fix)
        }
        if let fix { PointerWarp.move(to: fix) }
        return move
    }

    /// Control queue: the MacBook's pointer position (its display's points, top-left origin).
    func report(x: CGFloat, y: CGFloat, visible: Bool) {
        let (target, appeared, visibilityChanged, resting) = state.withLockUnchecked { s -> (CGPoint?, Bool, Bool, Bool) in
            guard s.active else { return (nil, false, false, false) }
            let appeared = visible && !s.visible
            let changed = visible != s.visible
            s.visible = visible
            s.target = visible ? Self.map(x: x, y: y, state: s) : nil
            // The time is taken under the lock: a move noted by the tap thread just before must not
            // be newer than `now` (the difference would wrap around and count as resting).
            return (s.target, appeared, changed, hostTimeNs() &- s.lastLocalMotionNs > Self.restNs)
        }
        // Back on the extra display: start exactly where the MacBook's pointer came in.
        // Otherwise only correct while the mouse here rests (never fight a moving hand).
        if let target, appeared || resting { correct(to: target, counted: !appeared) }
        if visibilityChanged { DispatchQueue.main.async { [self] in applyCursor() } }
    }

    /// Timer: the last report arrived while the hand was still moving – once it rests, the
    /// MacBook's position wins.
    private func settle() {
        let target = state.withLockUnchecked { s -> CGPoint? in
            guard s.active, s.visible, hostTimeNs() &- s.lastLocalMotionNs > Self.restNs else { return nil }
            return s.target
        }
        if let target { correct(to: target, counted: true) }
    }

    /// Moves the pointer here to `target` if it is noticeably elsewhere.
    private func correct(to target: CGPoint, counted: Bool) {
        // Where the pointer here is: the last move's position. `CGEvent(source: nil).location` would
        // not do – it only follows events that are delivered, and all of them are swallowed here.
        let here = state.withLockUnchecked { s -> CGPoint? in
            // Checked again: end() (Normal Use) or a report may have come in since the caller looked.
            guard s.active, s.visible else { return nil }
            if let here = s.lastLocal, abs(here.x - target.x) <= Self.tolerance, abs(here.y - target.y) <= Self.tolerance {
                return nil
            }
            if counted { s.corrections += 1 }
            let here = s.lastLocal ?? target
            s.lastLocal = target   // the warp is no move of the hand: never forward it
            s.carry = .zero
            s.warp = Warp(from: here, to: target, ns: hostTimeNs())
            return here
        }
        guard let here else { return }
        if counted {
            ddLog.notice("Pointer corrected by (\(target.x - here.x, format: .fixed(precision: 1)), \(target.y - here.y, format: .fixed(precision: 1))) pt")
        }
        PointerWarp.move(to: target)
    }

    /// Main thread.
    private func applyCursor() {
        let s = state.withLockUnchecked { $0 }
        guard s.active else { return }
        let cursor: NSCursor
        if s.visible, let image = s.image, s.sizePoints.width > 0 {
            let fit = Self.fit(s)
            let size = CGSize(width: s.sizePoints.width * fit, height: s.sizePoints.height * fit)
            cursor = NSCursor(image: NSImage(cgImage: image, size: size),
                              hotSpot: CGPoint(x: s.hotspot.x * fit, y: s.hotspot.y * fit))
        } else if s.visible {
            cursor = .arrow
        } else {
            cursor = Self.invisible
        }
        onCursor?(cursor)
    }

    private static let invisible: NSCursor = {
        let image = NSImage(size: CGSize(width: 2, height: 2), flipped: false) { _ in true }   // draws nothing
        return NSCursor(image: image, hotSpot: .zero)
    }()

    // MARK: Geometry (same aspect-fit as the video)

    private static func fit(_ s: State) -> CGFloat {
        let area = CGSize(width: s.screen.width, height: s.screen.height - s.topInset)
        guard s.contentPoints.width > 0, s.contentPoints.height > 0 else { return 1 }
        let fit = min(area.width / s.contentPoints.width, area.height / s.contentPoints.height)
        // Empty screen bounds (display gone): moves are divided by this, and NaN would trap later.
        return fit.isFinite && fit > 0 ? fit : 1
    }

    private static func distanceSquared(_ a: CGPoint, _ b: CGPoint) -> CGFloat {
        (a.x - b.x) * (a.x - b.x) + (a.y - b.y) * (a.y - b.y)
    }

    /// Streamed-display points (top-left origin) → global display coordinates of this screen.
    private static func map(x: CGFloat, y: CGFloat, state s: State) -> CGPoint {
        let fit = fit(s)
        let areaHeight = s.screen.height - s.topInset
        let videoX = (s.screen.width - s.contentPoints.width * fit) / 2
        let videoTop = s.topInset + (areaHeight - s.contentPoints.height * fit) / 2
        return clamp(CGPoint(x: s.screen.minX + videoX + x * fit, y: s.screen.minY + videoTop + y * fit), to: s.screen)
    }

    private static func clamp(_ p: CGPoint, to r: CGRect) -> CGPoint {
        CGPoint(x: min(max(p.x, r.minX), r.maxX - 1), y: min(max(p.y, r.minY), r.maxY - 1))
    }

    /// Test hook: active with the MacBook's pointer on the extra display, without timer or warps.
    func primeForTest(screen: CGRect, at location: CGPoint) {
        state.withLockUnchecked {
            $0.active = true
            $0.visible = true
            $0.screen = screen
            $0.contentPoints = screen.size
            $0.lastLocal = location
        }
    }

    /// Test hook.
    static func mapForTest(x: CGFloat, y: CGFloat, screen: CGRect, contentPoints: CGSize, topInset: CGFloat) -> CGPoint {
        var s = State()
        s.screen = screen
        s.contentPoints = contentPoints
        s.topInset = topInset
        return map(x: x, y: y, state: s)
    }
}
