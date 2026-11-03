// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "TinycastHistoryNativeProof",
    platforms: [.macOS(.v15)],
    targets: [.testTarget(name: "TinycastHistoryNativeProofTests")],
    swiftLanguageModes: [.v5]
)
