// swift-tools-version: 6.2
// Belfry: serves PTYs over a secure HTTP API (PhotonHTTP) and the client API used to reach them.

import PackageDescription

let package = Package(
    name: "Belfry",
    platforms: [.macOS(.v15)],
    products: [
        .library(name: "BelfryProtocol", targets: ["BelfryProtocol"]),
        .library(name: "BelfryIdentity", targets: ["BelfryIdentity"]),
        .library(name: "BelfryServer", targets: ["BelfryServer"]),
        .library(name: "BelfryClient", targets: ["BelfryClient"]),
        .library(name: "BelfryShell", targets: ["BelfryShell"]),
        .library(name: "BelfryWeb", targets: ["BelfryWeb"]),
        .library(name: "BelfryCLIKit", targets: ["BelfryCLIKit"]),
        .executable(name: "belfry-host", targets: ["belfry-host"]),
        .executable(name: "belfry", targets: ["belfry"]),
    ],
    dependencies: [
        // Move to the first published release tag once it is out.
        .package(url: "https://github.com/brennanMKE/PhotonHTTP.git", from: "0.0.2"),
    ],
    targets: [
        .target(name: "BelfryProtocol"),
        .target(name: "BelfryIdentity"),
        .target(
            name: "BelfryServer",
            dependencies: [
                "BelfryProtocol",
                "BelfryIdentity",
                .product(name: "HTTPCore", package: "PhotonHTTP"),
                .product(name: "HTTP1", package: "PhotonHTTP"),
                .product(name: "HTTPServer", package: "PhotonHTTP"),
                .product(name: "NetworkTransport", package: "PhotonHTTP"),
                .product(name: "Router", package: "PhotonHTTP"),
                .product(name: "WebSockets", package: "PhotonHTTP"),
            ]),
        .target(name: "BelfryClient", dependencies: ["BelfryProtocol", "BelfryIdentity"]),
        .target(name: "BelfryPTYShim"),
        // The one target that spawns processes; only belfry-host and tests use it.
        .target(name: "BelfryShell", dependencies: ["BelfryProtocol", "BelfryServer", "BelfryPTYShim"]),
        .target(
            name: "BelfryWeb",
            dependencies: [
                "BelfryProtocol",
                "BelfryServer",
                .product(name: "HTTPCore", package: "PhotonHTTP"),
                .product(name: "HTTP1", package: "PhotonHTTP"),
                .product(name: "HTTPServer", package: "PhotonHTTP"),
                .product(name: "NetworkTransport", package: "PhotonHTTP"),
                .product(name: "Router", package: "PhotonHTTP"),
                .product(name: "WebSockets", package: "PhotonHTTP"),
            ],
            resources: [.copy("Resources/web")]),
        // The agent CLI: talks only to a server's local tier, never spawns.
        .target(name: "BelfryCLIKit", dependencies: ["BelfryProtocol"]),
        .executableTarget(name: "belfry", dependencies: ["BelfryCLIKit"]),
        .executableTarget(name: "belfry-host", dependencies: ["BelfryClient", "BelfryProtocol", "BelfryServer", "BelfryShell", "BelfryWeb"]),
        .testTarget(
            name: "BelfryTests",
            dependencies: [
                "BelfryProtocol", "BelfryIdentity", "BelfryServer", "BelfryClient", "BelfryShell", "BelfryWeb", "BelfryCLIKit",
                .product(name: "HTTPCore", package: "PhotonHTTP"),
                .product(name: "NetworkTransport", package: "PhotonHTTP"),
            ]),
    ]
)
