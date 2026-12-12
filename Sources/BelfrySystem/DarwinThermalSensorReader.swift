// DarwinThermalSensorReader.swift

#if canImport(IOKit)
import Darwin
import Foundation
import IOKit
#if canImport(os)
import os
#endif
import BelfryProtocol
import Synchronization

/// The macOS `ThermalSensorReader`, ported from Batty's `SMCThermalReader` and `HIDThermalReader`.
/// The CPU temperature is the hottest Apple silicon die sensor from IOHID, falling back to an SMC
/// key (Apple silicon `Tp*`/`Te*`/`Tf*`, Intel `TC0*`); the fans are SMC `FNum` and the fastest
/// `F<n>Ac`. Unprivileged and in-process; nothing spawns. A virtual machine has neither, so it
/// reads nothing.
public final class DarwinThermalSensorReader: ThermalSensorReader {
    private struct State {
        var keyCache = SMCTemperatureKeyCache()
        var hid = HIDSensors()
        var loggedSMCFailure = false
        var loggedKeyResolution = false
    }

    private let state = Mutex(State())

    public init() {}

    public func read() -> ThermalSensorReading {
        if Self.isVirtualMachine { return .unavailable }
        return state.withLock { state in
            let hidTemperature = state.hid.read().flatMap(CPUTemperatureAggregation.hottest)
            guard let smc = SMCConnection.open() else {
                if !state.loggedSMCFailure {
                    state.loggedSMCFailure = true
                    Self.logger.notice("thermal sensors: AppleSMC can't be opened; no fans")
                }
                return ThermalSensorReading(cpuTemperatureCelsius: hidTemperature)
            }
            defer { smc.close() }
            var temperature = hidTemperature
            if temperature == nil {
                temperature = state.keyCache.temperature(candidates: Self.temperatureKeys) { smc.probe($0) }
                if !state.loggedKeyResolution, state.keyCache.resolution != .unresolved {
                    state.loggedKeyResolution = true
                    let resolution = String(describing: state.keyCache.resolution)
                    Self.logger.notice("thermal sensors: CPU temperature SMC key \(resolution, privacy: .public)")
                }
            }
            let fanCount = smc.fanCount()
            let fanRPM = (0..<min(fanCount ?? 0, Self.maxFans)).compactMap { index -> Double? in
                if case .value(let rpm) = smc.probe("F\(index)Ac") { return max(0, rpm) }
                return nil
            }.max()
            return ThermalSensorReading(cpuTemperatureCelsius: temperature, fanCount: fanCount, fanRPM: fanRPM)
        }
    }

    /// Tried in order when IOHID has no die sensor. M1/M2/M4 `Tp*`, M3 `Te05`/`Tf*`, M5 `Tp00`..
    /// (third-party key tables), Intel `TC0*` (`sp78`).
    static let temperatureKeys = ["Tp09", "Tp0T", "Tp01", "Tp05", "Te05", "Tf04", "Tf09", "Tp00", "Tp04", "Tp08",
                                  "TC0D", "TC0P", "TC0F", "TC0E", "TC0H"]
    static let maxFans = 8

    static let isVirtualMachine: Bool = {
        var value: Int32 = 0
        var size = MemoryLayout<Int32>.size
        return sysctlbyname("kern.hv_vmm_present", &value, &size, nil, 0) == 0 && value == 1
    }()

    static var logger: Logger { BelfryLogging.logger("System") }
}

/// One `AppleSMC` user client, opened and closed within a read: an open and close costs less than
/// one key read, so nothing is held between samples.
private struct SMCConnection {
    private let connection: io_connect_t

    static func open() -> SMCConnection? {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSMC"))
        guard service != 0 else { return nil }
        defer { IOObjectRelease(service) }
        var connection: io_connect_t = 0
        guard IOServiceOpen(service, mach_task_self_, 0, &connection) == KERN_SUCCESS else { return nil }
        return SMCConnection(connection: connection)
    }

