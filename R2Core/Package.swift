// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "R2Core",
    platforms: [.iOS(.v16), .macOS(.v13)],
    products: [
        .library(name: "R2Core", targets: ["R2Core"])
    ],
    targets: [
        .target(
            name: "R2Core",
            path: "Sources/R2Core",
            linkerSettings: [
                .linkedLibrary("sqlite3", .when(platforms: [.iOS, .macOS]))
            ]
        ),
        .testTarget(
            name: "R2CoreTests",
            dependencies: ["R2Core"],
            path: "Tests/R2CoreTests"
        )
    ]
)
