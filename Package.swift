// swift-tools-version:5.9
import PackageDescription

var targets: [Target] = [
    // Everything except the window. It also compiles on Linux, where it is tested against a server in a container
    .target(name: "DeployCore"),
    .executableTarget(name: "container-deploy-cli", dependencies: ["DeployCore"]),
    .testTarget(name: "DeployCoreTests", dependencies: ["DeployCore"]),
]
#if os(macOS)
targets.append(.executableTarget(name: "ContainerDeploy", dependencies: ["DeployCore"]))
#endif

let package = Package(name: "ContainerDeploy", platforms: [.macOS(.v14)], targets: targets)
