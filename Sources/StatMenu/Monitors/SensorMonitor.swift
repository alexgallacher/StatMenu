import CStats
import Foundation

/// Temperatures, fans and system power.
///
/// Only sensors with widely agreed meanings get friendly names (see `knownSMCPrefixes`, `knownHIDNames`);
/// everything else is shown under the name the hardware reports.
final class SensorMonitor {
    /// Temperature keys grouped by how often they're read, with the name each is averaged under.
    private var cpuKeys: [String] = []
    private var labelledKeys: [(key: String, name: String)] = []
    private var rawKeys: [(key: String, name: String)] = []
    private var fanCount = 0
    private var didEnumerate = false
    private var cpuCadence = Cadence()
    private var labelledCadence = Cadence()
    private var rawCadence = Cadence()
    private var powerCadence = Cadence()
    private var cpuSMC: [String: [Double]] = [:]
    private var labelledSMC: [String: [Double]] = [:]
    private var rawSMC: [String: [Double]] = [:]
    private var hidKnown: [String: [Double]] = [:]
    private var hidRaw: [String: [Double]] = [:]
    /// Last result; readings that aren't due keep their value from here.
    private var stats = SensorStats()
    /// Fan limits are fixed by the hardware; read once rather than every tick.
    private var fanLimits: [Int: (min: Double, max: Double)] = [:]

    /// SMC key prefixes with established meanings on Apple Silicon.
    private static let knownSMCPrefixes: [String: String] = [
        "Tp": "CPU performance cores",
        "Te": "CPU efficiency cores",
        "Tg": "GPU",
        "TB": "Battery",
    ]

    /// HID sensor name fragments with self-describing meanings.
    private static let knownHIDNames: [(fragment: String, name: String)] = [
        ("NAND", "SSD"),
        ("gas gauge battery", "Battery"),
    ]

    /// SMC prefix of the sensors behind the menu bar temperature.
    private static let menuBarPrefix = "Tp"

    /// `visible` holds the module whose tab is open, if any. Each SMC read is a ~0.2 ms round-trip and a HID
    /// sweep takes ~75 ms, so each group is read only as often as what's on screen needs. Total system power
    /// is the exception: it's a single read, and is integrated into energy used, so it's read every call.
    func sample(visible: Set<Module> = []) -> SensorStats {
        if !didEnumerate { enumerateSMC() }
        func showing(_ modules: Set<Module>) -> Bool { !visible.isDisjoint(with: modules) }
        let refreshCPU = cpuCadence.isDue(every: showing([.cpu, .sensors]) ? 0 : 5)
        let refreshLabelled = labelledCadence.isDue(every: showing([.gpu, .sensors, .battery]) ? 0 : 30)
        let refreshRaw = rawCadence.isDue(every: showing([.sensors]) ? 10 : 60)

        if refreshCPU {
            cpuSMC = Self.read(cpuKeys.map { ($0, Self.knownSMCPrefixes[Self.menuBarPrefix]!) })
        }
        if refreshLabelled { labelledSMC = Self.read(labelledKeys) }
        if refreshRaw {
            rawSMC = Self.read(rawKeys)
            readHID()
        }
        if refreshCPU || refreshLabelled || refreshRaw { updateTemperatures() }

        var power = 0.0
        stats.systemPower = smc_read_value("PSTR", &power) == 0 && power > 0 && power < 1000 ? power : nil
        if powerCadence.isDue(every: showing([.sensors, .battery]) ? 0 : 10) { updateFansAndPower() }
        return stats
    }

    /// Reads each key, grouping plausible temperatures by name.
    private static func read(_ keys: [(key: String, name: String)]) -> [String: [Double]] {
        var result: [String: [Double]] = [:]
        for (key, name) in keys {
            var v = 0.0
            guard smc_read_value(key, &v) == 0, v > 5, v < 130 else { continue }
            result[name, default: []].append(v)
        }
        return result
    }

