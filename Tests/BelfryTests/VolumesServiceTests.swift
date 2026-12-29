// VolumesServiceTests.swift

import BelfryIdentity
import BelfryProtocol
@testable import BelfryServer
@testable import BelfrySystem
import Foundation
import Synchronization
import Testing
#if canImport(Darwin)
import Darwin
#endif

/// A `VolumeReader` with scripted volumes. A path in `hung` blocks `space(of:)` until `release()`.
final class FakeVolumeReader: VolumeReader {
    struct State {
        var volumes: [Volume]
        var spaces: [String: VolumeSpace] = [:]
        var hung: Set<String> = []
        var asked: [String] = []
        var continuations: [AsyncStream<Void>.Continuation] = []
    }

    let state: Mutex<State>
    let groups = [VolumesService.Group.container]
    private let gate = DispatchSemaphore(value: 0)
    /// Yields each time a hung call has returned.
    let returned = AsyncStream<Void>.makeStream()

    init(_ volumes: [Volume], hung: Set<String> = []) {
        state = Mutex(State(volumes: volumes, hung: hung))
    }

    func volumes() throws -> [Volume] { state.withLock { $0.volumes } }

    func space(of volume: Volume) -> VolumeSpace? {
        let (hangs, space) = state.withLock { state in
            state.asked.append(volume.mountPath)
            return (state.hung.contains(volume.mountPath), state.spaces[volume.mountPath])
        }
        if hangs { gate.wait() }
        return space
    }

    func release() { gate.signal() }

    func changes() -> AsyncStream<Void> {
        let (stream, continuation) = AsyncStream<Void>.makeStream()
        state.withLock { $0.continuations.append(continuation) }
        return stream
    }

    func mountChanged() { state.withLock { $0.continuations }.forEach { $0.yield() } }

    static func volume(_ path: String, kind: VolumeKind = .internal, total: DataBytes = 100, available: DataBytes = 40) -> Volume {
        Volume(id: "id-\(path)", name: path, mountPath: path, fileSystem: "apfs", kind: kind, isRoot: path == "/",
               totalBytes: total, availableBytes: available)
    }
}