    func close() {
        IOServiceClose(connection)
    }

    private static let keyNotFound: UInt8 = 0x84
    private static let readKeyInfo: UInt8 = 9
    private static let readBytes: UInt8 = 5
    private static let numberSizes: [String: UInt32] = ["flt ": 4, "sp78": 2, "fpe2": 2]

    private struct Reply {
        var result: UInt8
        var dataSize: UInt32
        var dataType: UInt32
        var bytes: [UInt8]
    }

    /// A number key: a temperature (`flt `, `sp78`) or a fan speed (`flt `, `fpe2`).
    func probe(_ key: String) -> SMCKeyProbe {
        guard let info = call(key, selector: Self.readKeyInfo) else { return .failed }
        if info.result == Self.keyNotFound { return .absent }
        guard info.result == 0 else { return .failed }
        let type = Self.string(info.dataType)
        guard let size = Self.numberSizes[type], info.dataSize == size else { return .absent }
        guard let read = call(key, selector: Self.readBytes, dataSize: info.dataSize) else { return .failed }
        if read.result == Self.keyNotFound { return .absent }
        guard read.result == 0, let value = SMCValue.decode(type: type, bytes: Array(read.bytes.prefix(Int(info.dataSize)))),
              value.isFinite, value > -100, value < 20_000 else { return .failed }
        return .value(value)
    }

    /// `FNum`, a `ui8 `. 0 on a fanless Mac; nil when it can't be read.
    func fanCount() -> Int? {
        guard let info = call("FNum", selector: Self.readKeyInfo), info.result == 0, info.dataSize >= 1,
              Self.string(info.dataType) == "ui8 ",
              let read = call("FNum", selector: Self.readBytes, dataSize: info.dataSize), read.result == 0,
              let count = read.bytes.first else { return nil }
        return Int(count)
    }

    /// The classic 80-byte `SMCParamStruct`, built at fixed offsets rather than as a Swift struct,
    /// whose layout comes out at 76 bytes: key at 0, `keyInfo.dataSize` at 28, `keyInfo.dataType`
    /// at 32, result at 40, selector at 42, bytes at 48. The readBytes reply doesn't echo the
    /// size, so callers use the size the keyInfo reply gave.
    private func call(_ key: String, selector: UInt8, dataSize: UInt32 = 0) -> Reply? {
        var input = [UInt8](repeating: 0, count: 80)
        input.withUnsafeMutableBytes {
            $0.storeBytes(of: Self.code(key), toByteOffset: 0, as: UInt32.self)
            $0.storeBytes(of: dataSize, toByteOffset: 28, as: UInt32.self)
        }
        input[42] = selector
        var output = [UInt8](repeating: 0, count: 80)
        var outputSize = output.count
        let result = input.withUnsafeBytes { inputBytes in
            output.withUnsafeMutableBytes { outputBytes in
                IOConnectCallStructMethod(connection, 2, inputBytes.baseAddress, inputBytes.count, outputBytes.baseAddress, &outputSize)
            }
        }
        guard result == KERN_SUCCESS else { return nil }
        return output.withUnsafeBytes {
            Reply(result: output[40], dataSize: $0.load(fromByteOffset: 28, as: UInt32.self),
                  dataType: $0.load(fromByteOffset: 32, as: UInt32.self), bytes: Array(output[48..<80]))
        }
    }

    /// Four ASCII bytes packed most significant first, stored native-endian.
    private static func code(_ key: String) -> UInt32 {
        key.utf8.prefix(4).reduce(0) { $0 << 8 | UInt32($1) }
    }

    private static func string(_ code: UInt32) -> String {
        String(decoding: [24, 16, 8, 0].map { UInt8(truncatingIfNeeded: code >> $0) }, as: UTF8.self)
    }
}

