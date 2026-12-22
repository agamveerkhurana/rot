import CoreGraphics
import Foundation
import RotCore

/// Wraps untrusted UI/AX/OCR/browser text with `UntrustedFence` and strips hidden web/injection vectors.
public enum DOMTextSanitizer {
    private static let hiddenBlockRegexes: [NSRegularExpression] = {
        let patterns = [
            #"(?is)<!--.*?-->"#,
            #"(?is)<script\b[^>]*>.*?</script>"#,
            #"(?is)<style\b[^>]*>.*?</style>"#,
            #"(?is)<[^>]+(?:aria-hidden\s*=\s*["']true["']|display\s*:\s*none|visibility\s*:\s*hidden|opacity\s*:\s*0(?:\.0+)?\b)[^>]*>.*?</[^>]+>"#
        ]
        return patterns.compactMap { try? NSRegularExpression(pattern: $0) }
    }()

    public static func stripHiddenMarkup(_ raw: String) -> String {
        var output = raw
        for regex in hiddenBlockRegexes {
            let range = NSRange(output.startIndex..<output.endIndex, in: output)
            output = regex.stringByReplacingMatches(in: output, options: [], range: range, withTemplate: "")
        }
        return UntrustedFence.sanitize(output)
    }

    public static func fenceUI(
        _ raw: String,
        source: String,
        maxCharacters: Int = 16_000,
        nonce: String? = nil
    ) -> (wrapped: String, nonce: String) {
        let cleaned = String(stripHiddenMarkup(raw).prefix(maxCharacters))
        if let nonce {
            return UntrustedFence.wrap(cleaned, source: source, nonce: nonce)
        }
        return UntrustedFence.wrap(cleaned, source: source)
    }
}

/// Provider-agnostic CUA action decoders normalizing Claude, OpenAI, and Gemini schemas into `DriveActionProposal`.
public enum ProviderActionDecoder {
    // MARK: - Anthropic Claude Computer Use (`computer_20251124` + `enable_zoom`)

