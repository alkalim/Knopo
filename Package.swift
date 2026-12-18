// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Knopo",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "KnopoCore", targets: ["KnopoCore"]),
        .executable(name: "Knopo", targets: ["Knopo"]),
    ],
    dependencies: [
        .package(url: "https://github.com/groue/GRDB.swift.git", from: "7.0.0"),
    ],
    targets: [
        .binaryTarget(
            name: "onnxruntime",
            url: "https://github.com/readdle/swift-onnxruntime/releases/download/1.20.1/onnxruntime-1.20.1-xcframework.zip",
            checksum: "31017531ebb064f1903a73ca5d55597ac49b6ae32360eb2482fb2f435342fdad"),
        .binaryTarget(
            name: "Sentencepiece",
            url: "https://github.com/jkrukowski/swift-sentencepiece/releases/download/0.0.5/sentencepiece.xcframework.zip",
            checksum: "4b3b3fefc5ce55edd9fa8b0133b1027db19d3c2b27c63e993727aebe2b3545a8"),
        .target(name: "E5Runtime", dependencies: ["onnxruntime", "Sentencepiece"]),
        .target(
            name: "KnopoCore",
            dependencies: [.product(name: "GRDB", package: "GRDB.swift")],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .executableTarget(
            name: "Knopo",
            dependencies: ["KnopoCore", "E5Runtime"],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .testTarget(
            name: "KnopoCoreTests",
            dependencies: ["KnopoCore"],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .testTarget(
            name: "KnopoTests",
            dependencies: ["Knopo", "KnopoCore"],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
    ],
    cxxLanguageStandard: .cxx17
)
