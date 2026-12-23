// swift-tools-version: 5.9

import PackageDescription
import Foundation

// The regular suite includes DEBUG-only UI fixtures. This explicit mode runs
// the optimized reader, reconnect and image gallery contracts without compiling those
// development harnesses.
// Product sources, compiler settings and ordinary full-suite coverage are unchanged.
let productionViewportChecks = ProcessInfo.processInfo.environment["NATIVE_PRODUCTION_VIEWPORT_CHECKS"] == "1"

let package = Package(
    name: "SynologyChatNative",
    defaultLocalization: "en",
    platforms: [
        .macOS(.v13)
    ],
    products: [
        .executable(name: "SynologyChatNative", targets: ["SynologyChatNative"])
    ],
    dependencies: [
        .package(url: "https://github.com/jedisct1/swift-sodium.git", exact: "0.11.0")
    ],
    targets: [
        .executableTarget(
            name: "SynologyChatNative",
            dependencies: [.product(name: "Sodium", package: "swift-sodium")],
            path: "Sources/SynologyChatNative",
            resources: [.process("Resources")],
            // Optimized builds are made for size. That is also what starts fastest: less code to load.
            swiftSettings: [.unsafeFlags(["-Osize"], .when(configuration: .release))],
            linkerSettings: [.unsafeFlags(["-Xlinker", "-dead_strip"], .when(configuration: .release))]
        ),
        .testTarget(
            name: "SynologyChatNativeTests",
            dependencies: ["SynologyChatNative"],
            path: "Tests/SynologyChatNativeTests",
            sources: productionViewportChecks ? ["NativeProductionViewportTests.swift", "NativeProductionRichViewportTests.swift", "NativeProductionEnvironmentTests.swift", "NativeChatAppConfigurationTests.swift", "NativeInterfaceLanguageTests.swift", "NativeDesktopPreferencesTests.swift", "NativeTimelineViewportTests.swift", "ChatTransferErrorLocalizationTests.swift", "ChatTimelineHistoryTests.swift", "ChatMainHistoryRefreshTests.swift", "ChatMainReconnectHistoryTests.swift", "ChatExplicitReconnectTests.swift", "ChatThreadHistoryTests.swift", "ChatMessageEditBaselineTests.swift", "ChatMessageEditConflictTests.swift", "ChatImageHistoryTests.swift", "TemporaryPreferences.swift", "SessionTestServer.swift", "NativeUnreadOpeningTests.swift", "NativeHistoryScrollingTests.swift", "NativeLongAbsenceTests.swift", "NativeListEndObserverTests.swift"] : nil,
            resources: [.copy("Fixtures")]
        )
    ]
)