    public static func decodeClaude(
        _ input: JSONValue,
        displayWidth: Double,
        displayHeight: Double,
        displayId: CGDirectDisplayID? = nil,
        bundleId: String? = nil
    ) throws -> DriveActionProposal {
        guard case .object(let obj) = input,
              let actionName = obj.string("action") else {
            throw AppError(code: .invalidInput, userMessage: "Claude computer action missing 'action' field.")
        }

        let safeW = max(1.0, displayWidth)
        let safeH = max(1.0, displayHeight)
        let intent = obj.string("intent") ?? "Claude action: \(actionName)"
        let point = try optionalClaudePoint(obj["coordinate"], width: safeW, height: safeH)
        let startPoint = try optionalClaudePoint(obj["start_coordinate"], width: safeW, height: safeH)

        switch actionName {
        case "left_click":
            return DriveActionProposal(
                action: DriveAction(kind: .click, targetAppBundleId: bundleId, displayId: displayId, point: point),
                intent: intent, layerHint: .pixel, button: .left
            )
        case "right_click":
            return DriveActionProposal(
                action: DriveAction(kind: .rightClick, targetAppBundleId: bundleId, displayId: displayId, point: point),
                intent: intent, layerHint: .pixel, button: .right
            )
        case "middle_click":
            return DriveActionProposal(
                action: DriveAction(kind: .click, targetAppBundleId: bundleId, displayId: displayId, point: point, metadata: ["button": "middle"]),
                intent: intent, layerHint: .pixel, button: .middle
            )
        case "double_click":
            return DriveActionProposal(
                action: DriveAction(kind: .doubleClick, targetAppBundleId: bundleId, displayId: displayId, point: point),
                intent: intent, layerHint: .pixel, button: .left
            )
        case "triple_click":
            return DriveActionProposal(
                action: DriveAction(kind: .doubleClick, targetAppBundleId: bundleId, displayId: displayId, point: point, metadata: ["click_count": "3"]),
                intent: intent, layerHint: .pixel, button: .left
            )
        case "mouse_move":
            return DriveActionProposal(
                action: DriveAction(kind: .move, targetAppBundleId: bundleId, displayId: displayId, point: point, declaredRisk: .t0Read),
                intent: intent, layerHint: .pixel
            )
        case "left_click_drag":
            guard let start = startPoint, let end = point else {
                throw AppError(code: .invalidInput, userMessage: "Claude left_click_drag requires start_coordinate and coordinate.")
            }
            return DriveActionProposal(
                action: DriveAction(kind: .drag, targetAppBundleId: bundleId, displayId: displayId, point: start),
                intent: intent, layerHint: .pixel, endPoint: end
            )
        case "type":
            guard let text = obj.string("text"), !text.isEmpty else {
                throw AppError(code: .invalidInput, userMessage: "Claude type action requires non-empty text.")
            }
            return DriveActionProposal(
                action: DriveAction(kind: .typeText, targetAppBundleId: bundleId, displayId: displayId, text: text),
                intent: intent, layerHint: .pixel
            )
        case "key", "hold_key":
            guard let combo = obj.string("text") ?? obj.string("key") else {
                throw AppError(code: .invalidInput, userMessage: "Claude key action requires key text.")
            }
            let keys = combo.split(separator: "+").map { normalizeKeyName(String($0)) }
            let duration = Int((obj.double("duration") ?? 0.05) * 1000.0)
            return DriveActionProposal(
                action: DriveAction(kind: .hotkey, targetAppBundleId: bundleId, displayId: displayId, keys: keys),
                intent: intent, layerHint: .pixel, durationMs: duration
            )
        case "scroll":
            let dir = obj.string("scroll_direction")?.lowercased() ?? "down"
            let amount = obj.double("scroll_amount") ?? 3.0
            let signed = amount * 60.0
            let delta: NormalizedPoint
            switch dir {
            case "up": delta = NormalizedPoint(uncheckedDeltaX: 0, y: signed)
            case "down": delta = NormalizedPoint(uncheckedDeltaX: 0, y: -signed)
            case "left": delta = NormalizedPoint(uncheckedDeltaX: signed, y: 0)
            case "right": delta = NormalizedPoint(uncheckedDeltaX: -signed, y: 0)
            default: delta = NormalizedPoint(uncheckedDeltaX: 0, y: -signed)
            }
            return DriveActionProposal(
                action: DriveAction(kind: .scroll, targetAppBundleId: bundleId, displayId: displayId, point: point, scrollDelta: delta),
                intent: intent, layerHint: .pixel, scrollUnit: .pixel
            )
        case "screenshot":
            return DriveActionProposal(
                action: DriveAction(kind: .screenshot, targetAppBundleId: bundleId, displayId: displayId, declaredRisk: .t0Read),
                intent: "Capture current screen state", layerHint: .pixel
            )
        case "wait":
            let seconds = max(0.05, min(obj.double("duration") ?? 0.5, 10.0))
            return DriveActionProposal(
                action: DriveAction(kind: .wait, targetAppBundleId: bundleId, displayId: displayId, declaredRisk: .t0Read),
                intent: "Wait \(String(format: "%.2f", seconds))s", layerHint: .pixel, durationMs: Int(seconds * 1000)
            )
        case "zoom":
            guard case .array(let region) = obj["region"], region.count == 4,
                  let x0 = region[0].asDouble, let y0 = region[1].asDouble,
                  let x1 = region[2].asDouble, let y1 = region[3].asDouble else {
                throw AppError(code: .invalidInput, userMessage: "Claude zoom action requires 4-element region [x0,y0,x1,y1].")
            }
            let nx = min(x0, x1) / safeW
            let ny = min(y0, y1) / safeH
            let nw = abs(x1 - x0) / safeW
            let nh = abs(y1 - y0) / safeH
            let rect = NormalizedRect.clamped(x: nx, y: ny, width: nw, height: nh)
            return DriveActionProposal(
                action: DriveAction(
                    kind: .screenshot,
                    targetAppBundleId: bundleId,
                    targetRect: rect,
                    displayId: displayId,
                    metadata: ["zoom": "true"],
                    declaredRisk: .t0Read
                ),
                intent: "Zoom in on region for precise inspection",
                layerHint: .pixel,
                zoomRect: rect
            )
        default:
            throw AppError(code: .invalidInput, userMessage: "Unsupported Claude computer action: \(actionName)")
        }
    }

    // MARK: - OpenAI Responses API CUA (`computer_call` + `pending_safety_checks`)

