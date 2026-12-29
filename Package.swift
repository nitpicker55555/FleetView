// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "FleetView",
    // iOS only for FleetViewClient, which the iPhone app (iOS/project.yml) builds from this
    // package; every other target is macOS-only in practice and is never built for iOS.
    platforms: [.macOS(.v14), .iOS("18.0")],   // a string: tools 5.9 has no `.v18`
    products: [
        .library(name: "FleetViewClient", targets: ["FleetViewClient"]),
    ],
    dependencies: [
        .package(url: "https://github.com/migueldeicaza/SwiftTerm", from: "1.2.0")
    ],
    targets: [
        // The audit engine is deliberately a separate, UI-free target: Foundation only, no SwiftUI,
        // no AppKit, no AppState. That keeps it unit-testable without launching an app, and enforces
        // the architectural rule that logging never reaches up into the view layer.
        .target(
            name: "FleetViewAudit",
            path: "Sources/FleetViewAudit"
        ),
        // The file window's logic that does not need a window: reading and writing text exactly,
        // the read-only git runner and its parsers, quick-open matching. Foundation only, like the
        // audit engine, so the test executable can exercise it without an app.
        .target(
            name: "FleetViewFiles",
            path: "Sources/FleetViewFiles"
        ),
        // The wire format between a FleetView and its clients — `/state` and the rest — shared by
        // the server that encodes it and the iPhone app that decodes it, so the two cannot drift.
        // Foundation only: it has to build for iOS.
        .target(
            name: "FleetViewClient",
            path: "Sources/FleetViewClient"
        ),
        // Paired devices and their tokens (`~/.fleetview/devices.json`), and the pairing code on
        // offer. Server side only; Foundation + CryptoKit, so the test executable covers it.
        .target(
            name: "FleetViewAuth",
            dependencies: ["FleetViewClient"],
            path: "Sources/FleetViewAuth"
        ),
        // The PTY bridge behind `/term` (Sources/FleetView/Remote/TermBridge.swift), in its own
        // target so the test executable can drive it against a SCRATCH tmux socket — the file lives
        // in Remote/ but is excluded from the app target and compiled here instead. macOS-only in
        // practice (PTYs are Darwin), never built for iOS.
        .target(
            name: "FleetViewTerm",
            path: "Sources/FleetView/Remote",
            sources: ["TermBridge.swift"]
        ),
        .executableTarget(
            name: "FleetView",
            dependencies: [
                .product(name: "SwiftTerm", package: "SwiftTerm"),
                "FleetViewAudit",
                "FleetViewAuth",
                "FleetViewClient",
                "FleetViewFiles",
                "FleetViewTerm",
            ],
            path: "Sources/FleetView",
            exclude: ["Remote/TermBridge.swift"]
        ),
        // Run with `swift run FleetViewAuditTests`.
        //
        // Not a `.testTarget`: this machine has Command Line Tools but no full Xcode, so SwiftPM
        // can reach neither XCTest nor swift-testing and `swift test` fails outright. The suite is
        // therefore a plain executable with a small XCTest-compatible shim (see TestHarness.swift),
        // which keeps the tests runnable here and one edit away from real XCTest later.
        .executableTarget(
            name: "FleetViewAuditTests",
            dependencies: ["FleetViewAudit", "FleetViewAuth", "FleetViewClient", "FleetViewFiles",
                           "FleetViewTerm"],
            path: "Tests/FleetViewAuditTests"
        ),
    ]
)
