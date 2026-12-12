// LocalAdminRoutes.swift

import BelfryIdentity
import BelfryProtocol
import Foundation
import HTTPCore

/// The local tier's pairing and device operations (`BelfryLocalAdmin`) over a `BelfryServer`.
enum LocalAdmin {
    /// Refuses an admin request unless it names `BelfryLocalAdmin.client`, carries no secret, and
    /// its process (the socket peer) doesn't descend from one of `provider`'s running `agent`
    /// terminals. Same-user processes can get around this (by detaching from their parent), so
    /// it keeps agents from approving by mistake; the code on the other device is the real check.
    static func check(client: String?, secret: String?, peerPID: Int32?, provider: any PTYProvider) async throws(PTYProviderError) {
        guard client == BelfryLocalAdmin.client else {
            throw .notPermitted("pairing, device changes and the web setup code need `belfry pair`, `belfry devices` or `belfry web setup-code` run by a person in a terminal (hand-offs `belfry handoff`)")
        }
        guard secret == nil else { throw .notPermitted("admin requests don't take a process secret") }
        guard let peerPID, peerPID > 0 else { throw .notPermitted("can't tell which process is asking") }
        let agents = await provider.terminals().filter { $0.state == .running && $0.purpose == .agent }
        let lineage = Set(ProcessAncestry.lineage(of: peerPID))
        if let agent = agents.first(where: { $0.pid.map(lineage.contains) == true }) {
            throw .notPermitted("a process inside agent terminal \(agent.id) can't pair, change devices, read the web setup code or hand off")
        }
    }

    static func pairing(_ api: BelfryServer?) throws(PTYProviderError) -> PairingCoordinator {
        guard let api else { throw .conflict("this server has no paired-device API") }
        guard let pairing = api.pairing else { throw .conflict("pairing is off on this server") }
        return pairing
    }

    static func state(_ pairing: PairingCoordinator) async -> LocalPairingState {
        await pairing.expireIfNeeded()
        let requests = await pairing.requests.sorted { $0.id < $1.id }.map {
            LocalPairingRequest(id: $0.id, deviceName: $0.deviceName, keyHash: $0.pin.hex, code: $0.code)
        }
        let pin = await pairing.pinRequest.map {
            LocalPINPairing(id: $0.id, deviceName: $0.deviceName, keyHash: $0.keyPin.hex, pin: $0.pin,
                            triesLeft: $0.triesLeft, pinsLeft: $0.pinsLeft)
        }
        return LocalPairingState(open: await pairing.isOpen, expiresAt: await pairing.windowExpiresAt, requests: requests,
                                 pin: pin)
    }

    /// The state once the window has closed or its waiting requests aren't `known`, or after
    /// `BelfryLocalAdmin.maxWaitSeconds` whatever it is.
    static func wait(_ pairing: PairingCoordinator, known: Set<String>, limit: Duration = .seconds(BelfryLocalAdmin.maxWaitSeconds))
        async -> LocalPairingState {
        let events = await pairing.events()
        let tracksPIN = known.contains { $0.hasPrefix(LocalPairingState.pinKnownPrefix) }
        func changed(_ state: LocalPairingState) -> Bool {
            !state.open || Set(tracksPIN ? state.waitKnown : state.requests.map(\.id)) != known
        }
        let now = await state(pairing)
        if changed(now) { return now }
        return await withTaskGroup(of: LocalPairingState?.self) { group in
            group.addTask {
                for await _ in events {
                    let next = await state(pairing)
                    if changed(next) { return next }
                }
                return nil
            }
            group.addTask {
                try? await Task.sleep(for: limit)
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            if let first { return first }
            return await state(pairing)
        }
    }

    static func device(_ device: PairedDevice) -> LocalDevice {
        LocalDevice(name: device.name, keyHash: device.pin.hex, pairedAt: device.pairedAt, lastConnectedAt: device.lastConnectedAt,
                    permissions: device.permissions.names)
    }

    static func devices(_ api: BelfryServer?) -> [LocalDevice] {
        (api?.devices.all() ?? []).sorted { $0.pairedAt < $1.pairedAt }.map(device)
    }

    static func setPermissions(_ api: BelfryServer?, keyHash: String, _ names: [String]) throws -> LocalDevice? {
        guard let api else { throw PTYProviderError.conflict("this server has no paired-device API") }
        let known = Set(DevicePermissions.named.map(\.name))
        if let unknown = names.first(where: { !known.contains($0) }) {
            throw PTYProviderError.invalidRequest("unknown permission \(unknown); one of \(DevicePermissions.named.map(\.name).joined(separator: ", "))")
        }
        guard let updated = try api.setPermissions(DevicePermissions(names: names), for: KeyPin(hex: keyHash)) else { return nil }
        BelfryServer.logger.notice("\(LogText.permissionsChanged(updated.name, pinHex: updated.pin.hex, to: updated.permissions.names), privacy: .public)")
        return device(updated)
    }

    /// False when `keyHash` isn't paired.
    static func unpair(_ api: BelfryServer?, keyHash: String) throws -> Bool {
        guard let api else { throw PTYProviderError.conflict("this server has no paired-device API") }
        let pin = KeyPin(hex: keyHash)
        guard let existing = api.devices.device(for: pin) else { return false }
        try api.unpair(pin)
        BelfryServer.logger.notice("\(LogText.unpaired(existing.name, pinHex: pin.hex), privacy: .public)")
        return true
    }

    static func noDevice(_ keyHash: String) throws -> HTTPResponse {
        try BelfryServer.json(ErrorBody(error: "no paired device \(keyHash.prefix(LogText.pinPrefixLength))"), status: .notFound)
    }
}
