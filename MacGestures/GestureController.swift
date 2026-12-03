import AppKit
import ApplicationServices
import CoreFoundation
import CoreGraphics
import Foundation
import os

private typealias MTDeviceRef = UnsafeMutableRawPointer
private typealias MTContactCallback = @convention(c) (Int32, UnsafeRawPointer?, Int32, Double, Int32) -> Int32

private struct MultitouchAPI: @unchecked Sendable {
    typealias CreateListFn = @convention(c) () -> Unmanaged<CFMutableArray>?
    typealias RegisterFn = @convention(c) (MTDeviceRef, MTContactCallback) -> Void
    typealias UnregisterFn = @convention(c) (MTDeviceRef, MTContactCallback) -> Void
    typealias StartFn = @convention(c) (MTDeviceRef, Int32) -> Void
    typealias StopFn = @convention(c) (MTDeviceRef) -> Void

    let createList: CreateListFn
    let register: RegisterFn
    let unregister: UnregisterFn
    let start: StartFn
    let stop: StopFn

    /// Keeps the loaded image alive while any function pointer is stored.
    private let handle: UnsafeMutableRawPointer

    static let shared: MultitouchAPI? = load()

    private static func load() -> MultitouchAPI? {
        let path = "/System/Library/PrivateFrameworks/MultitouchSupport.framework/MultitouchSupport"
        guard let handle = dlopen(path, RTLD_LAZY) else { return nil }
        var resolvedAllSymbols = false
        defer {
            if !resolvedAllSymbols { dlclose(handle) }
        }

        func symbol<T>(_ name: String, _ type: T.Type) -> T? {
            guard let address = dlsym(handle, name) else { return nil }
            return unsafeBitCast(address, to: type)
        }

        guard
            let createList = symbol("MTDeviceCreateList", CreateListFn.self),
            let register = symbol("MTRegisterContactFrameCallback", RegisterFn.self),
            let unregister = symbol("MTUnregisterContactFrameCallback", UnregisterFn.self),
            let start = symbol("MTDeviceStart", StartFn.self),
            let stop = symbol("MTDeviceStop", StopFn.self)
        else { return nil }

        resolvedAllSymbols = true
        return MultitouchAPI(
            createList: createList,
            register: register,
            unregister: unregister,
            start: start,
            stop: stop,
            handle: handle
        )
    }
}

/// Layout of the private 96-byte MTTouch frame.
/// - state at byte 20 (MTTouchState)
/// - normalized position at bytes 32/36
private enum MTLayout {
    static let stride = 96
    static let state = 20
    static let normalizedX = 32
    static let normalizedY = 36

    static func isFingerPresent(_ state: UInt32) -> Bool {
        (1...5).contains(state)
    }
}

