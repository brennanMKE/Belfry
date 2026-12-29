// swift-tools-version: 6.2
// Belfry: serves PTYs over a secure HTTP API (PhotonHTTP) and the client API used to reach them.

import PackageDescription

let package = Package(
    name: "Belfry",
    platforms: [.macOS(.v15)],
    products: [
        .library(name: "BelfryProtocol", targets: ["BelfryProtocol"]),
        .library(name: "BelfryIdentity", targets: ["BelfryIdentity"]),
        .library(name: "BelfryPAKE", targets: ["BelfryPAKE"]),
        .library(name: "BelfrySystem", targets: ["BelfrySystem"]),
        .library(name: "BelfryServer", targets: ["BelfryServer"]),
        .library(name: "BelfryClient", targets: ["BelfryClient"]),
        .library(name: "BelfryShell", targets: ["BelfryShell"]),
        .library(name: "BelfryWeb", targets: ["BelfryWeb"]),
        .library(name: "BelfryCLIKit", targets: ["BelfryCLIKit"]),
        .library(name: "BelfryAppKit", targets: ["BelfryAppKit"]),
        .executable(name: "belfry-host", targets: ["belfry-host"]),
        .executable(name: "belfry", targets: ["belfry"]),
        .executable(name: "belfry-host-beta", targets: ["belfry-host-beta"]),
        .executable(name: "belfry-beta", targets: ["belfry-beta"]),
    ],
    dependencies: [
        .package(url: "https://github.com/brennanMKE/PhotonHTTP.git", exact: "0.1.3"),
        // BelfryPAKE: SPAKE2+ on the BoringSSL that swift-crypto vendors (docs/design/pairing-pin.md).
        // Up to the next minor only: that BoringSSL module isn't swift-crypto API, so bumps are deliberate.
        .package(url: "https://github.com/apple/swift-crypto.git", .upToNextMinor(from: "5.2.0")),
    ],
    targets: [
        // CryptoKit on Apple platforms, swift-crypto (the same API) on Linux.
        .target(name: "BelfryProtocol",
                dependencies: [.product(name: "Crypto", package: "swift-crypto", condition: .when(platforms: [.linux]))]),
        .target(name: "BelfryIdentity",
                dependencies: ["BelfryProtocol", .product(name: "Crypto", package: "swift-crypto", condition: .when(platforms: [.linux]))]),
        // PIN pairing's PAKE. CryptoExtras is what builds swift-crypto's BoringSSL on Apple platforms too.
        .target(
            name: "BelfryPAKE",
            dependencies: [
                .product(name: "Crypto", package: "swift-crypto"),
                .product(name: "CryptoExtras", package: "swift-crypto"),
            ],
            swiftSettings: [.enableExperimentalFeature("CheckImplementationOnly")]),
        // Read-only host readers (CPU, memory, load, thermal, volumes); never spawns.
        .target(name: "BelfrySystem",
                dependencies: ["BelfryProtocol", .product(name: "Crypto", package: "swift-crypto", condition: .when(platforms: [.linux]))]),
        .target(
            name: "BelfryServer",
            dependencies: [
                "BelfryProtocol",
                "BelfryIdentity",
                "BelfryPAKE",
                "BelfrySystem",
                .product(name: "Crypto", package: "swift-crypto", condition: .when(platforms: [.linux])),
                .product(name: "CryptoExtras", package: "swift-crypto", condition: .when(platforms: [.linux])),
                .product(name: "HTTPCore", package: "PhotonHTTP"),
                .product(name: "HTTP1", package: "PhotonHTTP"),
                .product(name: "HTTPServer", package: "PhotonHTTP"),
                .product(name: "NetworkTransport", package: "PhotonHTTP"),
                .product(name: "Router", package: "PhotonHTTP"),
                .product(name: "WebSockets", package: "PhotonHTTP"),
            ]),
        .target(name: "BelfryClient", dependencies: ["BelfryProtocol", "BelfryIdentity", "BelfryPAKE"]),
        .target(name: "BelfryPTYShim"),
        // The one target that spawns processes; only belfry-host and tests use it.
        .target(name: "BelfryShell", dependencies: ["BelfryProtocol", "BelfryServer", "BelfryPTYShim"]),
        .target(
            name: "BelfryWeb",
            dependencies: [
                "BelfryProtocol",
                "BelfryServer",
                .product(name: "Crypto", package: "swift-crypto", condition: .when(platforms: [.linux])),
                .product(name: "HTTPCore", package: "PhotonHTTP"),
                .product(name: "HTTP1", package: "PhotonHTTP"),
                .product(name: "HTTPServer", package: "PhotonHTTP"),
                .product(name: "NetworkTransport", package: "PhotonHTTP"),
                .product(name: "Router", package: "PhotonHTTP"),
                .product(name: "WebSockets", package: "PhotonHTTP"),
            ],
            resources: [.copy("Resources/web")]),
        // The agent CLI: talks only to a server's local tier, never spawns.
        .target(
            name: "BelfryCLIKit",
            dependencies: [
                "BelfryProtocol",
                "BelfryIdentity",
                .product(name: "HTTPCore", package: "PhotonHTTP"),
                .product(name: "HTTPClient", package: "PhotonHTTP"),
                .product(name: "NetworkTransport", package: "PhotonHTTP"),
                .product(name: "WebSockets", package: "PhotonHTTP"),
            ]),
        // The CLI's verbs for another machine's server, as a paired device (issue 0143): BelfryClient,
        // so macOS only.
        .target(name: "BelfryRemoteCLI", dependencies: ["BelfryCLIKit", "BelfryClient", "BelfryIdentity", "BelfryProtocol"]),
        // The executables add BelfryShell for `server start`'s launchctl.
        .executableTarget(name: "belfry", dependencies: [
            "BelfryCLIKit", "BelfryShell", .target(name: "BelfryRemoteCLI", condition: .when(platforms: [.macOS])),
        ]),
        // Belfry.app's logic (App/): agent registration, data migration, status, update hand-off. macOS only.
        .target(name: "BelfryAppKit", dependencies: ["BelfryProtocol", "BelfryIdentity", "BelfryCLIKit"]),
        // The beta build of the CLI: the same code with `.beta` compiled in.
        .executableTarget(name: "belfry-beta", dependencies: [
            "BelfryCLIKit", "BelfryShell", .target(name: "BelfryRemoteCLI", condition: .when(platforms: [.macOS])),
        ]),
        // belfry-host's startup and server assembly, by variant; the executables only pick one.
        .target(name: "BelfryHost",
                dependencies: ["BelfryIdentity", "BelfryPAKE", "BelfryProtocol", "BelfryServer", "BelfryShell", "BelfrySystem", "BelfryWeb"]),
        .executableTarget(name: "belfry-host", dependencies: ["BelfryHost"]),
        .executableTarget(name: "belfry-host-beta", dependencies: ["BelfryHost"]),
        .testTarget(
            name: "BelfryTests",
            dependencies: [
                "BelfryProtocol", "BelfryIdentity", "BelfryPAKE", "BelfrySystem", "BelfryServer", "BelfryShell", "BelfryWeb", "BelfryCLIKit", "BelfryHost",
                // BelfryClient is URLSession with a SecIdentity: Apple platforms only. Off them, the
                // suites that reach a server through it are compiled out (issue 0103).
                .target(name: "BelfryClient", condition: .when(platforms: [.macOS])),
                .target(name: "BelfryAppKit", condition: .when(platforms: [.macOS])),
                .target(name: "BelfryRemoteCLI", condition: .when(platforms: [.macOS])),
                .product(name: "Crypto", package: "swift-crypto", condition: .when(platforms: [.linux])),
                .product(name: "HTTPCore", package: "PhotonHTTP"),
                .product(name: "HTTPClient", package: "PhotonHTTP"),
                .product(name: "NetworkTransport", package: "PhotonHTTP"),
                // A stub TLS server for PIN pairing tests (a pre-0101 server, a tampering server).
                .product(name: "HTTP1", package: "PhotonHTTP"),
                .product(name: "HTTPServer", package: "PhotonHTTP"),
                .product(name: "Router", package: "PhotonHTTP"),
            ]),
    ]
)
