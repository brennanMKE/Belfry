// ThermalSensors.swift

import BelfryProtocol
import Foundation

/// The CPU temperature and fans a `ThermalSensorReader` found. Each field is nil when it can't be
/// read, never a made-up 0; `fanCount` 0 is a real reading (a fanless Mac).
public struct ThermalSensorReading: Sendable, Equatable {
    /// The hottest CPU die sensor, rounded to a tenth.
    public var cpuTemperatureCelsius: Double?
    public var fanCount: Int?
    /// The fastest fan, rounded to a whole RPM; nil without fans.
    public var fanRPM: Double?

    public init(cpuTemperatureCelsius: Double? = nil, fanCount: Int? = nil, fanRPM: Double? = nil) {
        self.cpuTemperatureCelsius = cpuTemperatureCelsius.map { ($0 * 10).rounded() / 10 }
        self.fanCount = fanCount
        self.fanRPM = fanRPM.map { $0.rounded() }
    }

    public static let unavailable = ThermalSensorReading()

    /// `thermal` with this reading's fields filled in (`HostService.Group.thermalSensors`).
    public func applied(to thermal: HostSnapshot.Thermal) -> HostSnapshot.Thermal {
        var thermal = thermal
        thermal.cpuTemperatureCelsius = cpuTemperatureCelsius
        thermal.fanCount = fanCount
        thermal.fanRPM = fanRPM
        return thermal
    }
}

/// Reads the CPU temperature and fans in-process: `DarwinThermalSensorReader` (IOHID and the SMC)
/// on macOS, `HwmonThermalReader` (`/sys/class/hwmon`) on Linux. Never throws: a sensor that
/// can't be read is nil in the reading.
public protocol ThermalSensorReader: Sendable {
    func read() -> ThermalSensorReading
}

/// One named temperature sensor.
public struct NamedTemperature: Sendable, Equatable {
    public var name: String
    public var celsius: Double

    public init(name: String, celsius: Double) {
        self.name = name
        self.celsius = celsius
    }
}

/// Picks the CPU temperature out of the Apple silicon IOHID sensors (ported from Batty).
public enum CPUTemperatureAggregation {
    /// Outside this range a sensor failed rather than measured: one `PMU tdev2` on an M4 Pro
    /// reports -9201.14 while healthy.
    public static func isPlausible(_ celsius: Double) -> Bool {
        celsius.isFinite && celsius > 0 && celsius <= 150
    }

    /// `PMU tdie<n>` (M4 Pro) and `pACC`/`eACC MTR Temp Sensor<n>` (M1 era). `PMU tdev*`, `PMU
    /// tcal`, NAND and battery sensors are not the CPU.
    public static func isCPUDieSensor(_ name: String) -> Bool {
        name.hasPrefix("PMU tdie") || name.hasPrefix("pACC MTR Temp Sensor") || name.hasPrefix("eACC MTR Temp Sensor")
    }

    /// The hottest plausible die sensor. Max, not mean: it follows one busy core.
    public static func hottest(_ readings: [NamedTemperature]) -> Double? {
        readings.filter { isCPUDieSensor($0.name) && isPlausible($0.celsius) }.map(\.celsius).max()
    }
}

/// Decodes SMC key values. `flt ` is a native-endian Float32 (Apple silicon); `sp78` (Intel
/// temperatures) and `fpe2` (Intel fan speeds) are big-endian fixed point.
public enum SMCValue {
    public static func decode(type: String, bytes: [UInt8]) -> Double? {
        switch (type, bytes.count) {
        case ("flt ", 4):
            return Double(bytes.withUnsafeBytes { $0.loadUnaligned(as: Float32.self) })
        case ("sp78", 2):
            return Double(Int16(bitPattern: UInt16(bytes[0]) << 8 | UInt16(bytes[1]))) / 256
        case ("fpe2", 2):
            return Double(UInt16(bytes[0]) << 8 | UInt16(bytes[1])) / 4
        default:
            return nil
        }
    }
}

/// What probing one SMC key found.
public enum SMCKeyProbe: Sendable, Equatable {
    case value(Double)
    /// The key doesn't exist on this Mac, or isn't a number: a hardware fact, safe to remember.
    case absent
    /// The call or the value failed this once.
    case failed
}

/// Which SMC key gives this Mac's CPU temperature (ported from Batty's `SMCTemperatureKeyCache`).
/// The first walk of the candidates remembers the key that answers; a resolved key that fails
/// three reads in a row is looked for again; a walk that finds every candidate absent, or three
/// walks in a row with only failures, gives up for the reader's life.
public struct SMCTemperatureKeyCache: Sendable, Equatable {
    public enum Resolution: Sendable, Equatable {
        case unresolved
        case resolved(String)
        case unavailable
    }

    static let failuresBeforeRewalk = 3
    static let inconclusiveWalksBeforeGivingUp = 3

    public private(set) var resolution = Resolution.unresolved
    private var failures = 0
    private var inconclusiveWalks = 0