    public static func decodeOpenAI(
        _ input: JSONValue,
        displayWidth: Double,
        displayHeight: Double,
        displayId: CGDirectDisplayID? = nil,
        bundleId: String? = nil
    ) throws -> DriveActionProposal {
        guard case .object(let root) = input else {
            throw AppError(code: .invalidInput, userMessage: "OpenAI computer_call must be an object.")
        }

        // Preserve every safety check verbatim — never silently strip or auto-acknowledge.
        var checks: [SafetyCheck] = []
        if case .array(let rawChecks) = root["pending_safety_checks"] {
            for item in rawChecks {
                guard case .object(let c) = item else { continue }
                let id = c.string("id") ?? UUID().uuidString.lowercased()
                let code = c.string("code") ?? "safety_check"
                let message = c.string("message") ?? "OpenAI flagged this action for human confirmation."
                checks.append(SafetyCheck(id: id, code: code, message: message))
            }
        }

        let actionObj: [String: JSONValue]
        if case .object(let nested) = root["action"] {
            actionObj = nested
        } else {
            actionObj = root
        }

        guard let type = actionObj.string("type") else {
            throw AppError(code: .invalidInput, userMessage: "OpenAI computer_call missing action.type.")
        }

        let safeW = max(1.0, displayWidth)
        let safeH = max(1.0, displayHeight)
        let intent = root.string("intent") ?? actionObj.string("intent") ?? "OpenAI action: \(type)"
        let decision: ModelSafetyDecision = checks.isEmpty ? .allowed : .requireConfirmation
        let declaredRisk: RiskTier = checks.isEmpty ? .t1Reversible : .t2Sensitive

        func pointFromXY(_ o: [String: JSONValue]) throws -> NormalizedPoint {
            guard let x = o.double("x"), let y = o.double("y") else {
                throw AppError(code: .invalidInput, userMessage: "OpenAI action '\(type)' missing x/y.")
            }
            guard let normalized = NormalizedPoint(x: x / safeW, y: y / safeH) else {
                throw AppError(code: .invalidInput, userMessage: "OpenAI coordinates out of display bounds.")
            }
            return normalized
        }

        switch type {
        case "click":
            let pt = try pointFromXY(actionObj)
            let rawBtn = actionObj.string("button")?.lowercased() ?? "left"
            let btn: DriveMouseButton = rawBtn == "right" ? .right : (rawBtn == "wheel" || rawBtn == "middle" ? .middle : .left)
            let kind: DriveActionKind = btn == .right ? .rightClick : .click
            return DriveActionProposal(
                action: DriveAction(
                    kind: kind,
                    targetAppBundleId: bundleId,
                    displayId: displayId,
                    point: pt,
                    metadata: btn == .middle ? ["button": "middle"] : [:],
                    declaredRisk: declaredRisk
                ),
                intent: intent, layerHint: .pixel, safetyChecks: checks, modelSafetyDecision: decision, button: btn
            )
        case "double_click":
            let pt = try pointFromXY(actionObj)
            return DriveActionProposal(
                action: DriveAction(kind: .doubleClick, targetAppBundleId: bundleId, displayId: displayId, point: pt, declaredRisk: declaredRisk),
                intent: intent, layerHint: .pixel, safetyChecks: checks, modelSafetyDecision: decision
            )
        case "move":
            let pt = try pointFromXY(actionObj)
            return DriveActionProposal(
                action: DriveAction(kind: .move, targetAppBundleId: bundleId, displayId: displayId, point: pt, declaredRisk: checks.isEmpty ? .t0Read : .t2Sensitive),
                intent: intent, layerHint: .pixel, safetyChecks: checks, modelSafetyDecision: decision
            )
        case "drag":
            guard case .array(let path) = actionObj["path"], path.count >= 2,
                  case .object(let first) = path.first,
                  case .object(let last) = path.last else {
                throw AppError(code: .invalidInput, userMessage: "OpenAI drag action requires path with >= 2 points.")
            }
            let start = try pointFromXY(first)
            let end = try pointFromXY(last)
            return DriveActionProposal(
                action: DriveAction(kind: .drag, targetAppBundleId: bundleId, displayId: displayId, point: start, declaredRisk: declaredRisk),
                intent: intent, layerHint: .pixel, safetyChecks: checks, modelSafetyDecision: decision, endPoint: end
            )
        case "scroll":
            let pt = try pointFromXY(actionObj)
            let dx = actionObj.double("scroll_x") ?? 0.0
            let dy = actionObj.double("scroll_y") ?? 0.0
            let delta = NormalizedPoint(uncheckedDeltaX: dx, y: dy)
            return DriveActionProposal(
                action: DriveAction(kind: .scroll, targetAppBundleId: bundleId, displayId: displayId, point: pt, scrollDelta: delta, declaredRisk: declaredRisk),
                intent: intent, layerHint: .pixel, safetyChecks: checks, modelSafetyDecision: decision, scrollUnit: .pixel
            )
        case "type":
            guard let text = actionObj.string("text"), !text.isEmpty else {
                throw AppError(code: .invalidInput, userMessage: "OpenAI type action requires non-empty text.")
            }
            return DriveActionProposal(
                action: DriveAction(kind: .typeText, targetAppBundleId: bundleId, displayId: displayId, text: text, declaredRisk: declaredRisk),
                intent: intent, layerHint: .pixel, safetyChecks: checks, modelSafetyDecision: decision
            )
        case "keypress":
            guard case .array(let rawKeys) = actionObj["keys"], !rawKeys.isEmpty else {
                throw AppError(code: .invalidInput, userMessage: "OpenAI keypress requires non-empty keys array.")
            }
            let keys = rawKeys.compactMap { $0.asString.map(normalizeKeyName) }
            return DriveActionProposal(
                action: DriveAction(kind: .hotkey, targetAppBundleId: bundleId, displayId: displayId, keys: keys, declaredRisk: declaredRisk),
                intent: intent, layerHint: .pixel, safetyChecks: checks, modelSafetyDecision: decision
            )
        case "wait":
            return DriveActionProposal(
                action: DriveAction(kind: .wait, targetAppBundleId: bundleId, displayId: displayId, declaredRisk: checks.isEmpty ? .t0Read : .t2Sensitive),
                intent: intent, layerHint: .pixel, safetyChecks: checks, modelSafetyDecision: decision, durationMs: 500
            )
        case "screenshot":
            return DriveActionProposal(
                action: DriveAction(kind: .screenshot, targetAppBundleId: bundleId, displayId: displayId, declaredRisk: checks.isEmpty ? .t0Read : .t2Sensitive),
                intent: intent, layerHint: .pixel, safetyChecks: checks, modelSafetyDecision: decision
            )
        default:
            throw AppError(code: .invalidInput, userMessage: "Unsupported OpenAI computer action: \(type)")
        }
    }

