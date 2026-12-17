// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "ProtonMailSwift",
    platforms: [.macOS(.v14)],
    targets: [
        // C declarations for the Go crypto core (crypto/, built by build.sh into .build/go).
        .target(
            name: "CProtonCrypto",
            path: "Sources/CProtonCrypto",
            linkerSettings: [
                .unsafeFlags(["-L.build/go", "-lprotoncrypto"]),
                .linkedFramework("Security"),
                .linkedFramework("CoreFoundation"),
                .linkedLibrary("resolv"),
            ]
        ),
        .executableTarget(
            name: "ProtonMail",
            dependencies: ["CProtonCrypto"],
            path: "Sources/ProtonMail"
        ),
    ]
)