/// Suppresses tap-generated left/right clicks while a 3- or 4-finger gesture
/// is in progress without swallowing mouse sequences used by three-finger drag.
private nonisolated enum ClickGate {
    private enum MouseButton: Hashable {
        case left
        case right
    }

    private struct State {
        var suppressedUntil: CFAbsoluteTime = 0
        var gestureInProgress = false
        var fingerCount = 0
        var passedThroughButtons: Set<MouseButton> = []
        var suppressedButtons: Set<MouseButton> = []
        // A three-finger left-down is replayed only if a drag event follows.
        var pendingLeftDragDown: CGEvent?
    }

    private static let lock = OSAllocatedUnfairLock(initialState: State())

    /// Holds suppression for the lifetime of an active gesture.
    static func extend(fingers: Int) {
        lock.withLock {
            $0.suppressedUntil = CFAbsoluteTimeGetCurrent() + 1.5
            $0.gestureInProgress = true
            $0.fingerCount = fingers
        }
    }

    /// Releases suppression shortly after lift-off, since the system click can
    /// arrive a frame or two after the final touch frame.
    static func finish(fingers: Int) {
        lock.withLock {
            $0.suppressedUntil = CFAbsoluteTimeGetCurrent() + 0.25
            $0.gestureInProgress = false
            $0.fingerCount = fingers
        }
    }

    static func shouldSuppress(_ type: CGEventType, event: CGEvent, proxy: CGEventTapProxy) -> Bool {
        let button: MouseButton
        switch type {
        case .leftMouseDown, .leftMouseDragged, .leftMouseUp:
            button = .left
        case .rightMouseDown, .rightMouseDragged, .rightMouseUp:
            button = .right
        default:
            return false
        }

        let (shouldSuppress, replayDown) = lock.withLock { state -> (Bool, CGEvent?) in
            let isActive = CFAbsoluteTimeGetCurrent() < state.suppressedUntil
            switch type {
            case .leftMouseDown, .rightMouseDown:
                guard isActive else {
                    state.passedThroughButtons.insert(button)
                    return (false, nil)
                }
                if state.gestureInProgress, state.fingerCount == 3, button == .left {
                    state.pendingLeftDragDown = event.copy()
                }
                state.suppressedButtons.insert(button)
                return (true, nil)
            case .leftMouseDragged, .rightMouseDragged:
                var replayDown: CGEvent?
                if button == .left, let pendingDown = state.pendingLeftDragDown {
                    replayDown = pendingDown
                    state.pendingLeftDragDown = nil
                    state.suppressedButtons.remove(button)
                    state.passedThroughButtons.insert(button)
                }
                return (state.suppressedButtons.contains(button), replayDown)
            case .leftMouseUp, .rightMouseUp:
                if state.passedThroughButtons.remove(button) != nil { return (false, nil) }
                if button == .left { state.pendingLeftDragDown = nil }
                if state.suppressedButtons.remove(button) != nil { return (true, nil) }
                return (isActive, nil)
            default:
                return (false, nil)
            }
        }

        if let replayDown { replayDown.tapPostEvent(proxy) }
        return shouldSuppress
    }
}

/// Suppresses the scroll events the system still sends for a 4-finger swipe
private nonisolated enum ScrollGate {
    private struct State {
        var suppressedUntil: CFAbsoluteTime = 0
        var momentumSuppressedUntil: CFAbsoluteTime = 0
    }

    private static let lock = OSAllocatedUnfairLock(initialState: State())

    /// Single check for the event tap, so each scroll event takes one lock.
    static func shouldSuppress(momentumPhase: Int64) -> Bool {
        let now = CFAbsoluteTimeGetCurrent()
        return lock.withLock { state in
            now < state.suppressedUntil
                || (now < state.momentumSuppressedUntil && momentumPhase != 0)
        }
    }

    /// Holds suppression for the lifetime of an active 4-finger gesture.
    static func extend() {
        lock.withLock { $0.suppressedUntil = CFAbsoluteTimeGetCurrent() + 0.3 }
    }

    /// Keeps eating inertia after lift-off so the page does not coast.
    static func finish() {
        let now = CFAbsoluteTimeGetCurrent()
        lock.withLock {
            $0.suppressedUntil = now + 0.15
            $0.momentumSuppressedUntil = now + 1.5
        }
    }
}

private enum GestureAction {
    case volumeUp
    case volumeDown
    case playPause
    case middleClick
}

