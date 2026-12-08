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
    ],
    dependencies: [
        // Move to the first published release tag once it is out.
        .package(url: "https://github.com/brennanMKE/PhotonHTTP.git", from: "0.0.1"),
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
        .testTarget(
            name: "BelfryTests",
            dependencies: [
                "BelfryProtocol", "BelfryIdentity", "BelfryServer", "BelfryClient",
                .product(name: "NetworkTransport", package: "PhotonHTTP"),
            ]),
    ]
)