@Suite(.timeLimit(.minutes(1))) struct VolumesServiceTests {
    static let now = Date(timeIntervalSince1970: 1_800_000_000)

    // MARK: Wire

    @Test func aSnapshotRoundTripsAndUnknownValuesAreKept() throws {
        let json = Data(#"""
        {"sampledAt":"2027-01-15T08:00:00Z","volumes":[{"id":"a","name":"Media","mountPath":"/Volumes/Media","fileSystem":"smbfs",
        "kind":"tape","isRoot":false,"isEjectable":false,"isRemovable":false,"isReadOnly":true,"totalBytes":10,"availableBytes":4,
        "server":"nas","state":"sleeping","later":1}]}
        """#.utf8)
        let snapshot = try BelfryJSON.decoder().decode(VolumesSnapshot.self, from: json)
        let volume = try #require(snapshot.volumes.first)
        #expect(volume.kind == .unknown("tape") && volume.state == .unknown("sleeping"))
        #expect(volume.bus == nil && volume.importantAvailableBytes == nil && volume.containerID == nil)
        #expect(try BelfryJSON.decoder().decode(VolumesSnapshot.self, from: BelfryJSON.encoder().encode(snapshot)) == snapshot)
        #expect(VolumeKind.allCases.map(\.rawValue) == ["internal", "external", "diskImage", "network"])
        #expect(VolumeState.allCases.map(\.rawValue) == ["ok", "notResponding"])
    }

    // MARK: Meter

    @Test func freshSizesReplaceTheKernelsAndPurgeableIsWorkedOut() async throws {
        let reader = FakeVolumeReader(["/", "/b", "/c", "/d"].map { FakeVolumeReader.volume($0) })
        reader.state.withLock {
            $0.spaces = [
                "/": VolumeSpace(totalBytes: 200, availableBytes: 50, importantAvailableBytes: 80),
                "/b": VolumeSpace(totalBytes: 200, availableBytes: 50, importantAvailableBytes: 30),
                "/c": VolumeSpace(totalBytes: 200, availableBytes: 50, importantAvailableBytes: 0),
                "/d": VolumeSpace(totalBytes: 200, availableBytes: 0, importantAvailableBytes: 0),
            ]
        }
        let volumes = try await VolumeMeter(reader: reader) { await Self.untilCancelled() }.sample(at: Self.now).volumes
        #expect(volumes.allSatisfy { $0.state == .ok && $0.totalBytes == 200 })
        #expect(volumes.map(\.importantAvailableBytes) == [80, 30, nil, 0])
        #expect(volumes.map(\.purgeableBytes) == [30, 0, nil, 0])
    }

    @Test func aHungVolumeKeepsItsLastSizesIsAskedOnceAndRecovers() async throws {
        let reader = FakeVolumeReader([FakeVolumeReader.volume("/"), FakeVolumeReader.volume("/nas", kind: .network, total: 0, available: 0)])
        let space = VolumeSpace(totalBytes: 200, availableBytes: 50)
        reader.state.withLock { $0.spaces = ["/": space, "/nas": space] }
        // The deadline passes once the root, which isn't hung, has been asked.
        let deadline = Mutex(false)
        let meter = VolumeMeter(reader: reader) {
            guard deadline.withLock({ $0 }) else { return await Self.untilCancelled() }
            while reader.state.withLock({ $0.asked.filter { $0 == "/nas" }.count }) < 2 { await Task.yield() }
        }
        #expect(try await meter.sample(at: Self.now).volumes.map(\.state) == [.ok, .ok])

        reader.state.withLock { $0.hung = ["/nas"] }
        deadline.withLock { $0 = true }
        let hung = try await meter.sample(at: Self.now).volumes
        #expect(hung[1].state == .notResponding && hung[1].totalBytes == 200 && hung[1].availableBytes == 50)

        // Still hung: nothing asks it again, and the others don't wait for a deadline.
        while meter.askingCount > 1 { await Task.yield() }
        deadline.withLock { $0 = false }
        #expect(try await meter.sample(at: Self.now).volumes.map(\.state) == [.ok, .notResponding])
        #expect(reader.state.withLock { $0.asked.filter { $0 == "/nas" }.count } == 2)

        reader.state.withLock { $0.hung = [] }
        reader.release()
        var state = VolumeState.notResponding
        while state != .ok {
            state = try await meter.sample(at: Self.now).volumes[1].state
            await Task.yield()
        }
    }

    @Test func aVolumeNeverMeasuredHasNoSizes() async throws {
        let reader = FakeVolumeReader([FakeVolumeReader.volume("/nas", kind: .network, total: 0, available: 0)])
        let volume = try #require(try await VolumeMeter(reader: reader).sample(at: Self.now).volumes.first)
        #expect(volume.state == .notResponding && volume.totalBytes == 0 && volume.availableBytes == 0)
    }

    static func untilCancelled() async {
        let (stream, continuation) = AsyncStream<Void>.makeStream()
        for await _ in stream {}
        withExtendedLifetime(continuation) {}
    }

    // MARK: Service

    func caller(_ permissions: DevicePermissions) -> Caller {
        Caller(device: PairedDevice(pin: KeyPin(hex: String(repeating: "b", count: 64)), name: "book", pairedAt: Date(),
                                    permissions: permissions))
    }

    func open(_ params: JSONValue?, topic: String = VolumesService.topic) -> DataOpen {
        DataOpen(service: DataServiceName.volumes, version: 1, topic: topic, params: params)
    }

    @Test func opensAreCheckedAndPermissionsAreHosts() async throws {
        let service = VolumesDataService(reader: FakeVolumeReader([]))
        #expect(service.capability.description == "volumes/1")
        for permissions: DevicePermissions in [.controlOwn, .observeOthers, .observeLocal] { #expect(service.isOffered(to: caller(permissions))) }
        #expect(!service.isOffered(to: caller([.logs])))
        let plan = try await service.subscribe(open(nil), for: caller(.controlOwn))
        #expect(plan.interval == .seconds(10) && plan.opened.groups == ["volumes.container"])
        for bad in [JSONValue.object(["interval": .int(4)]), .object(["interval": .int(61)]), .object(["interval": .string("x")])] {
            await #expect { try await service.subscribe(open(bad), for: caller(.controlOwn)) } throws: { ($0 as? DataError)?.code == .badParams }
        }
        await #expect { try await service.subscribe(open(nil, topic: "disks"), for: caller(.controlOwn)) } throws: {
            ($0 as? DataError)?.code == .unknownRequest
        }
    }

    @Test func aMountMakesEverySubscriberDueAfterADelayAndPausedOnesWait() async throws {
        let clock = ManualDataClock()
        let samples = Mutex(0)
        let nudges = AsyncStream<Void>.makeStream()
        let producer = SharedProducer(clock: clock, minimumInterval: .seconds(1), sample: {
            Data("\(samples.withLock { $0 += 1; return $0 })".utf8)
        }, nudges: { nudges.stream })
        let slow = AsyncStream<String>.makeStream(), paused = AsyncStream<String>.makeStream()
        let (first, second) = (UUID(), UUID())
        _ = await producer.add(first, interval: .seconds(60), deliver: { slow.continuation.yield(String(decoding: $0, as: UTF8.self)) }, end: { _ in })
        var received = slow.stream.makeAsyncIterator()
        #expect(await received.next() == "1")
        _ = await producer.add(second, interval: .seconds(60), deliver: { paused.continuation.yield(String(decoding: $0, as: UTF8.self)) }, end: { _ in })
        var other = paused.stream.makeAsyncIterator()
        #expect(await other.next() == "2")
        await producer.setPaused(second, true)

        #expect(await clock.sleepers(where: { $0 == [.seconds(60)] }) == [.seconds(60)])
        clock.advance(by: .seconds(5))
        nudges.continuation.yield()
        _ = await clock.sleepers(where: { $0 == [.seconds(6), .seconds(60)] })
        clock.advance(by: .seconds(1))
        #expect(await received.next() == "3")
        // The interval runs again from there.
        _ = await clock.sleepers(where: { $0 == [.seconds(66)] })
        #expect(samples.withLock { $0 } == 3)

        nudges.continuation.finish()
        clock.advance(by: .seconds(60))
        #expect(await received.next() == "4")
        paused.continuation.finish()
        #expect(await other.next() == nil)
        #expect(await producer.remove(first) == false)
        #expect(await producer.remove(second))
    }

    #if os(macOS)
    @Test func aPairedDeviceSeesAMountBetweenIntervals() async throws {
        let book = try DeviceIdentity.ephemeral(name: "book")
        let clock = ManualDataClock()
        let reader = FakeVolumeReader([FakeVolumeReader.volume("/")])
        let space = VolumeSpace(totalBytes: 200, availableBytes: 50)
        reader.state.withLock { $0.spaces = ["/": space, "/Volumes/USB": space] }
        let hub = DataHub(services: [VolumesDataService(reader: reader)], clock: clock, epoch: "e")
        try await LoopbackServer.with(pairedClients: [book], permissions: [.observeOthers], dataHub: hub) { server in
            let connection = try await server.client(book).dataConnection()
            #expect(connection.hello.capabilities == ["volumes/1"])
            let subscription = try await connection.subscribe(service: DataServiceName.volumes, version: 1, topic: VolumesService.topic,
                                                              params: VolumesParams(), as: VolumesSnapshot.self)
            var updates = subscription.makeAsyncIterator()
            #expect(try await updates.next()?.value.volumes.map(\.mountPath) == ["/"])
            _ = await clock.sleepers(where: { $0 == [.seconds(10)] })
            reader.state.withLock { $0.volumes.append(FakeVolumeReader.volume("/Volumes/USB", kind: .external)) }
            reader.mountChanged()
            _ = await clock.sleepers(where: { $0 == [.seconds(1), .seconds(10)] })
            clock.advance(by: .seconds(1))
            #expect(try await updates.next()?.value.volumes.map(\.mountPath) == ["/", "/Volumes/USB"])
            connection.close()
        }
    }
    #endif

    // MARK: Names, ids and servers

    @Test(arguments: [
        ("//cam@nas/share", "nas"), ("//cam:p%40ss@nas:445/share", "nas"), ("//nas/share", "nas"),
        ("//DOMAIN;cam@nas.local/a@b", "nas.local"), ("//cam@Cam%27s%20Mini._smb._tcp.local/Media", "Cam's Mini"),
        ("//cam@mini._smb._tcp.local./Media", "mini"), ("nas:/export/a", "nas"), ("192.168.1.4:/export", "192.168.1.4"),
        ("[fe80::1]:/export", "fe80::1"), ("fe80::1:/export", "fe80::1"), ("//cam@[fd00::2]:445/share", "fd00::2"),
        ("https://cam:secret@dav.example.com:8443/files/", "dav.example.com"), ("cam@host:/home/cam", "host"),
    ]) func theServerIsTheHostAlone(source: String, host: String) {
        #expect(VolumeNaming.server(of: source) == host)
    }

    @Test(arguments: ["", "map auto_home", "//", "///share", "//cam:se/cret@nas/share", "//cam@/share", "//cam@nas:x/share",
                      "//cam@a%2Fb/share", "/dev/disk4s1", "//cam@%ZZ/share"])
    func aSourceThatDoesNotParseGivesNoServer(source: String) {
        #expect(VolumeNaming.server(of: source) == nil)
    }

    @Test func theRootComesFirstAndIDsAreUnique() {
        var copy = FakeVolumeReader.volume("/Volumes/B")
        copy.id = "id-/Volumes/A"
        let ordered = VolumeNaming.ordered([copy, FakeVolumeReader.volume("/Volumes/A"), FakeVolumeReader.volume("/")])
        #expect(ordered.map(\.mountPath) == ["/", "/Volumes/A", "/Volumes/B"])
        #expect(Set(ordered.map(\.id)).count == 3 && ordered[1].id == "id-/Volumes/A")
        #expect(VolumeNaming.hashedID("nas", "/Volumes/Media") == VolumeNaming.hashedID("nas", "/Volumes/Media"))
        #expect(!VolumeNaming.hashedID("nas", "/Volumes/Media").contains("nas"))
    }

    // MARK: Linux

    static let mountinfo = #"""
    22 1 8:2 / / rw,relatime shared:1 - ext4 /dev/sda2 rw
    23 22 0:21 / /proc rw,nosuid shared:2 - proc proc rw
    24 22 0:5 / /dev rw shared:3 - devtmpfs udev rw
    25 22 0:23 / /run rw shared:4 - tmpfs tmpfs rw
    26 22 7:1 / /snap/core/1 ro shared:5 - squashfs /dev/loop1 ro
    27 22 8:2 /srv /mnt/bind rw shared:1 - ext4 /dev/sda2 rw
    28 22 8:1 / /boot/efi rw shared:6 - vfat /dev/sda1 rw
    29 22 8:17 / /media/cam/My\040Disk ro shared:7 - exfat /dev/sdb1 rw
    30 22 0:44 / /mnt/nas rw shared:8 - cifs //nas/share rw,username=cam
    31 22 0:45 / /mnt/old rw shared:9 - nfs4 nas:/export rw
    32 22 0:46 / /var/lib/docker/overlay2/x/merged rw shared:10 - overlay overlay rw
    33 22 0:47 / /mnt/old rw shared:11 - nfs4 other:/export ro
    bad line
    """#

    @Test func linuxMountsLeaveOutKernelFileSystemsBindsAndCoveredMounts() {
        let mounts = LinuxMount.shown(in: Self.mountinfo)
        #expect(Set(mounts.map(\.path)) == ["/", "/boot/efi", "/media/cam/My Disk", "/mnt/nas", "/mnt/old"])
        #expect(mounts.first { $0.path == "/mnt/old" }?.source == "other:/export")
        #expect(mounts.filter(\.isReadOnly).map(\.path).sorted() == ["/media/cam/My Disk", "/mnt/old"])
        #expect(LinuxMount.unescaped(#"a\011b\134c\04"#) == "a\tb\\c\\04")
    }

    @Test func linuxVolumesTakeTheirKindFromTheDevice() throws {
        let mounts = Dictionary(uniqueKeysWithValues: LinuxMount.shown(in: Self.mountinfo).map { ($0.path, $0) })
        let root = try #require(mounts["/"]).volume(disk: LinuxDisk(devicePath: "/sys/devices/pci0000:00/0000:00:17.0/ata1/host0/block/sda/sda2", uuid: "u-1"))
        #expect(root.kind == .internal && root.bus == "sata" && root.isRoot && root.id == "u-1" && root.name == "/")
        let usb = try #require(mounts["/media/cam/My Disk"])
            .volume(disk: LinuxDisk(devicePath: "/sys/devices/pci0000:00/0000:00:14.0/usb2/2-1/host6/block/sdb/sdb1", isRemovable: true))
        #expect(usb.kind == .external && usb.bus == "usb" && usb.name == "My Disk" && usb.isReadOnly && usb.isRemovable)
        let nas = try #require(mounts["/mnt/nas"]).volume(disk: nil)
        #expect(nas.kind == .network && nas.server == "nas" && nas.bus == nil && nas.totalBytes == 0)
        #expect(LinuxDisk(devicePath: "/sys/devices/platform/mmc0/mmc0:0001/block/mmcblk0/mmcblk0p2").bus == "sdCard")
        #expect(LinuxDisk(devicePath: "/sys/devices/pci0/nvme/nvme0/nvme0n1/nvme0n1p1").bus == "pci")
        #expect(LinuxDisk(devicePath: "/sys/devices/virtual/block/loop3").isLoop)
    }

    // MARK: macOS

    #if canImport(Darwin)
    func mount(_ path: String, source: String = "/dev/disk9s1", fileSystem: String = "apfs", flags: Int32 = MNT_LOCAL) -> DarwinVolumeReader.Mount {
        .init(source: source, path: path, fileSystem: fileSystem, flags: UInt32(flags), space: VolumeSpace(totalBytes: 10, availableBytes: 4))
    }

    @Test func macVolumesTakeTheirKindFromTheDisk() {
        typealias Disk = DarwinVolumeReader.Disk
        let volume = DarwinVolumeReader.volume
        let root = volume(mount("/", flags: MNT_LOCAL | MNT_RDONLY | MNT_SNAPSHOT),
                          Disk(volumeUUID: "V", volumeName: "Macintosh HD", isInternal: true, deviceProtocol: "Apple Fabric", wholeUUID: "C"))
        #expect(root == Volume(id: "V", name: "Macintosh HD", mountPath: "/", fileSystem: "apfs", kind: .internal, bus: "appleFabric",
                               isRoot: true, totalBytes: 10, availableBytes: 4, containerID: "C"))
        #expect(volume(mount("/"), Disk(deviceProtocol: "Virtual Interface")).kind == .internal)
        #expect(volume(mount("/"), Disk(isInternal: false, deviceProtocol: "Thunderbolt")).kind == .external)
        #expect(volume(mount("/"), nil).name == "/")

        let usb = volume(mount("/Volumes/U", fileSystem: "exfat", flags: MNT_LOCAL | MNT_RDONLY),
                         Disk(isInternal: false, isEjectable: true, isRemovable: true, deviceProtocol: "USB", wholeUUID: "W"))
        #expect(usb.kind == .external && usb.bus == "usb" && usb.name == "U" && usb.containerID == nil)
        #expect(usb.isEjectable && usb.isRemovable && usb.isReadOnly && !usb.id.isEmpty && !usb.id.contains("/"))
        let card = volume(mount("/Volumes/SD"), Disk(isInternal: true, isRemovable: true, deviceProtocol: "Secure Digital"))
        #expect(card.kind == .external && card.bus == "sdCard")
        let image = volume(mount("/Volumes/I"), Disk(isRemovable: true, deviceProtocol: "Virtual Interface", deviceModel: "Disk Image"))
        #expect(image.kind == .diskImage && image.bus == "virtual")
        let share = volume(mount("/Volumes/Media", source: "//cam@nas/Media", fileSystem: "smbfs", flags: 0), nil)
        #expect(share.kind == .network && share.server == "nas" && share.name == "Media" && share.bus == nil)
    }

    @Test func whatFinderHidesIsNotShown() {
        #expect(mount("/Volumes/U").isShown)
        #expect(!mount("/System/Volumes/VM", flags: MNT_LOCAL | MNT_DONTBROWSE).isShown)
        #expect(!mount("/dev", fileSystem: "devfs").isShown && !mount("/home", fileSystem: "autofs", flags: 0).isShown)
    }

    @Test func theDarwinReaderReadsThisMacsStartupVolume() throws {
        let reader = DarwinVolumeReader()
        let volumes = try reader.volumes()
        let root = try #require(volumes.first)
        #expect(root.isRoot && root.mountPath == "/" && root.fileSystem == "apfs" && !root.isReadOnly && root.containerID != nil)
        #expect(volumes.filter(\.isRoot).count == 1 && !volumes.contains { $0.mountPath.hasPrefix("/System/Volumes") })
        let space = try #require(reader.space(of: root))
        #expect(space.totalBytes > 0 && space.availableBytes <= space.totalBytes)
    }

    @Test func droppingTheChangesStreamStopsTheWatcher() async {
        let task = Task { for await _ in DarwinVolumeReader().changes() {} }
        task.cancel()
        await task.value
    }
    #endif
}
