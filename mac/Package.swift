// swift-tools-version: 5.10
import PackageDescription

// Built by scripts/build.sh, which compiles the Rust core first and wraps the result in Keys.app.
let core = "\(Context.packageDirectory)/target/release/libkeys_core.a"
let audit = Context.environment["KEYS_AUDIT"] == "1"

let package = Package(
    name: "Keys",
    platforms: [.macOS(.v14)],
    targets: [
        .target(name: "CKeys", linkerSettings: [
            .unsafeFlags([core]),
            .linkedFramework("Security"), .linkedFramework("SystemConfiguration"), .linkedFramework("CoreFoundation"),
        ]),
        .target(name: "KeysUI", dependencies: ["CKeys"], resources: [.copy("Resources")],
                swiftSettings: audit ? [.define("KEYS_AUDIT")] : []),
        .executableTarget(name: "Keys", dependencies: ["KeysUI"]),
        .testTarget(name: "KeysUITests", dependencies: ["KeysUI"]),
    ],
    swiftLanguageVersions: [.v5]
)
