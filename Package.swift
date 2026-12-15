// swift-tools-version: 5.10
// Ekran — a macOS display manager (virtual screens, HiDPI, DDC brightness, XDR, PIP, presets…).
//
// Module layout (dependency inversion):
//   EkranPrivate     C/ObjC shim around private macOS display APIs (dlsym / NSClassFromString, never hard-linked)
//   EkranCore        models, settings, AppState, service protocols, Services registry, utilities
//   Ekran<Feature>   one implementation module per service; each depends ONLY on EkranCore (+ EkranPrivate)
//   EkranMenuUI      menu bar popover UI        (depends only on EkranCore)
//   EkranSettingsUI  settings window UI         (depends only on EkranCore)
//   Ekran            executable: wiring, status item, windows, CLI client
import PackageDescription

let package = Package(
    name: "Ekran",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "Ekran", targets: ["Ekran"]),
    ],
    targets: [
        .target(
            name: "EkranPrivate",
            path: "Sources/EkranPrivate",
            linkerSettings: [
                .linkedFramework("Foundation"),
                .linkedFramework("CoreGraphics"),
                .linkedFramework("IOKit"),
            ]
        ),
        .target(
            name: "EkranCore",
            dependencies: ["EkranPrivate"],
            path: "Sources/EkranCore",
            linkerSettings: [.linkedFramework("ColorSync")]
        ),
        .target(name: "EkranDisplays", dependencies: ["EkranCore", "EkranPrivate"], path: "Sources/EkranDisplays"),
        .target(name: "EkranDDC", dependencies: ["EkranCore", "EkranPrivate"], path: "Sources/EkranDDC"),
        .target(name: "EkranVirtual", dependencies: ["EkranCore", "EkranPrivate"], path: "Sources/EkranVirtual"),
        .target(
            name: "EkranColor",
            dependencies: ["EkranCore", "EkranPrivate"],
            path: "Sources/EkranColor",
            linkerSettings: [.linkedFramework("Metal"), .linkedFramework("MetalKit"), .linkedFramework("ColorSync")]
        ),
        .target(name: "EkranBrightness", dependencies: ["EkranCore", "EkranPrivate"], path: "Sources/EkranBrightness"),
        .target(
            name: "EkranStream",
            dependencies: ["EkranCore", "EkranPrivate"],
            path: "Sources/EkranStream",
            linkerSettings: [
                .linkedFramework("ScreenCaptureKit"), .linkedFramework("CoreMedia"),
                .linkedFramework("CoreVideo"), .linkedFramework("AVFoundation"),
            ]
        ),
        .target(
            name: "EkranInput",
            dependencies: ["EkranCore", "EkranPrivate"],
            path: "Sources/EkranInput",
            linkerSettings: [.linkedFramework("Carbon"), .linkedFramework("CoreAudio"), .linkedFramework("ApplicationServices")]
        ),
        .target(
            name: "EkranAutomation",
            dependencies: ["EkranCore", "EkranPrivate"],
            path: "Sources/EkranAutomation",
            linkerSettings: [.linkedFramework("ServiceManagement")]
        ),
        .target(name: "EkranMenuUI", dependencies: ["EkranCore"], path: "Sources/EkranMenuUI"),
        .target(name: "EkranSettingsUI", dependencies: ["EkranCore"], path: "Sources/EkranSettingsUI"),
        .executableTarget(
            name: "Ekran",
            dependencies: [
                "EkranCore", "EkranPrivate", "EkranDisplays", "EkranDDC", "EkranVirtual", "EkranColor",
                "EkranBrightness", "EkranStream", "EkranInput", "EkranAutomation", "EkranMenuUI", "EkranSettingsUI",
            ],
            path: "Sources/Ekran"
        ),
    ]
)