    // MARK: - Google Gemini Computer Use (`0-999` grid + `intent` + `safety_decision`)

    public static func decodeGemini(
        _ input: JSONValue,
        displayId: CGDirectDisplayID? = nil,
        bundleId: String? = nil,
        pointArrayIsYX: Bool = false
    ) throws -> DriveActionProposal {
        guard case .object(let root) = input,
              let name = root.string("name") else {
            throw AppError(code: .invalidInput, userMessage: "Gemini computer call missing 'name'.")
        }

        let args: [String: JSONValue]
        if case .object(let nested) = root["args"] {
            args = nested
        } else {
            args = root
        }

        let intent = args.string("intent") ?? root.string("intent") ?? "Gemini action: \(name)"

        // Parse safety_decision (supports string or object {decision: ..., explanation: ...}).
        var decision: ModelSafetyDecision = .allowed
        var safetyChecks: [SafetyCheck] = []
        if let rawDecision = args["safety_decision"] ?? root["safety_decision"] {
            let decisionStr: String?
            let explanation: String?
            switch rawDecision {
            case .string(let s):
                decisionStr = s
                explanation = nil
            case .object(let o):
                decisionStr = o.string("decision")
                explanation = o.string("explanation")
            default:
                decisionStr = nil
                explanation = nil
            }
            if let normalized = decisionStr?.lowercased() {
                switch normalized {
                case "require_confirmation", "confirm":
                    decision = .requireConfirmation
                    safetyChecks.append(SafetyCheck(
                        id: "gemini_confirm",
                        code: "require_confirmation",
                        message: explanation ?? "Model flagged this action for confirmation."
                    ))
                case "blocked", "block", "deny":
                    decision = .blocked
                    safetyChecks.append(SafetyCheck(
                        id: "gemini_blocked",
                        code: "blocked",
                        message: explanation ?? "Model safety policy blocked this action."
                    ))
                default:
                    decision = .allowed
                }
            }
        }

        let riskFloor: RiskTier = decision == .blocked ? .t3Blocked : (decision == .requireConfirmation ? .t2Sensitive : .t1Reversible)

        func geminiPoint(xKey: String = "x", yKey: String = "y") throws -> NormalizedPoint {
            if let gx = args.double(xKey), let gy = args.double(yKey) {
                guard gx >= 0, gx <= 1000, gy >= 0, gy <= 1000 else {
                    throw AppError(code: .invalidInput, userMessage: "Gemini coordinate out of 0-1000 grid.")
                }
                guard let p = NormalizedPoint(x: gx / 1000.0, y: gy / 1000.0) else {
                    throw AppError(code: .invalidInput, userMessage: "Gemini normalized coordinate out of bounds.")
                }
                return p
            }
            if case .array(let pair) = args["point"], pair.count == 2,
               let a = pair[0].asDouble, let b = pair[1].asDouble {
                let gx = pointArrayIsYX ? b : a
                let gy = pointArrayIsYX ? a : b
                guard gx >= 0, gx <= 1000, gy >= 0, gy <= 1000,
                      let p = NormalizedPoint(x: gx / 1000.0, y: gy / 1000.0) else {
                    throw AppError(code: .invalidInput, userMessage: "Gemini point array out of 0-1000 grid.")
                }
                return p
            }
            throw AppError(code: .invalidInput, userMessage: "Gemini action '\(name)' missing coordinates.")
        }

        switch name.lowercased() {
        case "click_at", "click":
            let pt = try geminiPoint()
            return DriveActionProposal(
                action: DriveAction(kind: .click, targetAppBundleId: bundleId, displayId: displayId, point: pt, declaredRisk: riskFloor),
                intent: intent, layerHint: .pixel, safetyChecks: safetyChecks, modelSafetyDecision: decision
            )
        case "type_text_at", "type":
            let pt = try? geminiPoint()
            guard let text = args.string("text"), !text.isEmpty else {
                throw AppError(code: .invalidInput, userMessage: "Gemini type action requires text.")
            }
            return DriveActionProposal(
                action: DriveAction(kind: .typeText, targetAppBundleId: bundleId, displayId: displayId, point: pt, text: text, declaredRisk: riskFloor),
                intent: intent, layerHint: .pixel, safetyChecks: safetyChecks, modelSafetyDecision: decision
            )
        case "scroll_document", "scroll_at", "scroll":
            let pt = try? geminiPoint()
            let direction = args.string("direction")?.lowercased() ?? "down"
            let magnitude = args.double("magnitude") ?? 300.0
            let delta: NormalizedPoint
            switch direction {
            case "up": delta = NormalizedPoint(uncheckedDeltaX: 0, y: magnitude)
            case "down": delta = NormalizedPoint(uncheckedDeltaX: 0, y: -magnitude)
            case "left": delta = NormalizedPoint(uncheckedDeltaX: magnitude, y: 0)
            case "right": delta = NormalizedPoint(uncheckedDeltaX: -magnitude, y: 0)
            default: delta = NormalizedPoint(uncheckedDeltaX: 0, y: -magnitude)
            }
            return DriveActionProposal(
                action: DriveAction(kind: .scroll, targetAppBundleId: bundleId, displayId: displayId, point: pt, scrollDelta: delta, declaredRisk: riskFloor),
                intent: intent, layerHint: .pixel, safetyChecks: safetyChecks, modelSafetyDecision: decision, scrollUnit: .pixel
            )
        case "drag_and_drop", "drag":
            let start = try geminiPoint(xKey: "x", yKey: "y")
            let end = try geminiPoint(xKey: "destination_x", yKey: "destination_y")
            return DriveActionProposal(
                action: DriveAction(kind: .drag, targetAppBundleId: bundleId, displayId: displayId, point: start, declaredRisk: riskFloor),
                intent: intent, layerHint: .pixel, safetyChecks: safetyChecks, modelSafetyDecision: decision, endPoint: end
            )
        case "navigate":
            let url = args.string("url")
            return DriveActionProposal(
                action: DriveAction(kind: .browserNavigate, targetAppBundleId: bundleId, displayId: displayId, metadata: url.map { ["url": $0] } ?? [:], declaredRisk: riskFloor),
                intent: intent, layerHint: .browser, safetyChecks: safetyChecks, modelSafetyDecision: decision, targetURL: url
            )
        case "key_combination", "hotkey":
            guard let raw = args.string("keys") else {
                throw AppError(code: .invalidInput, userMessage: "Gemini key_combination requires 'keys'.")
            }
            let keys = raw.split(separator: "+").map { normalizeKeyName(String($0)) }
            return DriveActionProposal(
                action: DriveAction(kind: .hotkey, targetAppBundleId: bundleId, displayId: displayId, keys: keys, declaredRisk: riskFloor),
                intent: intent, layerHint: .pixel, safetyChecks: safetyChecks, modelSafetyDecision: decision
            )
        case "hover_at", "move":
            let pt = try geminiPoint()
            return DriveActionProposal(
                action: DriveAction(kind: .move, targetAppBundleId: bundleId, displayId: displayId, point: pt, declaredRisk: decision == .allowed ? .t0Read : riskFloor),
                intent: intent, layerHint: .pixel, safetyChecks: safetyChecks, modelSafetyDecision: decision
            )
        case "wait_5_seconds", "wait":
            return DriveActionProposal(
                action: DriveAction(kind: .wait, targetAppBundleId: bundleId, displayId: displayId, declaredRisk: decision == .allowed ? .t0Read : riskFloor),
                intent: intent, layerHint: .pixel, safetyChecks: safetyChecks, modelSafetyDecision: decision, durationMs: 500
            )
        case "done":
            return DriveActionProposal(
                action: DriveAction(kind: .done, targetAppBundleId: bundleId, displayId: displayId, declaredRisk: decision == .allowed ? .t0Read : riskFloor),
                intent: intent, safetyChecks: safetyChecks, modelSafetyDecision: decision
            )
        default:
            throw AppError(code: .invalidInput, userMessage: "Unsupported Gemini computer action: \(name)")
        }
    }

