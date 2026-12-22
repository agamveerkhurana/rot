import CoreGraphics
import Foundation
import os
import RotCore

public enum DriveInterruptSignal: Equatable, Sendable {
    case escape
    case emergencyChord
    case userClick
    case userScroll
    case userKey
    case mouseNudge(distancePt: Double)
    case secureInput
    case tapDisabled
    case manualPause
    case manualStop
    case voiceStop
}

public enum HandbackState: Equatable, Sendable {
    case disarmed
    case armed
    case paused(DriveInterruptSignal)
    case aborted(DriveInterruptSignal)
}

public enum ExternalInputKind: Equatable, Sendable {
    case escape
    case emergencyChord
    case mouseMoved
    case mouseClick
    case scroll
    case keyDown
    case tapDisabled
}

/// Sliding-window mouse displacement detector ignoring optical sensor jitter (`< 4 pt`)
/// while triggering Pause on intentional user hand-takeover (`>= 18 pt` within `250 ms`).
public struct MouseNudgeTracker: Sendable {
    public let thresholdPt: Double
    public let windowSeconds: TimeInterval
    public let jitterFloorPt: Double

    private var samples: [(point: CGPoint, timestamp: TimeInterval)] = []

    public init(
        thresholdPt: Double = 18.0,
        windowSeconds: TimeInterval = 0.25,
        jitterFloorPt: Double = 4.0
    ) {
        self.thresholdPt = max(6.0, thresholdPt)
        self.windowSeconds = max(0.05, windowSeconds)
        self.jitterFloorPt = max(0.0, jitterFloorPt)
    }

    public mutating func reset() {
        samples.removeAll(keepingCapacity: true)
    }

    /// Returns cumulative displacement in points if the nudge threshold is crossed; otherwise `nil`.
    public mutating func record(location: CGPoint, timestamp: TimeInterval) -> Double? {
        samples.removeAll { timestamp - $0.timestamp > windowSeconds }
        if let last = samples.last {
            let step = hypot(location.x - last.point.x, location.y - last.point.y)
            if step < jitterFloorPt {
                return nil
            }
        }
        samples.append((location, timestamp))
        guard samples.count >= 2 else { return nil }
        var total = 0.0
        for idx in 1..<samples.count {
            total += hypot(samples[idx].point.x - samples[idx - 1].point.x,
                           samples[idx].point.y - samples[idx - 1].point.y)
        }
        return total >= thresholdPt ? total : nil
    }
}

/// Lock-free `< 50 ms` Pause/Resume handback controller attaching to the single shared
/// `RotCore.InputIntercepting` service (C3 — ZERO duplicate `CGEventTap`!).
/// Microphone access is NEVER required here; room noise cannot kill Drive.
public final class HandbackController: @unchecked Sendable {
    public let sessionTag: Int64
    private let interceptor: InputIntercepting
    private let lock: OSAllocatedUnfairLock<LatchState>
    private var escapeHandlerId: UUID?
    private var onInterrupt: (@Sendable (DriveInterruptSignal) -> Void)?

    private struct LatchState {
        var state: HandbackState = .disarmed
        var interrupted: Bool = false
        var nudgeTracker: MouseNudgeTracker
        /// True only while every reason for this pause is the user's own mouse or keyboard.
        var userOnly = false
        /// Escape, secure input or a dead event tap: only Resume lifts these.
        var held = false
        var lastInput: TimeInterval = 0
        var lastLocation: CGPoint = .zero

        mutating func noteInput(_ signal: DriveInterruptSignal) {
            switch signal {
            case .userClick, .userScroll, .userKey, .mouseNudge: break
            default: userOnly = false
            }
            switch signal {
            case .escape, .emergencyChord, .secureInput, .tapDisabled: held = true
            default: break
            }
            lastInput = ProcessInfo.processInfo.systemUptime
        }
    }

    public init(
        sessionTag: Int64,
        interceptor: InputIntercepting,
        mouseNudgeThresholdPt: Double = 18.0,
        mouseNudgeWindowSeconds: TimeInterval = 0.25
    ) {
        self.sessionTag = sessionTag
        self.interceptor = interceptor
        self.lock = OSAllocatedUnfairLock(
            initialState: LatchState(
                nudgeTracker: MouseNudgeTracker(
                    thresholdPt: mouseNudgeThresholdPt,
                    windowSeconds: mouseNudgeWindowSeconds
                )
            )
        )
    }

    /// Nonisolated lock-free check invoked immediately before every `CGEvent.post`.
    public var isInterrupted: Bool {
        lock.withLock { $0.interrupted }
    }

    public var state: HandbackState {
        lock.withLock { $0.state }
    }

    /// Paused by the user's own mouse or keyboard and nothing else.
    public var isPausedByUserInput: Bool {
        lock.withLock { s in if case .paused = s.state { s.userOnly } else { false } }
    }

    public func isQuiet(for seconds: TimeInterval) -> Bool {
        lock.withLock { ProcessInfo.processInfo.systemUptime - $0.lastInput >= seconds }
    }

    public func hadInput(since uptime: TimeInterval) -> Bool {
        lock.withLock { $0.lastInput >= uptime }
    }

