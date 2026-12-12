// PINPairingTests.swift

// Not @testable: BelfryPAKE's internal import of BoringSSL would then load here, and on Linux its
// headers clash with OpenSSL's, which NetworkTransport brings in.
import BelfryPAKE
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import Foundation
import Testing

/// RFC 9383 Appendix C, P256-SHA256-HKDF-SHA256-HMAC-SHA256 (w0 and w1 are given directly).
@Suite struct SPAKE2PlusVectorTests {
    let context = Data("SPAKE2+-P256-SHA256-HKDF-SHA256-HMAC-SHA256 Test Vectors".utf8)
    let idProver = Data("client".utf8)
    let idVerifier = Data("server".utf8)
    let w0 = Data(hex: "bb8e1bbcf3c48f62c08db243652ae55d3e5586053fca77102994f23ad95491b3")
    let w1 = Data(hex: "7e945f34d78785b8a3ef44d0df5a1a97d6b3b460409a345ca7830387a74b1dba")
    let l = Data(hex: "04eb7c9db3d9a9eb1f8adab81b5794c1f13ae3e225efbe91ea487425854c7fc00f00bfedcbd09b2400142d40a14f2064ef31dfaa903b91d1faea7093d835966efd")
    let x = Data(hex: "d1232c8e8693d02368976c174e2088851b8365d0d79a9eee709c6a05a2fad539")
    let shareP = Data(hex: "04ef3bd051bf78a2234ec0df197f7828060fe9856503579bb1733009042c15c0c1de127727f418b5966afadfdd95a6e4591d171056b333dab97a79c7193e341727")
    let y = Data(hex: "717a72348a182085109c8d3917d6c43d59b224dc6a7fc4f0483232fa6516d8b3")
    let shareV = Data(hex: "04c0f65da0d11927bdf5d560c69e1d7d939a05b0e88291887d679fcadea75810fb5cc1ca7494db39e82ff2f50665255d76173e09986ab46742c798a9a68437b048")
    let z = Data(hex: "04bbfce7dd7f277819c8da21544afb7964705569bdf12fb92aa388059408d50091a0c5f1d3127f56813b5337f9e4e67e2ca633117a4fbd559946ab474356c41839")
    let v = Data(hex: "0458bf27c6bca011c9ce1930e8984a797a3419797b936629a5a937cf2f11c8b9514b82b993da8a46e664f23db7c01edc87faa530db01c2ee405230b18997f16b68")
    let tt = Data(hex: """
        38000000000000005350414b45322b2d503235362d5348413235362d484b4446\
        2d5348413235362d484d41432d534841323536205465737420566563746f7273\
        0600000000000000636c69656e74060000000000000073657276657241000000\
        0000000004886e2f97ace46e55ba9dd7242579f2993b64e16ef3dcab95afd497\
        333d8fa12f5ff355163e43ce224e0b0e65ff02ac8e5c7be09419c785e0ca547d\
        55a12e2d20410000000000000004d8bbd6c639c62937b04d997f38c3770719c6\
        29d7014d49a24b4f98baa1292b4907d60aa6bfade45008a636337f5168c64d9b\
        d36034808cd564490b1e656edbe7410000000000000004ef3bd051bf78a2234e\
        c0df197f7828060fe9856503579bb1733009042c15c0c1de127727f418b5966a\
        fadfdd95a6e4591d171056b333dab97a79c7193e341727410000000000000004\
        c0f65da0d11927bdf5d560c69e1d7d939a05b0e88291887d679fcadea75810fb\
        5cc1ca7494db39e82ff2f50665255d76173e09986ab46742c798a9a68437b048\
        410000000000000004bbfce7dd7f277819c8da21544afb7964705569bdf12fb9\
        2aa388059408d50091a0c5f1d3127f56813b5337f9e4e67e2ca633117a4fbd55\
        9946ab474356c4183941000000000000000458bf27c6bca011c9ce1930e8984a\
        797a3419797b936629a5a937cf2f11c8b9514b82b993da8a46e664f23db7c01e\
        dc87faa530db01c2ee405230b18997f16b682000000000000000bb8e1bbcf3c4\
        8f62c08db243652ae55d3e5586053fca77102994f23ad95491b3
        """)
    let kMain = Data(hex: "4c59e1ccf2cfb961aa31bd9434478a1089b56cd11542f53d3576fb6c2a438a29")
    let kConfirmP = Data(hex: "871ae3f7b78445e34438fb284504240239031c39d80ac23eb5ab9be5ad6db58a")
    let kConfirmV = Data(hex: "ccd53c7c1fa37b64a462b40db8be101cedcf838950162902054e644b400f1680")
    let confirmP = Data(hex: "926cc713504b9b4d76c9162ded04b5493e89109f6d89462cd33adc46fda27527")
    let confirmV = Data(hex: "9747bcc4f8fe9f63defee53ac9b07876d907d55047e6ff2def2e7529089d3e68")
    let kShared = Data(hex: "0c5f8ccd1413423a54f6c1fb26ff01534a87f893779c6e68666d772bfd91f3e7")

