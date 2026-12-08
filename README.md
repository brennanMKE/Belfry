# Belfry

![Belfry: a neon bell tower with bats and a terminal prompt, linked to a laptop](Artwork/readme-banner.png)

Where the bats live: a Swift package that serves terminals (PTYs) over a secure HTTP API, and
the client to reach them from another Mac. Its first consumer is
Batty, a macOS terminal multiplexer.

| Product | What it is |
|---|---|
| `BelfryProtocol` | REST models, the binary `StreamFrame` format, protocol version negotiation |
| `BelfryIdentity` | Key pins, pairing codes, paired devices and their permissions |
| `BelfryServer` | REST + WebSocket terminal streams on [PhotonHTTP](https://github.com/brennanMKE/PhotonHTTP), mutual TLS with self-signed, key-pinned certificates |
| `BelfryClient` | List, create, attach to (controller or read-only observer), detach from and end terminals on another Mac |

Belfry never spawns processes: terminals come from a `PTYProvider` the host app supplies.
Trust is key pinning: certificates are self-signed and only the peer's public-key hash is
trusted.

## Status

Early prototype. Server and client run end to end over mutual TLS with self-signed, key-pinned
identities against an in-process test provider. Pairing, discovery and the web UI are not built
yet. The contract Batty relies on is in [`docs/batty-integration.md`](docs/batty-integration.md). See [`docs/plan.md`](docs/plan.md) for the plan, decisions and phases.

## Requirements

macOS 15+, Swift 6.2 toolchain (Swift 6 language mode).

```bash
swift build
swift test
```

## Contributing

Agent and contributor guidance is in [`AGENTS.md`](AGENTS.md).
