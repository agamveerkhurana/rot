import Foundation

/// Pure, lock-free-compatible state machine for global push-to-talk, hands-free double-tap,
/// double-tap text mode, and universal dictation hotkeys.
///
/// Fixes all v1 defects:
/// - 120 ms `Arming` debounce prevents window-tiling (`Ctrl+Option+Arrow`) or browser chords
///   (`Ctrl+Shift+Tab`) from hijacking the mic.
/// - Pointer clicks and scroll wheel NEVER cancel active `Listening` (supports pointing while speaking).
/// - Supports customizable profiles, for when another app owns the default keys.
public struct HotkeyDetector: Sendable {
    public enum Phase: Equatable, Sendable {
        case idle
        case armingAsk(startedAt: TimeInterval)
        case listeningAsk
        case listeningDictate
    }

    public private(set) var phase: Phase = .idle
    public private(set) var profile: HotkeyProfile

    private var heldKeyCodes: Set<UInt16> = []
    private var modifierDown: (code: UInt16, time: TimeInterval)?
    private var previousTap: (code: UInt16, time: TimeInterval)?
    private var lastAskTapUpTime: TimeInterval?
    /// Another modifier joined the chord while arming, so letting go is not a tap.
    private var tapSpoiled = false
    private var lastEscapeTime: TimeInterval?
    private var escapeIsDown = false
    private var lastDictateTapUpTime: TimeInterval?
    private var blockedUntilModifiersReleased = false

    public init(profile: HotkeyProfile = .standard) {
        self.profile = profile
    }

    public mutating func setProfile(_ newProfile: HotkeyProfile) -> [HotkeyEvent] {
        guard newProfile != profile else { return [] }
        let events = reset()
        profile = newProfile
        return events
    }

    public mutating func reset() -> [HotkeyEvent] {
        var events: [HotkeyEvent] = []
        switch phase {
        case .idle: break
        case .armingAsk: events.append(.askArmCancelled)
        case .listeningAsk: events.append(.askReleased)
        case .listeningDictate: events.append(.dictateReleased)
        }
        phase = .idle
        heldKeyCodes.removeAll(keepingCapacity: true)
        modifierDown = nil
        previousTap = nil
        lastAskTapUpTime = nil
        lastDictateTapUpTime = nil
        lastEscapeTime = nil
        escapeIsDown = false
        blockedUntilModifiersReleased = false
        return events
    }

    /// Promotes `.armingAsk` -> `.listeningAsk` once the debounce interval has elapsed.
    public mutating func tick(now: TimeInterval) -> [HotkeyEvent] {
        guard case .armingAsk(let startedAt) = phase else { return [] }
        let threshold = Double(profile.armingDebounceMs) / 1000.0
        if now - startedAt >= threshold {
            phase = .listeningAsk
            return [.askPressed]
        }
        return []
    }

