// swift-tools-version: 6.2
import PackageDescription

// Fork: exclude the upstream SDKs even if an older .build directory still contains their modules.
// Backports can opt into compiling the adapters separately from the runtime feature switches.
let includeUpstreamSDKs = false
let upstreamPackages: [Package.Dependency] = includeUpstreamSDKs ? [
    // In-app auto-updates (appcast + EdDSA-signed downloads). 2.9.4 fixes the update window opening
    // behind other apps for menu-bar (dockless) apps (sparkle-project/Sparkle#2889).
    .package(url: "https://github.com/sparkle-project/Sparkle", from: "2.9.4"),
    // Anonymous usage analytics and mandatory crash reporting (official first-party Swift SDK).
    .package(url: "https://github.com/PostHog/posthog-ios.git", from: "3.62.0")
] : []
let upstreamProducts: [Target.Dependency] = includeUpstreamSDKs ? [
    .product(name: "Sparkle", package: "Sparkle"),
    .product(name: "PostHog", package: "posthog-ios")
] : []
let upstreamFlags: [SwiftSetting] = includeUpstreamSDKs ? [.define("HOPUSAGE_UPSTREAM_SDKS")] : []

let package = Package(
    name: "OpenUsage",
    platforms: [
        .macOS(.v15)
    ],
    products: [
        .executable(name: "OpenUsage", targets: ["OpenUsageApp"]),
        .executable(name: "openusage-cli", targets: ["OpenUsageCLI"])
    ],
    dependencies: [
        // The de-facto standard recorder + global hotkey for Mac apps (System Settings-style field).
        .package(url: "https://github.com/sindresorhus/KeyboardShortcuts", from: "3.0.1")
    ] + upstreamPackages,
    targets: [
        .target(
            name: "OpenUsage",
            dependencies: [
                .product(name: "KeyboardShortcuts", package: "KeyboardShortcuts")
            ] + upstreamProducts,
            path: "Sources/OpenUsage",
            resources: [
                .copy("Resources/ProviderIcons"),
                .copy("Resources/pricing_supplement.json"),
                .copy("Resources/pricing_litellm_snapshot.json"),
                .copy("Resources/pricing_models_dev_snapshot.json")
            ],
            swiftSettings: [
                .swiftLanguageMode(.v6)
            ] + upstreamFlags
        ),
        .executableTarget(
            name: "OpenUsageApp",
            dependencies: ["OpenUsage"],
            path: "Sources/OpenUsageApp",
            swiftSettings: [
                .swiftLanguageMode(.v6)
            ]
        ),
        .executableTarget(
            name: "OpenUsageCLI",
            dependencies: ["OpenUsage"],
            path: "Sources/OpenUsageCLI",
            swiftSettings: [
                .swiftLanguageMode(.v6)
            ]
        ),
        .testTarget(
            name: "OpenUsageTests",
            dependencies: ["OpenUsage"],
            path: "Tests/OpenUsageTests",
            swiftSettings: [
                .swiftLanguageMode(.v6)
            ]
        ),
        .testTarget(
            name: "OpenUsageCLITests",
            dependencies: ["OpenUsageCLI"],
            path: "Tests/OpenUsageCLITests",
            swiftSettings: [
                .swiftLanguageMode(.v6)
            ]
        )
    ]
)