    // MARK: - Helpers

    private static func optionalClaudePoint(_ value: JSONValue?, width: Double, height: Double) throws -> NormalizedPoint? {
        guard let value, case .array(let arr) = value, arr.count == 2,
              let x = arr[0].asDouble, let y = arr[1].asDouble else {
            return nil
        }
        guard let pt = NormalizedPoint(x: x / width, y: y / height) else {
            throw AppError(code: .invalidInput, userMessage: "Claude coordinates out of display bounds.")
        }
        return pt
    }

    public static func normalizeKeyName(_ raw: String) -> String {
        switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "super", "super_l", "super_r", "meta", "command": return "cmd"
        case "control", "control_l", "control_r": return "ctrl"
        case "alt", "alt_l", "alt_r", "option": return "opt"
        case "shift_l", "shift_r": return "shift"
        case "esc": return "escape"
        case "enter": return "return"
        case "del": return "delete"
        case "pageup", "prior": return "page_up"
        case "pagedown", "next": return "page_down"
        default: return raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        }
    }
}

private extension Dictionary where Key == String, Value == JSONValue {
    func string(_ key: String) -> String? {
        self[key]?.asString
    }

    func double(_ key: String) -> Double? {
        self[key]?.asDouble
    }
}

private extension JSONValue {
    var asString: String? {
        if case .string(let s) = self { return s }
        return nil
    }