    private func readHID() {
        hidKnown = [:]
        hidRaw = [:]
        guard let hid = hid_copy_temperature_sensors() as? [[String: Any]] else { return }
        for entry in hid {
            guard let name = entry["name"] as? String, let value = entry["value"] as? Double else { continue }
            if let match = Self.knownHIDNames.first(where: { name.localizedCaseInsensitiveContains($0.fragment) }) {
                hidKnown[match.name, default: []].append(value)
            } else {
                hidRaw[name, default: []].append(value)
            }
        }
    }

    private func updateTemperatures() {
        func averages(_ groups: [String: [Double]]...) -> [String: Double] {
            groups.reduce(into: [String: [Double]]()) { $0.merge($1) { $0 + $1 } }
                .mapValues { $0.reduce(0, +) / Double($0.count) }
        }
        let known = averages(cpuSMC, labelledSMC, hidKnown)
        let raw = averages(rawSMC, hidRaw)
        stats.readings = known.sorted { $0.key < $1.key }.map { SensorReading(name: $0.key, value: $0.value, isRaw: false) }
            + raw.sorted { $0.key < $1.key }.map { SensorReading(name: $0.key, value: $0.value, isRaw: true) }
        stats.cpu = known["CPU performance cores"] ?? Self.intelCPU()
        stats.gpu = known["GPU"]
        stats.ssd = known["SSD"]
        stats.battery = known["Battery"]
    }

    private func updateFansAndPower() {
        stats.fans = []
        for i in 0..<fanCount {
            var rpm = 0.0
            guard smc_read_value("F\(i)Ac", &rpm) == 0 else { continue }
            if fanLimits[i] == nil {
                var lo = 0.0, hi = 0.0
                _ = smc_read_value("F\(i)Mn", &lo)
                _ = smc_read_value("F\(i)Mx", &hi)
                fanLimits[i] = (lo, hi)
            }
            let limits = fanLimits[i]!
            stats.fans.append(FanReading(index: i, rpm: max(rpm, 0), min: limits.min, max: limits.max))
        }
        var battery = 0.0, voltage = 0.0, input = 0.0
        stats.batteryPower = smc_read_value("PPBR", &battery) == 0 && battery >= 0 && battery < 1000 ? battery : nil
        stats.batteryVoltage = smc_read_value("Vb0f", &voltage) == 0 && voltage > 0 && voltage < 30 ? voltage : nil
        stats.adapterInput = smc_read_value("PDTR", &input) == 0 && input >= 0 && input < 1000 ? input : nil
    }

    /// Intel Macs have no Tp keys; they expose documented CPU die / proximity keys instead.
    private static func intelCPU() -> Double? {
        for key in ["TC0D", "TC0E", "TC0P"] {
            var v = 0.0
            if smc_read_value(key, &v) == 0, v > 5, v < 130 { return v }
        }
        return nil
    }

    private func enumerateSMC() {
        didEnumerate = true
        guard smc_open() == 0 else { return }
        var fans = 0.0
        if smc_read_value("FNum", &fans) == 0 { fanCount = Int(fans) }

        let count = smc_key_count()
        guard count > 0 else { return }
        var keyBuffer = [CChar](repeating: 0, count: 5)
        var typeBuffer = [CChar](repeating: 0, count: 5)
        for index in 0..<count {
            guard smc_key_at(Int32(index), &keyBuffer) == 0 else { continue }
            let key = String(cString: keyBuffer)
            guard key.hasPrefix("T"), smc_key_type(key, &typeBuffer) == 0 else { continue }
            let type = String(cString: typeBuffer)
            guard type == "flt " || type == "sp78" else { continue }
            var v = 0.0
            guard smc_read_value(key, &v) == 0, v > 5, v < 130 else { continue }
            let prefix = String(key.prefix(2))
            if prefix == Self.menuBarPrefix {
                cpuKeys.append(key)
            } else if let name = Self.knownSMCPrefixes[prefix] {
                labelledKeys.append((key, name))
            } else {
                rawKeys.append((key, "SMC \(prefix)··"))
            }
        }
    }
}