    public init() {}

    public mutating func temperature(candidates: [String], probe: (String) -> SMCKeyProbe) -> Double? {
        switch resolution {
        case .unavailable:
            return nil
        case .unresolved:
            return walk(candidates, probe)
        case .resolved(let key):
            if case .value(let value) = probe(key) {
                failures = 0
                return value
            }
            failures += 1
            guard failures >= Self.failuresBeforeRewalk else { return nil }
            failures = 0
            resolution = .unresolved
            return walk(candidates, probe)
        }
    }

    private mutating func walk(_ candidates: [String], _ probe: (String) -> SMCKeyProbe) -> Double? {
        var failed = false
        for key in candidates {
            switch probe(key) {
            case .value(let value):
                resolution = .resolved(key)
                inconclusiveWalks = 0
                return value
            case .absent:
                continue
            case .failed:
                failed = true
            }
        }
        if failed {
            inconclusiveWalks += 1
            guard inconclusiveWalks >= Self.inconclusiveWalksBeforeGivingUp else { return nil }
        }
        inconclusiveWalks = 0
        resolution = .unavailable
        return nil
    }
}

/// One `/sys/class/hwmon/hwmon<n>` device.
public struct HwmonChip: Sendable, Equatable {
    public struct Temperature: Sendable, Equatable {
        /// `temp<n>_label`, when the driver gives one.
        public var label: String?
        /// `temp<n>_input`.
        public var milliCelsius: Int

        public init(label: String? = nil, milliCelsius: Int) {
            self.label = label
            self.milliCelsius = milliCelsius
        }
    }

    /// The `name` file: the driver, such as `coretemp` or `k10temp`.
    public var name: String
    public var temperatures: [Temperature]
    /// Each `fan<n>_input`.
    public var fanRPMs: [Int]

    public init(name: String, temperatures: [Temperature] = [], fanRPMs: [Int] = []) {
        self.name = name
        self.temperatures = temperatures
        self.fanRPMs = fanRPMs
    }
}

/// The Linux `ThermalSensorReader`: the hottest plausible temperature of the CPU drivers
/// (`coretemp`, `k10temp`, `zenpower`, `cpu_thermal`), and every fan of every driver. hwmon
/// can't tell a fanless machine from one whose fans it doesn't see, so no fans is nil, not 0.
/// Not yet used: BelfrySystem has no Linux `HostReader` to put it in.
public struct HwmonThermalReader: ThermalSensorReader {
    public static let cpuDrivers: Set<String> = ["coretemp", "k10temp", "zenpower", "cpu_thermal", "cpu-thermal"]

    public let root: String

    public init(root: String = "/sys/class/hwmon") {
        self.root = root
    }

    public func read() -> ThermalSensorReading {
        Self.reading(from: Self.chips(at: root))
    }

    public static func reading(from chips: [HwmonChip]) -> ThermalSensorReading {
        let temperature = chips.filter { cpuDrivers.contains($0.name) }
            .flatMap(\.temperatures)
            .map { Double($0.milliCelsius) / 1000 }
            .filter(CPUTemperatureAggregation.isPlausible)
            .max()
        let fans = chips.flatMap(\.fanRPMs).filter { $0 >= 0 }
        return ThermalSensorReading(cpuTemperatureCelsius: temperature, fanCount: fans.isEmpty ? nil : fans.count,
                                    fanRPM: fans.max().map(Double.init))
    }

    /// Reads every device under `root`; a device or file that can't be read is skipped.
    public static func chips(at root: String) -> [HwmonChip] {
        let files = FileManager.default
        guard let devices = try? files.contentsOfDirectory(atPath: root) else { return [] }
        return devices.sorted().compactMap { device in
            let folder = root + "/" + device
            guard let name = text(folder + "/name"), let entries = try? files.contentsOfDirectory(atPath: folder) else {
                return nil
            }
            var chip = HwmonChip(name: name)
            for entry in entries.sorted() {
                if let index = sensorIndex(entry, prefix: "temp"), let value = number(folder + "/" + entry) {
                    chip.temperatures.append(.init(label: text(folder + "/temp\(index)_label"), milliCelsius: value))
                } else if sensorIndex(entry, prefix: "fan") != nil, let value = number(folder + "/" + entry) {
                    chip.fanRPMs.append(value)
                }
            }
            return chip
        }
    }

    /// `n` of `<prefix><n>_input`.
    static func sensorIndex(_ entry: String, prefix: String) -> Int? {
        guard entry.hasPrefix(prefix), entry.hasSuffix("_input") else { return nil }
        return Int(entry.dropFirst(prefix.count).dropLast("_input".count))
    }

    private static func text(_ path: String) -> String? {
        guard let handle = FileHandle(forReadingAtPath: path) else { return nil }
        defer { try? handle.close() }
        guard let data = try? handle.readToEnd(), let text = String(data: data, encoding: .utf8) else { return nil }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func number(_ path: String) -> Int? {
        text(path).flatMap { Int($0) }
    }
}
