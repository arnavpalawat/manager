// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Manager",
    platforms: [.macOS(.v14)],
    dependencies: [
        .package(url: "https://github.com/migueldeicaza/SwiftTerm", from: "1.99.6"),
    ],
    targets: [
        // Pure logic (no AppKit): layout tree, parsers, rules, stores. Unit-tested.
        .target(name: "ManagerKit"),
        // AppKit application shell.
        .executableTarget(name: "Manager", dependencies: [
            "ManagerKit",
            .product(name: "SwiftTerm", package: "SwiftTerm"),
        ]),
        .testTarget(name: "ManagerKitTests", dependencies: ["ManagerKit"]),
    ],
    swiftLanguageModes: [.v5]
)
