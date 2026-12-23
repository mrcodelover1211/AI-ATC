// swift-tools-version: 5.9

import PackageDescription
import AppleProductTypes

let package = Package(
    name: "AI ATC",
    platforms: [
        .iOS("17.0")
    ],
    products: [
        .iOSApplication(
            name: "AI ATC",
            targets: ["AppModule"],
            bundleIdentifier: "com.zaknitchor.aiatc",
            displayVersion: "1.0",
            bundleVersion: "1",
            appIcon: .placeholder(icon: .plane),
            supportedDeviceFamilies: [
                .pad,
                .phone
            ],
            supportedInterfaceOrientations: [
                .portrait,
                .landscapeRight,
                .landscapeLeft,
                .portraitUpsideDown(.when(deviceFamilies: [.pad]))
            ],
            capabilities: [
                .microphone(purposeString: "The microphone is your radio: you talk to ATC with it."),
                .speechRecognition(purposeString: "Speech recognition turns your radio calls into text for the AI controller.")
            ]
        )
    ],
    targets: [
        .executableTarget(
            name: "AppModule",
            path: "."
        )
    ]
)