    @Test func registrationRecordAndShares() throws {
        #expect(try SPAKE2Plus.registrationRecord(w1: w1) == l)
        #expect(try SPAKE2Plus.proverShare(x: x, w0: w0) == shareP)
        #expect(try SPAKE2Plus.verifierShare(y: y, w0: w0) == shareV)
    }

    @Test func bothSidesComputeTheVectorsZAndV() throws {
        let prover = try SPAKE2Plus.proverSecrets(x: x, w0: w0, w1: w1, shareV: shareV)
        let verifier = try SPAKE2Plus.verifierSecrets(y: y, w0: w0, registrationRecord: l, shareP: shareP)
        #expect(prover.z == z && prover.v == v)
        #expect(verifier.z == z && verifier.v == v)
    }

    @Test func transcriptAndKeySchedule() throws {
        let transcript = try SPAKE2Plus.transcript(context: context, idProver: idProver, idVerifier: idVerifier,
                                                   shareP: shareP, shareV: shareV, z: z, v: v, w0: w0)
        #expect(transcript == tt)
        let keys = SPAKE2Plus.keySchedule(transcript: transcript, shareP: shareP, shareV: shareV)
        #expect(keys.main == kMain)
        #expect(keys.confirmP.withUnsafeBytes { Data($0) } == kConfirmP)
        #expect(keys.confirmV.withUnsafeBytes { Data($0) } == kConfirmV)
        #expect(keys.proverConfirmation == confirmP)
        #expect(keys.verifierConfirmation == confirmV)
        #expect(keys.shared.withUnsafeBytes { Data($0) } == kShared)
    }

    @Test func rejectsSharesThatAreNotValidPoints() throws {
        var offCurve = shareV
        offCurve[64] ^= 0x01
        let compressed = Data(hex: "02886e2f97ace46e55ba9dd7242579f2993b64e16ef3dcab95afd497333d8fa12f")
        for bad in [offCurve, Data([0x00]), compressed, Data(count: 65), Data(shareV.prefix(64))] {
            #expect(throws: SPAKE2Plus.Failure.invalidPoint) {
                try SPAKE2Plus.proverSecrets(x: x, w0: w0, w1: w1, shareV: bad)
            }
        }
    }

    @Test func rejectsTheShareThatUnblindsToTheIdentity() throws {
        // With w0 = 1, a share equal to N makes Y - w0*N the identity, which a peer must never force.
        let one = Data(repeating: 0, count: 31) + Data([1])
        let uncompressedN = Data(hex: "04d8bbd6c639c62937b04d997f38c3770719c629d7014d49a24b4f98baa1292b4907d60aa6bfade45008a636337f5168c64d9bd36034808cd564490b1e656edbe7")
        #expect(throws: SPAKE2Plus.Failure.invalidPoint) {
            try SPAKE2Plus.proverSecrets(x: x, w0: one, w1: w1, shareV: uncompressedN)
        }
    }

    @Test func rejectsOutOfRangeScalars() {
        let order = Data(hex: "ffffffff00000000ffffffffffffffffbce6faada7179e84f3b9cac2fc632551")
        for bad in [Data(count: 32), order, Data(count: 31)] {
            #expect(throws: SPAKE2Plus.Failure.invalidScalar) { try SPAKE2Plus.proverShare(x: bad, w0: w0) }
        }
    }
}

@Suite struct PINPairingTests {
    let clientKey = P256.Signing.PrivateKey().publicKey.x963Representation
    let serverKey = P256.Signing.PrivateKey().publicKey.x963Representation

    func context(client: Data? = nil, server: Data? = nil, serverName: String = "studio",
                 pairingID: String = "6F1C2B0A-pairing") throws -> PINPairing.Context {
        try PINPairing.Context(clientPublicKey: client ?? clientKey, serverPublicKey: server ?? serverKey,
                               serverName: serverName, pairingID: pairingID)
    }

    @Test func rightPINPairsAndBothSidesDeriveTheSameKeys() throws {
        let pin = PINPairing.makePIN()
        let client = try PINPairing.Client(pin: pin, context: context())
        let server = try PINPairing.Server(pin: pin, context: context(), clientShare: client.share)
        let finished = try client.finish(serverShare: server.share, serverConfirmation: server.confirmation)
        let serverKey = try server.verify(clientConfirmation: finished.confirmation)
        #expect(finished.sharedKey == serverKey)
        #expect(client.share.count == PINPairing.shareLength && server.share.count == PINPairing.shareLength)
        #expect(server.confirmation.count == PINPairing.confirmationLength)
        #expect(finished.confirmation.count == PINPairing.confirmationLength)
        let keys = try client.keys(serverShare: server.share)
        #expect(keys.verifierConfirmation == server.confirmation)
    }