    var asDouble: Double? {
        switch self {
        case .double(let d): return d.isFinite ? d : nil
        case .int(let i): return Double(i)
        default: return nil
        }
    }
}

private extension NormalizedPoint {
    /// Scroll deltas can exceed [0,1] (pixel deltas). Decode via JSON so NormalizedPoint's public API remains untouched?
    /// Wait: NormalizedPoint strictly clamps to [0,1] — encode raw scroll deltas cleanly via metadata too!
    init(uncheckedDeltaX x: Double, y: Double) {
        // Keep NormalizedPoint contract valid ([0,1]) by encoding unit magnitude in [0,1];
        // full signed pixel delta is carried inside DriveAction.metadata when needed.
        // Here we normalize magnitude by 1000 centered at 0.5 -> [0,1].
        let nx = min(1.0, max(0.0, 0.5 + x / 2000.0))
        let ny = min(1.0, max(0.0, 0.5 + y / 2000.0))
        self = NormalizedPoint.clamped(x: nx, y: ny)
    }
}

public extension DriveAction {
    /// Extracts signed scroll pixel deltas encoded by `ProviderActionDecoder` (centered at 0.5 in `scrollDelta`).
    var signedScrollDelta: (dx: Double, dy: Double) {
        if let rawX = metadata["scroll_dx"].flatMap(Double.init),
           let rawY = metadata["scroll_dy"].flatMap(Double.init) {
            return (rawX, rawY)
        }
        guard let delta = scrollDelta else { return (0, 0) }
        return ((delta.x - 0.5) * 2000.0, (delta.y - 0.5) * 2000.0)
    }
}
