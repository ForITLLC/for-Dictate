// swift-tools-version: 6.0
import PackageDescription
let package = Package(name: "DictateReplay", platforms: [.macOS(.v14)],
    dependencies: [.package(url: "https://github.com/FluidInference/FluidAudio",revision: "5be40c5efd544dfa8dcc6feea22c8068e5a10763")],
    targets: [.executableTarget(name:"DictateReplay",dependencies:[.product(name:"FluidAudio",package:"FluidAudio")],
        swiftSettings:[.define("CANDIDATE"),.swiftLanguageMode(.v5)])])
