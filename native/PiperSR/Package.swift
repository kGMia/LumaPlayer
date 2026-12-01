// swift-tools-version: 6.4
import PackageDescription
let package = Package(name:"PiperSRPrototype", platforms:[.macOS(.v15)],
    products:[.executable(name:"luma-piper-stream",targets:["PiperStream"])],
    dependencies:[.package(path:"../FSRCNNXMetal")],
    targets:[.target(name:"PiperSR"), .executableTarget(name:"PiperStream",dependencies:["PiperSR",.product(name:"FSRCNNXMetal",package:"FSRCNNXMetal")]), .testTarget(name:"PiperSRTests",dependencies:["PiperSR"])])