private nonisolated enum GestureRecognizer {
    struct State: Sendable {
        var tracking = false
        var device: Int32 = -1
        // Latched peak finger count survives staggered lift-off frames.
        var maxFingers = 0
        var startDate: Double = 0
        var startX: Float = 0
        var startY: Float = 0
        var lastX: Float = 0
        var lastY: Float = 0
        var travelX: Float = 0
        var travelY: Float = 0
        var fired = false
    }

    private static nonisolated let state = OSAllocatedUnfairLock(initialState: State())

    // A swipe must be clearly vertical: horizontal system swipes do not change volume
    private static nonisolated let swipeThreshold: Float = 0.08
    private static nonisolated let swipeAxisRatio: Float = 2
    // Taps use net centroid displacement instead of accumulated path length:
    // per-frame sensor jitter must not reject an otherwise stationary tap.
    private static nonisolated let tapMovementLimit: Float = 0.12
    private static nonisolated let tapDurationLimit = 0.8
    private static nonisolated let gestureDurationLimit = 1.5
    private static nonisolated let settleMovement: Float = 0.03

    static nonisolated func consume(device: Int32, count: Int, x: Float, y: Float, timestamp: Double) -> GestureAction? {
        guard timestamp.isFinite else { return nil }
        return state.withLock { state in
            // Multiple trackpads can call concurrently. Ignore frames from a
            // device other than the one that owns the in-flight gesture.
            if state.tracking, state.device != device { return nil }
            if state.tracking {
                if count == 0 {
                    ClickGate.finish(fingers: state.maxFingers)
                    // Arm the inertia tail for any 4-finger gesture, since the
                    // system may scroll the page even when the swipe is too
                    // short to trigger the volume action.
                    if state.maxFingers >= 4 {
                        ScrollGate.finish()
                    }
                } else {
                    ClickGate.extend(fingers: max(state.maxFingers, count))
                    if state.maxFingers >= 4 {
                        ScrollGate.extend()
                    }
                }
            }

            // Lift-off decides taps. The latched peak finger count survives
            // staggered lift-off frames (4 -> 3 -> 2 -> 1 -> 0).
            if count == 0 {
                guard state.tracking, !state.fired else {
                    state = State()
                    return nil
                }
                let duration = timestamp - state.startDate
                let fingers = state.maxFingers
                let dx = state.lastX - state.startX
                let dy = state.lastY - state.startY
                let movementSquared = dx * dx + dy * dy
                state = State()
                guard duration >= 0, duration <= tapDurationLimit,
                      movementSquared <= tapMovementLimit * tapMovementLimit else {
                    return nil
                }
                if fingers == 4 { return .playPause }
                if fingers == 3 { return .middleClick }
                return nil
            }

            guard count <= 4 else {
                // Palm/noise contact: discard this touch entirely.
                ClickGate.finish(fingers: state.maxFingers)
                state = State()
                return nil
            }
            guard count >= 1 else { return nil }
            guard x.isFinite, y.isFinite, (0...1).contains(x), (0...1).contains(y) else {
                return nil
            }

            if !state.tracking {
                guard count == 3 || count == 4 else { return nil }
                state = State()
                state.tracking = true
                ClickGate.extend(fingers: count)
                if count == 4 { ScrollGate.extend() }
                state.device = device
                state.maxFingers = count
                state.startDate = timestamp
                state.startX = x
                state.startY = y
                state.lastX = x
                state.lastY = y
                return nil
            }

            guard !state.fired else { return nil }
            guard timestamp - state.startDate <= gestureDurationLimit else {
                ClickGate.finish(fingers: state.maxFingers)
                state = State()
                return nil
            }

            // A late landing finger re-latches the gesture before any real
            // movement, so a slightly staggered four-finger swipe/tap works.
            if count > state.maxFingers {
                let dx = state.lastX - state.startX
                let dy = state.lastY - state.startY
                if dx * dx + dy * dy < settleMovement * settleMovement {
                    state.maxFingers = count
                    ClickGate.extend(fingers: count)
                    if count == 4 { ScrollGate.extend() }
                    state.startDate = timestamp
                    state.startX = x
                    state.startY = y
                    state.lastX = x
                    state.lastY = y
                    state.travelX = 0
                    state.travelY = 0
                    return nil
                }
            }

            // Staggered lift-off: keep the latched peak count but ignore the
            // centroid jump caused by a finger leaving the surface.
            guard count == state.maxFingers else { return nil }

            let dx = x - state.lastX
            let dy = y - state.lastY
            state.lastX = x
            state.lastY = y
            state.travelX += dx
            state.travelY += dy

            if count == 4 {
                let travelX = state.travelX
                let travelY = state.travelY
                if abs(travelY) >= swipeThreshold,
                   abs(travelY) >= abs(travelX) * swipeAxisRatio {
                    state.fired = true
                    // Normalized Y grows upward on the trackpad.
                    return travelY > 0 ? .volumeUp : .volumeDown
                }
            }
            return nil
        }
    }
}