/// The Apple silicon die sensors through the private IOHID event-system client (usage page
/// 0xff00, usage 5). The symbols are looked up with `dlsym`, so a macOS without them reads
/// nothing rather than failing to load. Every service is kept, duplicates of a name included,
/// since one of them may read implausibly while another is fine.
private struct HIDSensors {
    private typealias CreateFn = @convention(c) (CFAllocator?) -> Unmanaged<CFTypeRef>?
    private typealias SetMatchingFn = @convention(c) (CFTypeRef, CFDictionary) -> Void
    private typealias CopyServicesFn = @convention(c) (CFTypeRef) -> Unmanaged<CFArray>?
    private typealias CopyPropertyFn = @convention(c) (CFTypeRef, CFString) -> Unmanaged<CFTypeRef>?
    private typealias CopyEventFn = @convention(c) (CFTypeRef, Int64, Int32, Int64) -> Unmanaged<CFTypeRef>?
    private typealias FloatValueFn = @convention(c) (CFTypeRef, Int32) -> Double

    private struct Symbols {
        let create: CreateFn
        let setMatching: SetMatchingFn
        let copyServices: CopyServicesFn
        let copyProperty: CopyPropertyFn
        let copyEvent: CopyEventFn
        let floatValue: FloatValueFn
    }

    private static func load<T>(_ name: String, as _: T.Type) -> T? {
        guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), name) else { return nil }
        return unsafeBitCast(symbol, to: T.self)
    }

    private static let symbols: Symbols? = {
        guard let create = load("IOHIDEventSystemClientCreate", as: CreateFn.self),
              let setMatching = load("IOHIDEventSystemClientSetMatching", as: SetMatchingFn.self),
              let copyServices = load("IOHIDEventSystemClientCopyServices", as: CopyServicesFn.self),
              let copyProperty = load("IOHIDServiceClientCopyProperty", as: CopyPropertyFn.self),
              let copyEvent = load("IOHIDServiceClientCopyEvent", as: CopyEventFn.self),
              let floatValue = load("IOHIDEventGetFloatValue", as: FloatValueFn.self) else { return nil }
        return Symbols(create: create, setMatching: setMatching, copyServices: copyServices, copyProperty: copyProperty,
                       copyEvent: copyEvent, floatValue: floatValue)
    }()

    private static let temperatureEvent: Int64 = 15
    private static let temperatureField: Int32 = 15 << 16

    private var client: CFTypeRef?
    private var sensors: [(name: String, service: CFTypeRef)] = []
    private var hasNoDieSensors = false

    /// Nil when the client can't be made or has no die sensors (an Intel Mac, which is then not
    /// asked again).
    mutating func read() -> [NamedTemperature]? {
        guard let symbols = Self.symbols, !hasNoDieSensors else { return nil }
        if client == nil {
            guard let made = symbols.create(kCFAllocatorDefault)?.takeRetainedValue() else { return nil }
            symbols.setMatching(made, ["PrimaryUsagePage": 0xff00, "PrimaryUsage": 5] as CFDictionary)
            guard let services = symbols.copyServices(made)?.takeRetainedValue() as? [CFTypeRef] else { return nil }
            client = made
            sensors = services.compactMap { service in
                guard let name = symbols.copyProperty(service, "Product" as CFString)?.takeRetainedValue() as? String,
                      CPUTemperatureAggregation.isCPUDieSensor(name) else { return nil }
                return (name, service)
            }
            hasNoDieSensors = sensors.isEmpty
        }
        let readings = sensors.compactMap { sensor -> NamedTemperature? in
            guard let event = symbols.copyEvent(sensor.service, Self.temperatureEvent, 0, 0)?.takeRetainedValue() else { return nil }
            return NamedTemperature(name: sensor.name, celsius: symbols.floatValue(event, Self.temperatureField))
        }
        if readings.isEmpty {
            self = HIDSensors()
            return nil
        }
        return readings
    }
}
#endif
