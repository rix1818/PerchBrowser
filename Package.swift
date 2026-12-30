// swift-tools-version:5.9
import PackageDescription

// SwiftPM manifest so the app can be built from the command line (see Scripts/build-app.sh) without a full
// Xcode install. The Xcode project (PerchBrowser.xcodeproj) uses the very same sources.
let package = Package(
    name: "PerchBrowser",
    platforms: [.macOS("15.0")],
    targets: [
        .executableTarget(
            name: "PerchBrowser",
            path: "PerchBrowser",
            exclude: ["Info.plist", "PerchBrowser.entitlements", "Assets.xcassets", "AppIcon.icon", "AppIcon.icns", "Blocklists",
                      "Readability.js"]
        ),
        .testTarget(
            name: "PerchBrowserTests",
            dependencies: ["PerchBrowser"]
        ),
    ]
)