/// Non-capturing C callback. The array contains slots for lifted/stale
/// fingers, so we derive the real finger count from each contact's state.
private let contactCallback: MTContactCallback = { device, contacts, fingerCount, timestamp, _ in
    let frameCount = min(max(Int(fingerCount), 0), 16)
    var presentCount = 0
    var sumX: Float = 0
    var sumY: Float = 0

    if let contacts {
        // Count first: positions are only needed for 3- and 4-finger
        // gestures, so ordinary one- and two-finger scrolling stays cheap.
        for index in 0..<frameCount {
            let contact = contacts.advanced(by: index * MTLayout.stride)
            let state = contact.loadUnaligned(fromByteOffset: MTLayout.state, as: UInt32.self)
            if MTLayout.isFingerPresent(state) { presentCount += 1 }
        }

        if presentCount >= 3 {
            var validCount = 0
            for index in 0..<frameCount {
                let contact = contacts.advanced(by: index * MTLayout.stride)
                let state = contact.loadUnaligned(fromByteOffset: MTLayout.state, as: UInt32.self)
                guard MTLayout.isFingerPresent(state) else { continue }

                let x = contact.loadUnaligned(fromByteOffset: MTLayout.normalizedX, as: Float.self)
                let y = contact.loadUnaligned(fromByteOffset: MTLayout.normalizedY, as: Float.self)
                guard x.isFinite, y.isFinite, (0...1).contains(x), (0...1).contains(y) else { continue }

                sumX += x
                sumY += y
                validCount += 1
            }
            presentCount = validCount
        }
    }

    let x = presentCount > 0 ? sumX / Float(presentCount) : 0
    let y = presentCount > 0 ? sumY / Float(presentCount) : 0

    if let action = GestureRecognizer.consume(
        device: device,
        count: presentCount,
        x: x,
        y: y,
        timestamp: timestamp
    ) {
        DispatchQueue.main.async { GestureController.shared.perform(action) }
    }
    return 0
}

/// Drops left/right clicks generated by taps while a 3- or 4-finger gesture
/// is active. A three-finger left-down is held until movement produces a drag
/// event, so clicks stay suppressed while three-finger drag remains usable.
/// Middle clicks are left alone so our own three-finger-tap action still
/// passes through.
///
/// Also swallows the scroll events the system emits for a 4-finger swipe so
/// the frontmost app does not scroll at the same time.
private let eventTapCallback: @convention(c) (CGEventTapProxy, CGEventType, CGEvent, UnsafeMutableRawPointer?) -> Unmanaged<CGEvent>? = { proxy, type, event, _ in
    switch type {
    case .leftMouseDown, .leftMouseUp, .rightMouseDown, .rightMouseUp:
        return ClickGate.shouldSuppress(type, event: event, proxy: proxy) ? nil : Unmanaged.passUnretained(event)
    case .leftMouseDragged, .rightMouseDragged:
        return ClickGate.shouldSuppress(type, event: event, proxy: proxy) ? nil : Unmanaged.passUnretained(event)
    case .scrollWheel:
        // After lift-off only inertia is left to swallow: let a fresh
        // two-finger scroll through, but not the swiped page coasting.
        if ScrollGate.shouldSuppress(
            momentumPhase: event.getIntegerValueField(.scrollWheelEventMomentumPhase)
        ) {
            return nil
        }
        return Unmanaged.passUnretained(event)
    default:
        return Unmanaged.passUnretained(event)
    }
}

// MARK: - Actions

private enum MediaKeys {
    /// Prompts once at launch so the first tap is not silently discarded.
    static func requestAccessIfNeeded() {
        guard !AXIsProcessTrusted() else { return }
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(options)
    }

    private static var accessGranted: Bool {
        AXIsProcessTrusted()
    }

    private enum KeyType {
        static let soundUp = 0   // NX_KEYTYPE_SOUND_UP
        static let soundDown = 1 // NX_KEYTYPE_SOUND_DOWN
        static let play = 16     // NX_KEYTYPE_PLAY
    }

    /// Posts a genuine media key event. A regular `CGEvent` with virtualKey
    /// 160 is Mission Control; media keys are system-defined events carrying
    /// an `NX_KEYTYPE_*` code in `data1`, with 0xA00 / 0xB00 marking the
    /// key-down and key-up halves. Letting the system handle these avoids
    /// touching CoreAudio, which logs HAL factory warnings on first use.
    private static func post(_ keyType: Int, keyUp: Bool = false) {
        guard accessGranted else { return }
        let flags = NSEvent.ModifierFlags(rawValue: 0xA00)
        let data = (keyType << 16) | (keyUp ? 0xB00 : 0xA00)
        guard let event = NSEvent.otherEvent(
            with: .systemDefined,
            location: .zero,
            modifierFlags: flags,
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            subtype: 8,
            data1: data,
            data2: -1
        ), let cgEvent = event.cgEvent else { return }
        cgEvent.post(tap: .cghidEventTap)
    }

