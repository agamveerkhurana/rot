// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Rot",
    platforms: [
        .macOS("14.2")
    ],
    products: [
        .executable(name: "RotApp", targets: ["RotApp"]),
        .library(name: "RotCore", targets: ["RotCore"]),
        .library(name: "RotPlatform", targets: ["RotPlatform"]),
        .library(name: "RotBrain", targets: ["RotBrain"]),
        .library(name: "RotContext", targets: ["RotContext"]),
        .library(name: "RotVoice", targets: ["RotVoice"]),
        .library(name: "RotVision", targets: ["RotVision"]),
        .library(name: "RotDrive", targets: ["RotDrive"]),
        .library(name: "RotUI", targets: ["RotUI"]),
        .library(name: "RotRuntime", targets: ["RotRuntime"])
    ],
    targets: [
        // Pure Foundation + CoreGraphics contracts (zero external deps).
        .target(
            name: "RotCore",
            path: "Packages/RotCore/Sources"
        ),
        // macOS system infrastructure: flock, Keychain, SQLite WAL+FTS5, UDS Sidecar, Diagnostics.
        .target(
            name: "RotPlatform",
            dependencies: ["RotCore"],
            path: "Packages/RotPlatform/Sources",
            linkerSettings: [
                .linkedLibrary("sqlite3")
            ]
        ),
        // Wave 1 parallel feature modules.
        .target(
            name: "RotBrain",
            dependencies: ["RotCore", "RotPlatform"],
            path: "Packages/RotBrain/Sources"
        ),
        .target(
            name: "RotContext",
            dependencies: ["RotCore", "RotPlatform"],
            path: "Packages/RotContext/Sources"
        ),
        .target(
            name: "RotVoice",
            dependencies: ["RotCore", "RotPlatform"],
            path: "Packages/RotVoice/Sources"
        ),
        .target(
            name: "RotVision",
            dependencies: ["RotCore"],
            path: "Packages/RotVision/Sources"
        ),
        .target(
            name: "RotDrive",
            dependencies: ["RotCore", "RotVision", "RotVoice"],
            path: "Packages/RotDrive/Sources"
        ),
        .target(
            name: "RotUI",
            dependencies: [
                "RotCore",
                "RotPlatform",
                "RotBrain",
                "RotContext",
                "RotVoice",
                "RotVision",
                "RotDrive"
            ],
            path: "Packages/RotUI/Sources"
        ),
        // Wires every module into one running app. Dependencies are injected so it can run headless.
        .target(
            name: "RotRuntime",
            dependencies: [
                "RotCore",
                "RotPlatform",
                "RotBrain",
                "RotContext",
                "RotVoice",
                "RotVision",
                "RotDrive",
                "RotUI"
            ],
            path: "Packages/RotRuntime/Sources"
        ),
        // Thin macOS .app shell. Viewer static assets are copied by Scripts/build-app.sh.
        .executableTarget(
            name: "RotApp",
            dependencies: [
                "RotCore",
                "RotPlatform",
                "RotBrain",
                "RotContext",
                "RotVoice",
                "RotVision",
                "RotDrive",
                "RotUI",
                "RotRuntime"
            ],
            path: "App",
            exclude: [
                "Info.plist",
                "Rot.entitlements",
                "Resources"
            ]
        ),
        // Test suites (Swift Testing).
        .testTarget(
            name: "RotCoreTests",
            dependencies: ["RotCore", "RotPlatform"],
            path: "Tests/RotCoreTests"
        ),
        .testTarget(
            name: "RotBrainTests",
            dependencies: ["RotCore", "RotPlatform", "RotBrain"],
            path: "Tests/RotBrainTests"
        ),
        .testTarget(
            name: "RotContextTests",
            dependencies: ["RotCore", "RotPlatform", "RotContext"],
            path: "Tests/RotContextTests"
        ),
        .testTarget(
            name: "RotVoiceTests",
            dependencies: ["RotCore", "RotPlatform", "RotVoice"],
            path: "Tests/RotVoiceTests"
        ),
        .testTarget(
            name: "RotVisionTests",
            dependencies: ["RotCore", "RotVision"],
            path: "Tests/RotVisionTests"
        ),
        .testTarget(
            name: "RotDriveTests",
            dependencies: ["RotCore", "RotVision", "RotVoice", "RotDrive"],
            path: "Tests/RotDriveTests"
        ),
        .testTarget(
            name: "RotUITests",
            dependencies: ["RotBrain", "RotCore", "RotUI"],
            path: "Tests/RotUITests"
        ),
        .testTarget(
            name: "RotRuntimeTests",
            dependencies: [
                "RotCore", "RotPlatform", "RotBrain", "RotContext", "RotVoice",
                "RotVision", "RotDrive", "RotUI", "RotRuntime"
            ],
            path: "Tests/RotRuntimeTests"
        )
    ],
    swiftLanguageModes: [.v6]
)
