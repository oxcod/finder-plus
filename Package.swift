// swift-tools-version: 6.0
import Foundation
import PackageDescription

let cltTestingPluginPath = "/Library/Developer/CommandLineTools/usr/lib/swift/host/plugins/testing"
let cltTestingPluginFlags: [SwiftSetting] = {
    let fm = FileManager.default
    guard fm.fileExists(atPath: cltTestingPluginPath),
          !fm.fileExists(atPath: "/Applications/Xcode.app") else {
        return []
    }
    return [
        .unsafeFlags([
            "-plugin-path",
            cltTestingPluginPath
        ])
    ]
}()

let package = Package(
    name: "FinderPlus",
    platforms: [
        .macOS(.v15)
    ],
    products: [
        .library(name: "FinderPlusCore", targets: ["FinderPlusCore"]),
        .library(name: "FinderPlusEngine", targets: ["FinderPlusEngine"]),
        .library(name: "FinderPlusOps", targets: ["FinderPlusOps"]),
        .library(name: "FinderPlusBrowserUI", targets: ["FinderPlusBrowserUI"]),
        .library(name: "FinderPlusChrome", targets: ["FinderPlusChrome"]),
        .executable(name: "FinderPlus", targets: ["FinderPlus"])
    ],
    targets: [
        // 1. Frozen Shared Contract Module (owned by architect)
        .target(
            name: "FinderPlusCore",
            path: "Sources/FinderPlusCore"
        ),

        // 2. High-Performance Darwin Filesystem, FSEvents, Search, Git & Volumes Engine (owned by engine)
        .target(
            name: "FinderPlusEngine",
            dependencies: ["FinderPlusCore"],
            path: "Sources/FinderPlusEngine"
        ),

        // 3. File Operations, Batch Rename, Archive, External Apps, Shelf & Finder Replacement (owned by ops)
        .target(
            name: "FinderPlusOps",
            dependencies: ["FinderPlusCore"],
            path: "Sources/FinderPlusOps"
        ),

        // 4. 120Hz AppKit Virtualized Browser Views, QuickLook, Thumbnails, Drag&Drop & Context Menus (owned by ui-browser)
        .target(
            name: "FinderPlusBrowserUI",
            dependencies: ["FinderPlusCore"],
            path: "Sources/FinderPlusBrowserUI"
        ),

        // 5. Multi-Pane Workspace Shell, Dual-Mode Address Bar, Sidebar, Command Palette & Sheets (owned by ui-shell)
        .target(
            name: "FinderPlusChrome",
            dependencies: [
                "FinderPlusCore",
                "FinderPlusBrowserUI"
            ],
            path: "Sources/FinderPlusChrome"
        ),

        // 6. Executable macOS App Entry, AppleEvents ('misc'/'mvis', 'aevt'/'odoc'), Global Hotkey & DI Wiring (owned by ui-shell)
        .executableTarget(
            name: "FinderPlus",
            dependencies: [
                "FinderPlusCore",
                "FinderPlusEngine",
                "FinderPlusOps",
                "FinderPlusBrowserUI",
                "FinderPlusChrome"
            ],
            path: "Sources/FinderPlusApp"
        ),

        // Unit Test Suites (Swift Testing `import Testing` — compatible with CommandLineTools Swift 6.4)
        .testTarget(
            name: "FinderPlusCoreTests",
            dependencies: ["FinderPlusCore"],
            path: "Tests/FinderPlusCoreTests",
            swiftSettings: cltTestingPluginFlags
        ),
        .testTarget(
            name: "FinderPlusEngineTests",
            dependencies: ["FinderPlusCore", "FinderPlusEngine"],
            path: "Tests/FinderPlusEngineTests",
            swiftSettings: cltTestingPluginFlags
        ),
        .testTarget(
            name: "FinderPlusOpsTests",
            dependencies: ["FinderPlusCore", "FinderPlusOps"],
            path: "Tests/FinderPlusOpsTests",
            swiftSettings: cltTestingPluginFlags
        )
    ]
)
