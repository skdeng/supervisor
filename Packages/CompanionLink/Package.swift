// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "CompanionLink",
    platforms: [
        .macOS("26.0"),
        .iOS("18.0")
    ],
    products: [
        // Static, so the Mac bundle `make-app.sh` assembles carries it inside the executable
        // and needs no library copied beside it.
        .library(name: "CompanionLink", type: .static, targets: ["CompanionLink"]),
        // The iPhone app's side of the link, apart from its screens and its Keychain: kept
        // here so the Mac's `swift test` covers it. The Mac app does not link it.
        .library(name: "CompanionPhone", type: .static, targets: ["CompanionPhone"]),
        // A relay held in memory, for either app's tests. No app links it.
        .library(name: "CompanionLinkTesting", type: .static, targets: ["CompanionLinkTesting"])
    ],
    targets: [
        .target(name: "CompanionLink", path: "Sources/CompanionLink"),
        .target(name: "CompanionPhone", dependencies: ["CompanionLink"], path: "Sources/CompanionPhone"),
        .target(name: "CompanionLinkTesting", dependencies: ["CompanionLink"], path: "Sources/CompanionLinkTesting")
    ]
)
