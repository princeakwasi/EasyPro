// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "EasyWorshipClone",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .executable(name: "EasyWorshipClone", targets: ["EasyWorshipClone"])
    ],
    targets: [
        // Thin C wrapper around the NDI SDK's C API (headers only — the actual libndi.dylib
        // is resolved at link time from /usr/local/lib during development, and copied into
        // the .app bundle's Frameworks folder by package_app.sh for distribution, since its
        // install name is already "@rpath/libndi.dylib" and needs no rewriting).
        .systemLibrary(
            name: "CNDI",
            path: "Sources/CNDI"
        ),
        .executableTarget(
            name: "EasyWorshipClone",
            dependencies: ["CNDI"],
            path: "Sources/EasyWorshipClone",
            resources: [
                .copy("Resources/kjv.json"),
                // Private copy, not on GitHub: © Bible Society of Ghana.
                .copy("Resources/ga2020-private.json"),
                // Private copies, not on GitHub: © Biblica (NIV) and © Thomas Nelson (NKJV).
                .copy("Resources/niv2011-private.json"),
                .copy("Resources/nkjv1982-private.json")
            ],
            linkerSettings: [
                .unsafeFlags([
                    "-L/usr/local/lib",
                    "-Xlinker", "-rpath", "-Xlinker", "/usr/local/lib"
                ])
            ]
        )
    ]
)