    public mutating func consume(_ event: RawInputEvent) -> [HotkeyEvent] {
        if event.isSynthetic { return [] }
        if event.kind == .tapDisabled { return reset() }

        var output: [HotkeyEvent] = []

        // First check if a pending Arming timer matured before this event arrived.
        output.append(contentsOf: tick(now: event.timestampSeconds))

        if event.kind == .keyDown {
            if event.keyCode == 53 && event.modifiers.isEmpty {
                output.append(.escapePressed)
                // Key repeat from holding Escape is not a second press.
                if !escapeIsDown {
                    if let last = lastEscapeTime, (0...1.0).contains(event.timestampSeconds - last) {
                        output.append(.escapeDoublePressed)
                        lastEscapeTime = nil
                    } else {
                        lastEscapeTime = event.timestampSeconds
                    }
                }
                escapeIsDown = true
                return output
            }
            heldKeyCodes.insert(event.keyCode)
        } else if event.kind == .keyUp {
            heldKeyCodes.remove(event.keyCode)
            if event.keyCode == 53 { escapeIsDown = false }
        }

        // Pointer clicks and scrolling MUST NOT cancel active voice recording (screen pointing!).
        if event.kind == .mouseDown || event.kind == .mouseMoved || event.kind == .scrollWheel {
            if case .armingAsk = phase {
                // Only ignore passive movement; clicks during arming still wait/promote cleanly.
                return output
            }
            return output
        }

        switch phase {
        case .listeningAsk:
            // Any extra non-modifier key while holding key-based chord (e.g. Option+Space) is fine only if it's the chord key.
            if event.kind == .flagsChanged || event.kind == .keyUp {
                let stillHeld = isChordActive(profile.askPTT, event: event)
                if !stillHeld {
                    phase = .idle
                    output.append(.askReleased)
                }
            }
            return output

        case .listeningDictate:
            if event.kind == .flagsChanged || event.kind == .keyUp {
                if !isChordActive(profile.dictatePTT, event: event) {
                    phase = .idle
                    output.append(.dictateReleased)
                    lastDictateTapUpTime = event.timestampSeconds
                }
            }
            return output

        case .armingAsk:
            // Extra key during arming cancels cleanly — window-tiling / tab shortcuts never hijack mic!
            if event.kind == .keyDown && event.keyCode != profile.askPTT.keyCode {
                phase = .idle
                blockedUntilModifiersReleased = true
                output.append(.askArmCancelled)
                return output
            }
            if !event.modifiers.isSubset(of: profile.askPTT.modifiers) { tapSpoiled = true }
            if !isChordActive(profile.askPTT, event: event) {
                phase = .idle
                output.append(.askArmCancelled)
                // Spacing keeps an accidental double tap from toggling on and straight off.
                let spaced = lastAskTapUpTime.map { event.timestampSeconds - $0 >= 0.25 } ?? true
                if !tapSpoiled && spaced {
                    lastAskTapUpTime = event.timestampSeconds
                    output.append(.askTapped)
                }
                return output
            }
            return output

        case .idle:
            if blockedUntilModifiersReleased {
                if event.modifiers.isEmpty && heldKeyCodes.isEmpty {
                    blockedUntilModifiersReleased = false
                }
                return output
            }

            // Key-based PTT chord (e.g. Option+Space).
            if let targetKey = profile.askPTT.keyCode,
               event.kind == .keyDown,
               event.keyCode == targetKey,
               event.modifiers == profile.askPTT.modifiers {
                modifierDown = nil
                previousTap = nil
                if profile.armingDebounceMs == 0 {
                    phase = .listeningAsk
                    output.append(.askPressed)
                } else {
                    phase = .armingAsk(startedAt: event.timestampSeconds)
                    tapSpoiled = false
                    output.append(.askArming)
                }
                return output
            }

            // Non-modifier keys block double-tap modifier detection.
            if event.kind != .flagsChanged {
                modifierDown = nil
                previousTap = nil
                if !event.modifiers.isEmpty {
                    blockedUntilModifiersReleased = true
                }
                return output
            }

            // Modifier-only Ask PTT chord.
            if profile.askPTT.keyCode == nil,
               event.modifiers == profile.askPTT.modifiers,
               heldKeyCodes.isEmpty {
                modifierDown = nil
                previousTap = nil
                if profile.armingDebounceMs == 0 {
                    phase = .listeningAsk
                    output.append(.askPressed)
                } else {
                    phase = .armingAsk(startedAt: event.timestampSeconds)
                    tapSpoiled = false
                    output.append(.askArming)
                }
                return output
            }

            // Dictation PTT chord (instant, no arming delay for Ctrl+Fn / Right Option).
            if isSpecificDictationMatch(event), heldKeyCodes.isEmpty {
                modifierDown = nil
                previousTap = nil
                if let prev = lastDictateTapUpTime, (0...0.36).contains(event.timestampSeconds - prev) {
                    lastDictateTapUpTime = nil
                    blockedUntilModifiersReleased = !event.modifiers.isEmpty || !heldKeyCodes.isEmpty
                    phase = .idle
                    output.append(.dictateHandsFreeToggle)
                } else {
                    phase = .listeningDictate
                    output.append(.dictatePressed)
                }
                return output
            }

            // Double-tap modifier for Text Mode.
            let textKeyMatch = profile.textDoubleTap.specificKeyCodes?.contains(event.keyCode) ?? true
            if textKeyMatch && event.modifiers == profile.textDoubleTap.modifiers && modifierDown == nil {
                modifierDown = (event.keyCode, event.timestampSeconds)
                return output
            }
            if textKeyMatch && event.modifiers.isEmpty, let down = modifierDown,
               down.code == event.keyCode, (0...0.30).contains(event.timestampSeconds - down.time) {
                modifierDown = nil
                if let first = previousTap,
                   first.code == event.keyCode,
                   (0...0.36).contains(down.time - first.time),
                   (event.timestampSeconds - first.time) <= 0.48 {
                    previousTap = nil
                    output.append(.textMode)
                } else {
                    previousTap = (event.keyCode, event.timestampSeconds)
                }
                return output
            }

            // Allow building toward a multi-modifier chord without prematurely blocking.
            let allowedPrefix = profile.askPTT.modifiers
                .union(profile.dictatePTT.modifiers)
                .union(profile.textDoubleTap.modifiers)
            if !event.modifiers.isEmpty && !event.modifiers.isSubset(of: allowedPrefix) {
                blockedUntilModifiersReleased = true
                modifierDown = nil
                previousTap = nil
            } else if event.modifiers.isEmpty {
                // Keep modifierDown nil if released outside window.
                if let down = modifierDown, event.timestampSeconds - down.time > 0.30 {
                    modifierDown = nil
                }
            }
            return output
        }
    }

    private func isSpecificDictationMatch(_ event: RawInputEvent) -> Bool {
        guard profile.dictatePTT.keyCode == nil else {
            return event.kind == .keyDown
                && event.keyCode == profile.dictatePTT.keyCode
                && event.modifiers == profile.dictatePTT.modifiers
        }
        guard event.modifiers == profile.dictatePTT.modifiers else { return false }
        if let codes = profile.dictatePTT.specificKeyCodes {
            return codes.contains(event.keyCode)
        }
        return true
    }

    private func isChordActive(_ chord: HotkeyChord, event: RawInputEvent) -> Bool {
        if let key = chord.keyCode {
            if event.kind == .keyUp && event.keyCode == key { return false }
            return heldKeyCodes.contains(key) && event.modifiers.isSuperset(of: chord.modifiers)
        }
        return event.modifiers.isSuperset(of: chord.modifiers)
    }
}
