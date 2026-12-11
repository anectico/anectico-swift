// swift-tools-version:5.10

import Foundation
import PackageDescription

let testsPresent = FileManager.default.fileExists(
    atPath: URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Tests").path
)

let package = Package(
    name: "Anectico",
    platforms: [
        .iOS(.v15),
        .macOS(.v12),
    ],
    products: [
        .library(name: "Anectico", targets: ["Anectico"])
    ],
    targets: [
        .target(
            name: "AnecticoCrash",
            cSettings: testsPresent ? [.define("ANECTICO_CRASH_TESTING", .when(configuration: .debug))] : []
        ),
        .target(
            name: "Anectico",
            dependencies: ["AnecticoCrash"],
            resources: [.process("Resources/PrivacyInfo.xcprivacy")]
        ),
    ] + (testsPresent ? [
        .testTarget(
            name: "AnecticoTests",
            dependencies: ["Anectico"],
            resources: [.copy("Fixtures/testdata"), .copy("Fixtures/product-analytics")]
        ),
    ] : [])
)