    @Test func wrongPINFailsOnBothSides() throws {
        let client = try PINPairing.Client(pin: "1234", context: context())
        let server = try PINPairing.Server(pin: "1235", context: context(), clientShare: client.share)
        #expect(throws: PINPairing.Error.confirmationFailed) {
            try client.finish(serverShare: server.share, serverConfirmation: server.confirmation)
        }
        // A client that ignores the server's confirmation still can't get past the server.
        let forged = try client.keys(serverShare: server.share).proverConfirmation
        #expect(throws: PINPairing.Error.confirmationFailed) { try server.verify(clientConfirmation: forged) }
    }

    /// A machine in the middle terminates TLS with its own key, so the two sides see different keys.
    @Test(arguments: ["client", "server", "serverName", "pairingID"])
    func aDifferentContextOnEitherSideFails(field: String) throws {
        let other = P256.Signing.PrivateKey().publicKey.x963Representation
        let serverContext = switch field {
        case "client": try context(client: other)
        case "server": try context(server: other)
        case "serverName": try context(serverName: "studio-2")
        default: try context(pairingID: "another-pairing")
        }
        let client = try PINPairing.Client(pin: "4321", context: context())
        let server = try PINPairing.Server(pin: "4321", context: serverContext, clientShare: client.share)
        #expect(throws: PINPairing.Error.confirmationFailed) {
            try client.finish(serverShare: server.share, serverConfirmation: server.confirmation)
        }
        let forged = try client.keys(serverShare: server.share).proverConfirmation
        #expect(throws: PINPairing.Error.confirmationFailed) { try server.verify(clientConfirmation: forged) }
    }

    @Test func swappingTheTwoKeysFails() throws {
        let client = try PINPairing.Client(pin: "0420", context: context())
        let swapped = try context(client: serverKey, server: clientKey)
        let server = try PINPairing.Server(pin: "0420", context: swapped, clientShare: client.share)
        #expect(throws: PINPairing.Error.confirmationFailed) {
            try client.finish(serverShare: server.share, serverConfirmation: server.confirmation)
        }
    }

    @Test func eachRunUsesFreshShares() throws {
        let first = try PINPairing.Client(pin: "7777", context: context())
        let second = try PINPairing.Client(pin: "7777", context: context())
        #expect(first.share != second.share)
        let serverA = try PINPairing.Server(pin: "7777", context: context(), clientShare: first.share)
        let serverB = try PINPairing.Server(pin: "7777", context: context(), clientShare: first.share)
        #expect(serverA.share != serverB.share)
        // A confirmation from one run is useless in another.
        let finished = try first.finish(serverShare: serverA.share, serverConfirmation: serverA.confirmation)
        #expect(throws: PINPairing.Error.confirmationFailed) { try serverB.verify(clientConfirmation: finished.confirmation) }
    }

    @Test func confirmationsAreBoundToTheirShares() throws {
        let client = try PINPairing.Client(pin: "2468", context: context())
        let server = try PINPairing.Server(pin: "2468", context: context(), clientShare: client.share)
        let otherServer = try PINPairing.Server(pin: "2468", context: context(), clientShare: client.share)
        #expect(throws: PINPairing.Error.confirmationFailed) {
            try client.finish(serverShare: otherServer.share, serverConfirmation: server.confirmation)
        }
    }

    @Test func rejectsBadPINsKeysAndShares() throws {
        for pin in ["123", "12345", "12a4", "", " 123", "١٢٣٤", "１２３４"] {
            #expect(throws: PINPairing.Error.invalidPIN) { try PINPairing.Client(pin: pin, context: context()) }
        }
        for key in [Data(count: 65), Data(clientKey.prefix(64)), Data([0x04]) + Data(repeating: 1, count: 64)] {
            #expect(throws: PINPairing.Error.invalidPublicKey) { try context(client: key) }
            #expect(throws: PINPairing.Error.invalidPublicKey) { try context(server: key) }
        }
        let client = try PINPairing.Client(pin: "1111", context: context())
        for share in [Data(count: 65), Data(client.share.prefix(33)), clientKey.dropLast() + Data([clientKey.last! ^ 1])] {
            #expect(throws: PINPairing.Error.invalidShare) {
                try PINPairing.Server(pin: "1111", context: context(), clientShare: share)
            }
            #expect(throws: PINPairing.Error.invalidShare) {
                try client.finish(serverShare: share, serverConfirmation: Data(count: 32))
            }
        }
    }

    @Test func pinsAreFourDigits() {
        for _ in 0..<200 {
            let pin = PINPairing.makePIN()
            #expect(pin.count == 4 && pin.allSatisfy { $0.isASCII && $0.isNumber })
        }
    }
}

private extension Data {
    init(hex: String) {
        var bytes: [UInt8] = []
        var index = hex.startIndex
        while index < hex.endIndex {
            let next = hex.index(index, offsetBy: 2)
            bytes.append(UInt8(hex[index..<next], radix: 16)!)
            index = next
        }
        self.init(bytes)
    }
}
