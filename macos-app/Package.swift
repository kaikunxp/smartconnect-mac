// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "SmartConnectMac",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .executable(name: "SmartConnectMac", targets: ["SmartConnectMac"]),
        .executable(name: "smartconnect-ble", targets: ["SmartConnectBLE"]),
        .executable(name: "smartconnect-crosscontrol", targets: ["SmartConnectCrossControl"])
    ],
    targets: [
        .executableTarget(
            name: "SmartConnectMac",
            path: "Sources/SmartConnectMac",
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("SwiftUI"),
                .linkedFramework("UserNotifications"),
                .linkedFramework("CoreBluetooth"),
                .linkedFramework("IOBluetooth"),
                .linkedFramework("WebKit"),
                .linkedFramework("ServiceManagement")
            ]
        ),
        .executableTarget(
            name: "SmartConnectBLE",
            path: "Sources/SmartConnectBLE",
            linkerSettings: [
                .linkedFramework("CoreBluetooth"),
                .linkedFramework("CryptoKit")
            ]
        ),
        .executableTarget(
            name: "SmartConnectCrossControl",
            path: "Sources/SmartConnectCrossControl",
            linkerSettings: [
                .linkedFramework("CoreGraphics"),
                .linkedFramework("ApplicationServices")
            ]
        )
    ]
)
