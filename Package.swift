// swift-tools-version: 6.0

import PackageDescription

let ime = "Features/Speech/IME"
let featureModules: [Target.Dependency] = [
    "UntitledFeatureCapture",
    "UntitledFeatureSharing",
    "UntitledFeatureSpeech",
    "UntitledFeatureProxy",
    "UntitledFeatureMusic",
]

let package = Package(
    name: "Untitled",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "Untitled", targets: ["Untitled"]),
        .library(name: "UntitledComposition", type: .static, targets: ["UntitledComposition"]),
        .executable(name: "UntitledDictationInputMethod", targets: ["UntitledDictationInputMethod"]),
    ],
    targets: [
        .target(name: "UntitledCore", path: "Sources/UntitledCore"),
        .target(name: "UntitledFeatureCapture", dependencies: ["UntitledCore"], path: "Features/Screenshot/Sources"),
        .target(
            name: "UntitledFeatureSharing",
            dependencies: ["UntitledCore"],
            path: "Features",
            exclude: [
                "Screenshot",
                "Speech",
                "Proxy",
                "Music",
                "PeripheralSharing/README.md",
                "PeripheralSharing/Tools",
                "WirelessMicrophone/README.md",
                "WirelessMicrophone/Tools",
            ],
            sources: ["PeripheralSharing/Sources", "WirelessMicrophone/Sources"]
        ),
        .target(name: "UntitledFeatureSpeech", dependencies: ["UntitledCore"], path: "Features/Speech/Sources"),
        .target(name: "UntitledFeatureProxy", dependencies: ["UntitledCore"], path: "Features/Proxy/Sources"),
        .target(name: "UntitledFeatureMusic", dependencies: ["UntitledCore"], path: "Features/Music/Sources"),
        .target(name: "UntitledComposition", dependencies: ["UntitledCore"] + featureModules, path: "Sources/UntitledApp"),
        .executableTarget(name: "Untitled", dependencies: ["UntitledComposition"], path: "Sources/UntitledEntry"),

        // The experimental input method and its regression fixtures are not
        // dependencies of the normal app or the production speech module.
        .target(name: "DictationIMEKit", path: ime + "/DictationIMEKit"),
        .executableTarget(name: "UntitledDictationInputMethod", dependencies: ["DictationIMEKit"], path: ime + "/Application"),
        .testTarget(
            name: "UntitledTests",
            dependencies: ["UntitledCore"] + featureModules + ["UntitledComposition", "DictationIMEKit"]
        ),
    ]
)
