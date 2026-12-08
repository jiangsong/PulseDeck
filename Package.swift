// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "PulseDeck",
    platforms: [.macOS(.v13)],
    products: [
        .executable(name: "PulseDeck", targets: ["PulseDeck"]),
        .executable(name: "PulseDeckAlerts", targets: ["PulseDeckAlerts"]),
        .executable(name: "PulseDeckPacketStats", targets: ["PulseDeckPacketStats"])
    ],
    targets: [
        .target(name: "Telemetry", linkerSettings: [.linkedFramework("IOKit"), .linkedFramework("CoreFoundation"), .linkedLibrary("pcap")]),
        .target(name: "NotificationDelivery"),
        .executableTarget(name: "PulseDeck", dependencies: ["Telemetry", "NotificationDelivery"],
                          resources: [.copy("CityDirectory"), .copy("IPCountry"), .copy("WorldMap")]),
        .testTarget(name: "SpaceManagementTests", dependencies: ["PulseDeck"]),
        .testTarget(name: "ImageToolsTests", dependencies: ["PulseDeck"]),
        .executableTarget(name: "PulseDeckAlerts", dependencies: ["NotificationDelivery"]),
        .executableTarget(name: "PulseDeckPacketStats", dependencies: ["Telemetry"])
    ]
)
