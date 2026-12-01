// swift-tools-version: 5.10
import PackageDescription

let package = Package(
    name: "AppLock",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .library(name: "AppLockCore", targets: ["AppLockCore"]),
        .executable(name: "AppLockStub", targets: ["AppLockStub"]),
        .executable(name: "AppLock", targets: ["AppLockApp"])
    ],
    targets: [
        .target(
            name: "AppLockCore",
            dependencies: [],
            path: "Sources/AppLockCore"
        ),
        .executableTarget(
            name: "AppLockStub",
            dependencies: [],
            path: "Sources/AppLockStub"
        ),
        .executableTarget(
            name: "AppLockApp",
            dependencies: ["AppLockCore"],
            path: "Sources/AppLockApp"
        ),
        .testTarget(
            name: "AppLockCoreTests",
            dependencies: ["AppLockCore"],
            path: "Tests/AppLockCoreTests"
        )
    ]
)
