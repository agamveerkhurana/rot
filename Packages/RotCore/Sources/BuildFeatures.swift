import Foundation

/// Only the signed manifest can enable desktop control. Without one, as in tests, it stays off.
/// Debug builds let the control tests turn it on. build_app.py checks that release builds have no such switch.
public enum BuildFeatures {
    private static let enabled = Bundle.main.object(forInfoDictionaryKey: "RotFeatures") as? [String] ?? []
    #if DEBUG
    public static let drive = enabled.contains("drive") || ProcessInfo.processInfo.environment["ROT_TEST_DRIVE"] == "1"
    #else
    public static let drive = enabled.contains("drive")
    #endif
    public static let driveUnavailable = AppError(code: .driveBlocked, userMessage: "Drive is unavailable in this build.")
}
