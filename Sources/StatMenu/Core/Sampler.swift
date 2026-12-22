import Foundation

/// Collects a `Snapshot` of every monitor on a background queue and hands it to the main thread.
final class Sampler {
    var onSnapshot: ((Snapshot) -> Void)?

    private let queue = DispatchQueue(label: "StatMenu.sampler", qos: .utility)
    private var timer: DispatchSourceTimer?
    private let cpu = CPUMonitor()
    private let gpu = GPUMonitor()
    private let memory = MemoryMonitor()
    private let disk = DiskMonitor()
    private let network = NetworkMonitor()
    private let battery = BatteryMonitor()
    private let sensors = SensorMonitor()
    private let processes = ProcessMonitor()
    private let frequency = FrequencyMonitor()
    private let diskProcesses = DiskProcessMonitor()
    private let wifi = WiFiMonitor()
    /// The module whose tab is open, if any. Its values refresh on every tick; everything else that isn't in
    /// the menu bar stays on slower schedules. (A set, so previews can ask for every module at once.)
    private var visible: Set<Module> = []
    private var lastTick: TimeInterval = 0

    func start(interval: TimeInterval) {
        queue.async { [self] in
            timer?.cancel()
            let t = DispatchSource.makeTimerSource(queue: queue)
            // A generous leeway (10% of the interval) lets macOS coalesce this wakeup with other timers.
            t.schedule(deadline: .now() + .milliseconds(300), repeating: interval,
                       leeway: .milliseconds(max(150, Int(interval * 100))))
            t.setEventHandler { [weak self] in self?.tick() }
            timer = t
            t.resume()
        }
    }

    func setDiskSelection(_ bsdName: String?) {
        queue.async { [self] in disk.selected = bsdName }
    }

    func setNetworkInterface(_ bsdName: String?) {
        queue.async { [self] in network.selected = bsdName }
    }

    /// Called when a dropdown opens or changes tab, and with nil when it closes.
    func setVisibleModule(_ module: Module?) {
        queue.async { [self] in
            visible = module.map { [$0] } ?? []
            // Refresh straight away, unless a sample was only just taken: rates over a tiny gap are noise.
            if module != nil, ProcessInfo.processInfo.systemUptime - lastTick > 0.3 { tick() }
        }
    }

    /// Synchronous sample; used for offscreen preview rendering.
    func sampleNow() -> Snapshot {
        queue.sync {
            visible = Set(Module.allCases)
            return autoreleasepool { collect() }
        }
    }

    private func tick() {
        lastTick = ProcessInfo.processInfo.systemUptime
        // Dispatch doesn't promise to drain autoreleased objects after each event, and the IOKit and CoreWLAN
        // calls create plenty; without a pool here they pile up in memory between ticks.
        let snapshot = autoreleasepool { collect() }
        DispatchQueue.main.async { [weak self] in self?.onSnapshot?(snapshot) }
    }

    private func collect() -> Snapshot {
        var s = Snapshot()
        s.cpu = cpu.sample()
        s.gpu = gpu.sample()
        s.sensors = sensors.sample(visible: visible)
        let clocks = frequency.sample(detailed: !visible.isDisjoint(with: [.cpu, .gpu, .battery]))
        s.cpu.clusters = clocks.clusters
        s.gpu.clock = clocks.gpu
        s.cpu.power = clocks.cpuPower
        s.gpu.power = clocks.gpuPower
        s.sensors.powerBreakdown = PowerBreakdown.make(channels: clocks.channelPower, cpu: clocks.cpuPower,
                                                       gpu: clocks.gpuPower, system: s.sensors.systemPower)
        s.memory = memory.sample()
        s.disk = disk.sample(detailed: visible.contains(.disk))
        s.network = network.sample(detailed: visible.contains(.network))
        s.network.wifi = wifi.sample(primaryInterface: s.network.interface, detailed: visible.contains(.network))
        s.battery = battery.sample(detailed: visible.contains(.battery))
        // The fuel gauge refreshes slowly; use the SMC's live readings where they can be trusted.
        if s.battery.present, !s.battery.onAC, let live = s.sensors.batteryPower {
            s.battery.measuredPower = live
        }
        if let live = s.sensors.batteryVoltage, let gauge = s.battery.voltage, abs(live - gauge) / gauge < 0.05 {
            s.battery.voltage = live   // only when it agrees with the gauge's own reading
        }
        if !visible.isDisjoint(with: [.cpu, .memory]), let top = processes.sample() {
            s.topCPU = top.cpu
            s.topMemory = top.memory
        }
        if visible.contains(.disk) { s.topDisk = diskProcesses.sample() }
        return s
    }
}