    /// Only the key-down half is sent: some players act on both halves, which
    /// would toggle twice.
    static func playPause() {
        post(KeyType.play)
    }

    static func volumeUp() {
        post(KeyType.soundUp)
        post(KeyType.soundUp, keyUp: true)
    }

    static func volumeDown() {
        post(KeyType.soundDown)
        post(KeyType.soundDown, keyUp: true)
    }

    static func middleClick() {
        guard accessGranted else { return }
        let location = CGEvent(source: nil)?.location ?? .zero
        guard let source = CGEventSource(stateID: .hidSystemState),
              let down = CGEvent(
                mouseEventSource: source,
                mouseType: .otherMouseDown,
                mouseCursorPosition: location,
                mouseButton: .center
              ),
              let up = CGEvent(
                mouseEventSource: source,
                mouseType: .otherMouseUp,
                mouseCursorPosition: location,
                mouseButton: .center
              )
        else { return }
        down.post(tap: .cghidEventTap)
        up.post(tap: .cghidEventTap)
    }
}

// MARK: - Controller

final class GestureController {
    static let shared = GestureController()

    private var devices: [MTDeviceRef] = []
    private var clickTap: CFMachPort?
    private var clickTapSource: CFRunLoopSource?
    private var lastPlayPauseUptime: TimeInterval = 0
    private var lastMiddleClickUptime: TimeInterval = 0

    private init() {}

    func start() {
        guard devices.isEmpty else { return }
        MediaKeys.requestAccessIfNeeded()
        installClickTap()
        guard let api = MultitouchAPI.shared else { return }
        guard let deviceList = api.createList()?.takeRetainedValue() else { return }

        for index in 0..<CFArrayGetCount(deviceList) {
            guard let rawDevice = CFArrayGetValueAtIndex(deviceList, index) else { continue }
            let device = UnsafeMutableRawPointer(mutating: rawDevice)
            // The array releases at scope exit; keep each device alive until stop().
            _ = Unmanaged<AnyObject>.fromOpaque(device).retain()
            api.register(device, contactCallback)
            api.start(device, 0)
            devices.append(device)
        }
    }

    func stop() {
        removeClickTap()
        guard !devices.isEmpty, let api = MultitouchAPI.shared else {
            devices.removeAll()
            return
        }
        for device in devices {
            api.unregister(device, contactCallback)
            api.stop(device)
            Unmanaged<AnyObject>.fromOpaque(device).release()
        }
        devices.removeAll()
    }

    private func installClickTap() {
        guard clickTap == nil else { return }
        guard AXIsProcessTrusted() else { return }

        let types: [CGEventType] = [
            .leftMouseDown, .leftMouseUp, .rightMouseDown, .rightMouseUp,
            .leftMouseDragged, .rightMouseDragged,
            .scrollWheel
        ]
        let mask = types.reduce(CGEventMask(0)) { $0 | (CGEventMask(1) << $1.rawValue) }
        guard let tap = CGEvent.tapCreate(
            tap: .cghidEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: mask,
            callback: eventTapCallback,
            userInfo: nil
        ) else { return }

        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        clickTap = tap
        clickTapSource = source
    }

    private func removeClickTap() {
        guard let tap = clickTap else { return }
        CGEvent.tapEnable(tap: tap, enable: false)
        if let source = clickTapSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
        }
        CFMachPortInvalidate(tap)
        clickTap = nil
        clickTapSource = nil
    }

    fileprivate func perform(_ action: GestureAction) {
        switch action {
        case .volumeUp:
            MediaKeys.volumeUp()
        case .volumeDown:
            MediaKeys.volumeDown()
        case .playPause:
            // Collapse duplicate callbacks from the same physical tap.
            let now = ProcessInfo.processInfo.systemUptime
            guard now - lastPlayPauseUptime > 0.2 else { return }
            lastPlayPauseUptime = now
            MediaKeys.playPause()
        case .middleClick:
            // Collapse duplicate callbacks from the same physical tap.
            let now = ProcessInfo.processInfo.systemUptime
            guard now - lastMiddleClickUptime > 0.2 else { return }
            lastMiddleClickUptime = now
            MediaKeys.middleClick()
        }
    }
}
