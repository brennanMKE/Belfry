// ThermalSensorTests.swift

// The Darwin readers: macOS only.
#if canImport(Darwin)
import BelfryIdentity
import BelfryProtocol
@testable import BelfryServer
@testable import BelfrySystem
import Foundation
import Synchronization
import Testing

struct FakeThermalSensorReader: ThermalSensorReader {
    var reading: ThermalSensorReading

    func read() -> ThermalSensorReading { reading }
}

@Suite(.timeLimit(.minutes(1))) struct ThermalSensorTests {
    @Test func theGroupAndCapabilityArePinned() {
        #expect(HostService.Group.thermalSensors == "thermal.sensors")
        #expect(ServerCapability.hostThermalSensors == "host.thermalSensors")
    }

    @Test func thermalEncodesTheSensorsAndLeavesOutWhatWasNotRead() throws {
        func object(_ thermal: HostSnapshot.Thermal) throws -> JSONValue {
            try BelfryJSON.decoder().decode(JSONValue.self, from: BelfryJSON.encoder().encode(thermal))
        }
        #expect(try object(.init(state: .nominal, cpuTemperatureCelsius: 48.5, fanCount: 2, fanRPM: 1830))
            == .object(["state": .string("nominal"), "cpuTemperatureCelsius": .double(48.5), "fanCount": .int(2),
                        "fanRPM": .int(1830)]))
        #expect(try object(.init(state: .fair, cpuTemperatureCelsius: 61.2, fanCount: 0))
            == .object(["state": .string("fair"), "cpuTemperatureCelsius": .double(61.2), "fanCount": .int(0)]))
        #expect(try object(.init(state: .nominal)) == .object(["state": .string("nominal")]))

        // An older server sends only the state; a newer one may add fields this version doesn't know.
        let older = try BelfryJSON.decoder().decode(HostSnapshot.Thermal.self, from: Data(#"{"state":"serious"}"#.utf8))
        #expect(older == .init(state: .serious))
        let newer = try BelfryJSON.decoder().decode(HostSnapshot.Thermal.self, from: Data("""
            {"state":"nominal","cpuTemperatureCelsius":52,"fanCount":1,"fanRPM":2400.5,"gpuTemperatureCelsius":40}
            """.utf8))
        #expect(newer == .init(state: .nominal, cpuTemperatureCelsius: 52, fanCount: 1, fanRPM: 2400.5))
    }

    @Test func aReadingRoundsAndFillsTheThermalGroup() {
        let reading = ThermalSensorReading(cpuTemperatureCelsius: 47.26, fanCount: 2, fanRPM: 1999.6)
        #expect(reading.cpuTemperatureCelsius == 47.3 && reading.fanRPM == 2000)
        #expect(reading.applied(to: .init(state: .fair)) == .init(state: .fair, cpuTemperatureCelsius: 47.3, fanCount: 2, fanRPM: 2000))
        #expect(ThermalSensorReading.unavailable.applied(to: .init(state: .fair)) == .init(state: .fair))
    }

    @Test func theSnapshotCarriesTheSensorsFromTheReader() throws {
        var reading = FakeHostReader.reading(nil)
        reading.thermal = HostSnapshot.Thermal(state: .nominal, cpuTemperatureCelsius: 55.5, fanCount: 1, fanRPM: 0)
        let meter = HostMeter(reader: FakeHostReader([reading]))
        let snapshot = try meter.sample(at: HostServiceTests.now)
        #expect(snapshot.thermal == .init(state: .nominal, cpuTemperatureCelsius: 55.5, fanCount: 1, fanRPM: 0))
        let decoded = try BelfryJSON.decoder().decode(HostSnapshot.self, from: BelfryJSON.encoder().encode(snapshot))
        #expect(decoded.thermal == snapshot.thermal)
    }

    @Test func theDarwinReaderTakesItsSensorsFromAnInjectedReader() throws {
        let sensors = FakeThermalSensorReader(reading: ThermalSensorReading(cpuTemperatureCelsius: 42, fanCount: 0))
        let reader = DarwinHostReader(sensors: sensors)
        #expect(reader.groups.contains(HostService.Group.thermalSensors))
        let thermal = try #require(try reader.read().thermal)
        #expect(thermal.state != nil && thermal.cpuTemperatureCelsius == 42 && thermal.fanCount == 0 && thermal.fanRPM == nil)

        let without = DarwinHostReader(sensors: nil)
        #expect(!without.groups.contains(HostService.Group.thermalSensors))
        let bare = try #require(try without.read().thermal)
        #expect(bare.cpuTemperatureCelsius == nil && bare.fanCount == nil && bare.fanRPM == nil)
    }

    @Test func hostDataServiceAdvertisesTheCapabilityOnlyWithTheGroup() async throws {
        let with = HostDataService(reader: FakeHostReader([FakeHostReader.reading(nil)],
                                                          groups: [HostService.Group.thermal, HostService.Group.thermalSensors]))
        #expect(with.features == [ServerCapability.hostThermalSensors])
        let caller = Caller(device: PairedDevice(pin: KeyPin(hex: String(repeating: "b", count: 64)), name: "book",
                                                 pairedAt: Date(), permissions: .controlOwn))
        let plan = try await with.subscribe(DataOpen(service: DataServiceName.host, version: HostService.version,
                                                     topic: HostService.topic, params: nil), for: caller)
        #expect(plan.opened.groups == ["thermal", "thermal.sensors"])
        #expect(HostDataService(reader: FakeHostReader([])).features.isEmpty)
        #expect(DataHub(services: [with]).capabilities == ["host/1", "host.thermalSensors"])
    }

    @Test func theRealReaderReportsOnlySaneValues() {
        let reading = DarwinThermalSensorReader().read()
        if let celsius = reading.cpuTemperatureCelsius { #expect(celsius > 0 && celsius <= 150) }
        if let count = reading.fanCount { #expect((0...32).contains(count)) }
        if let rpm = reading.fanRPM {
            #expect(rpm >= 0 && rpm < 20_000)
            #expect((reading.fanCount ?? 0) > 0)
        }
        if DarwinThermalSensorReader.isVirtualMachine { #expect(reading == .unavailable) }
        // A second read goes through the cached HID client and SMC key.
        let again = DarwinThermalSensorReader().read()
        #expect((again.cpuTemperatureCelsius == nil) == (reading.cpuTemperatureCelsius == nil))
    }

    @Test func cpuTemperatureIsTheHottestPlausibleDieSensor() {
        #expect(CPUTemperatureAggregation.hottest([
            NamedTemperature(name: "PMU tdie1", celsius: 44.5),
            NamedTemperature(name: "PMU tdie1", celsius: 51),
            NamedTemperature(name: "PMU tdie2", celsius: -9201.14),
            NamedTemperature(name: "PMU tdev2", celsius: 80),
            NamedTemperature(name: "pACC MTR Temp Sensor3", celsius: 49),
            NamedTemperature(name: "NAND CH0 temp", celsius: 90),
        ]) == 51)
        #expect(CPUTemperatureAggregation.hottest([NamedTemperature(name: "PMU tdie1", celsius: 151)]) == nil)
        #expect(CPUTemperatureAggregation.hottest([]) == nil)
    }

    @Test func smcValuesDecode() {
        #expect(SMCValue.decode(type: "sp78", bytes: [0x30, 0x80]) == 48.5)
        #expect(SMCValue.decode(type: "sp78", bytes: [0xFF, 0x00]) == -1)
        #expect(SMCValue.decode(type: "fpe2", bytes: [0x1C, 0x8A]) == 1826.5)
        let float = withUnsafeBytes(of: Float32(1234.5)) { Array($0) }
        #expect(SMCValue.decode(type: "flt ", bytes: float) == 1234.5)
        #expect(SMCValue.decode(type: "flt ", bytes: [0, 0]) == nil)
        #expect(SMCValue.decode(type: "ui8 ", bytes: [2]) == nil)
    }

    @Test func theSMCKeyCacheResolvesOnceAndRewalksAfterFailures() {
        let probes = Mutex<[String]>([])
        var answers: [String: SMCKeyProbe] = ["A": .absent, "B": .value(50), "C": .value(60)]
        var cache = SMCTemperatureKeyCache()
        func read() -> Double? {
            cache.temperature(candidates: ["A", "B", "C"]) { key in
                probes.withLock { $0.append(key) }
                return answers[key] ?? .absent
            }
        }
        #expect(read() == 50 && cache.resolution == .resolved("B"))
        #expect(read() == 50)
        #expect(probes.withLock { $0 } == ["A", "B", "B"])

        answers["B"] = .failed
        #expect(read() == nil && read() == nil)
        // The third failure in a row walks the candidates again and finds C.
        #expect(read() == 60 && cache.resolution == .resolved("C"))
    }

    @Test func theSMCKeyCacheGivesUp() {
        var absent = SMCTemperatureKeyCache()
        #expect(absent.temperature(candidates: ["A", "B"]) { _ in .absent } == nil)
        #expect(absent.resolution == .unavailable)

        var failing = SMCTemperatureKeyCache()
        var walks = 0
        for _ in 0..<5 {
            _ = failing.temperature(candidates: ["A"]) { _ in
                walks += 1
                return .failed
            }
        }
        #expect(walks == 3 && failing.resolution == .unavailable)
    }

    @Test func hwmonPicksTheCPUDriversAndTheFastestFan() {
        let reading = HwmonThermalReader.reading(from: [
            HwmonChip(name: "nvme", temperatures: [.init(label: "Composite", milliCelsius: 70_000)]),
            HwmonChip(name: "coretemp", temperatures: [.init(label: "Package id 0", milliCelsius: 54_000),
                                                       .init(label: "Core 0", milliCelsius: 56_125)]),
            HwmonChip(name: "nct6798", fanRPMs: [812, 1430, 0]),
        ])
        #expect(reading == ThermalSensorReading(cpuTemperatureCelsius: 56.1, fanCount: 3, fanRPM: 1430))
        #expect(HwmonThermalReader.reading(from: [HwmonChip(name: "cpu_thermal", temperatures: [.init(milliCelsius: 47_774)])])
            == ThermalSensorReading(cpuTemperatureCelsius: 47.8))
        #expect(HwmonThermalReader.reading(from: [HwmonChip(name: "acpitz", temperatures: [.init(milliCelsius: 30_000)])])
            == .unavailable)
    }

    @Test func hwmonReadsASysfsShapedFolder() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("hwmon-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        func write(_ path: String, _ text: String) throws {
            let url = root.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(text.utf8).write(to: url)
        }
        try write("hwmon0/name", "k10temp\n")
        try write("hwmon0/temp1_input", "61250\n")
        try write("hwmon0/temp1_label", "Tctl\n")
        try write("hwmon0/temp1_max", "95000\n")
        try write("hwmon1/name", "it8686\n")
        try write("hwmon1/fan1_input", "1100\n")
        try write("hwmon1/fan2_input", "2050\n")
        try write("hwmon1/fan2_min", "300\n")
        try write("hwmon2/temp1_input", "1000\n")

        let chips = HwmonThermalReader.chips(at: root.path)
        #expect(chips == [HwmonChip(name: "k10temp", temperatures: [.init(label: "Tctl", milliCelsius: 61_250)]),
                          HwmonChip(name: "it8686", fanRPMs: [1100, 2050])])
        #expect(HwmonThermalReader(root: root.path).read()
            == ThermalSensorReading(cpuTemperatureCelsius: 61.3, fanCount: 2, fanRPM: 2050))
        #expect(HwmonThermalReader(root: root.path + "/missing").read() == .unavailable)
    }
}
#endif