    /// Re-arms because the user said to go on. False when the pause is one only Resume may lift.
    public func resumeUnlessHeld() async -> Bool {
        let (armed, resumed) = lock.withLock { s -> (Bool, Bool) in
            if s.state == .armed { return (true, false) }
            guard case .paused = s.state, !s.held else { return (false, false) }
            s.state = .armed
            s.interrupted = false
            s.userOnly = false
            s.nudgeTracker.reset()
            return (true, true)
        }
        if resumed { await interceptor.setModalState(.drive) }
        return armed
    }

    /// Re-arms in one step with the check, so input arriving meanwhile cannot be wiped out.
    public func resumeIfQuiet(for seconds: TimeInterval) async -> Bool {
        let resumed = lock.withLock { s -> Bool in
            guard case .paused = s.state, s.userOnly, ProcessInfo.processInfo.systemUptime - s.lastInput >= seconds else { return false }
            s.state = .armed
            s.interrupted = false
            s.userOnly = false
            s.nudgeTracker.reset()
            return true
        }
        if resumed { await interceptor.setModalState(.drive) }
        return resumed
    }

    public func arm(onInterrupt: @escaping @Sendable (DriveInterruptSignal) -> Void) async {
        self.onInterrupt = onInterrupt
        lock.withLock {
            $0.state = .armed
            $0.interrupted = false
            $0.nudgeTracker.reset()
        }
        await interceptor.setModalState(.drive)
        if escapeHandlerId == nil {
            let id = await interceptor.registerEscapeHandler { [weak self] in
                self?.triggerPause(.escape)
            }
            escapeHandlerId = id
        }
    }

    /// Transitions from `paused` back to `armed`, clearing the atomic latch while preserving Drive consent.
    public func resumeArmed() async {
        let canResume = lock.withLock { s -> Bool in
            guard case .paused = s.state else { return false }
            s.state = .armed
            s.interrupted = false
            s.nudgeTracker.reset()
            return true
        }
        if canResume {
            await interceptor.setModalState(.drive)
        }
    }

    public func disarm() async {
        let id = escapeHandlerId
        escapeHandlerId = nil
        onInterrupt = nil
        lock.withLock {
            $0.state = .disarmed
            $0.interrupted = false
            $0.nudgeTracker.reset()
        }
        if let id {
            await interceptor.unregisterHandler(id: id)
        }
        await interceptor.setModalState(.none)
    }

    /// Processes a raw hardware input signal forwarded by the shared `InputInterceptor` tap.
    /// Completely ignores Drive's own synthetic events stamped with `sessionTag`.
    public func registerExternalEvent(
        kind: ExternalInputKind,
        sourceUserData: Int64,
        location: CGPoint = .zero,
        timestamp: TimeInterval = ProcessInfo.processInfo.systemUptime
    ) {
        if kind != .tapDisabled && sourceUserData == sessionTag {
            return
        }
        // Ordinary movement while paused means the user is still busy. Sensor jitter does not.
        if kind == .mouseMoved {
            lock.withLock { s in
                guard case .paused = s.state, hypot(location.x - s.lastLocation.x, location.y - s.lastLocation.y) >= 4 else { return }
                s.lastLocation = location
                s.lastInput = ProcessInfo.processInfo.systemUptime
            }
        }
        switch kind {
        case .escape:
            triggerPause(.escape)
        case .emergencyChord:
            triggerAbort(.emergencyChord)
        case .mouseClick:
            triggerPause(.userClick)
        case .scroll:
            triggerPause(.userScroll)
        case .keyDown:
            triggerPause(.userKey)
        case .tapDisabled:
            triggerPause(.tapDisabled)
        case .mouseMoved:
            let crossed = lock.withLock { s -> Double? in
                guard s.state == .armed else { return nil }
                return s.nudgeTracker.record(location: location, timestamp: timestamp)
            }
            if let distance = crossed {
                triggerPause(.mouseNudge(distancePt: distance))
            }
        }
    }

    public func notifySecureInputChanged(_ enabled: Bool) {
        if enabled {
            triggerPause(.secureInput)
        }
    }

    /// Strictly opt-in voice interrupt hook (never requires Mic TCC).
    public func notifyVoiceStopKeyword() {
        triggerPause(.voiceStop)
    }

    public func triggerPause(_ signal: DriveInterruptSignal) {
        let callback = lock.withLock { s -> (@Sendable (DriveInterruptSignal) -> Void)? in
            if case .paused = s.state { s.noteInput(signal) }
            guard s.state == .armed else { return nil }
            s.userOnly = true
            s.held = false
            s.noteInput(signal)
            s.state = .paused(signal)
            s.interrupted = true
            return self.onInterrupt
        }
        if let callback {
            callback(signal)
        }
    }

    public func triggerAbort(_ signal: DriveInterruptSignal) {
        let fire = lock.withLock { s -> (@Sendable (DriveInterruptSignal) -> Void)? in
            switch s.state {
            case .disarmed, .aborted:
                return nil
            case .armed, .paused:
                s.state = .aborted(signal)
                s.interrupted = true
                return self.onInterrupt
            }
        }
        fire?(signal)
    }
}
