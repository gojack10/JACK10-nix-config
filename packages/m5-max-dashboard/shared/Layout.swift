import Foundation

// Each tone is the color the menu popover gives the same text: primary,
// secondary, semibold, or one of its system accent colors.
enum Tone { case plain, muted, heading, green, yellow, orange, red, blue }
struct Piece {
    let text: String
    var tone: Tone = .plain
}
typealias Row = [Piece]
struct Section {
    let title: String
    let rows: [Row]
}

// The popover's level indicators turn yellow at 50 and red at 80, inclusive.
func level(_ percent: Double?) -> Tone {
    guard let percent else { return .plain }
    return percent < 50 ? .green : percent < 80 ? .yellow : .red
}

// The popover's temperatureColor.
func temperatureTone(_ value: Double?) -> Tone {
    guard let value, value.isFinite else { return .muted }
    return value < 70 ? .green : value < 85 ? .orange : .red
}

private let textLabelWidth = 20
private let textBarWidth = 14
private let textValueWidth = 9

private func barPieces(percent: Double?, peak: Double? = nil, neutral: Bool = false) -> Row {
    let filled = percent.map { Int((min(100, max(0, $0)) / 10).rounded()) } ?? 0
    let peakCells = peak.map { max(filled, Int((min(100, max(0, $0)) / 10).rounded())) } ?? filled
    let burst = max(0, peakCells - filled)
    let empty = max(0, 10 - filled - burst)
    var pieces: Row = []
    if filled > 0 {
        pieces.append(Piece(text: String(repeating: "█", count: filled), tone: neutral ? .blue : level(percent)))
    }
    if burst > 0 {
        pieces.append(Piece(text: String(repeating: "▒", count: burst), tone: neutral ? .blue : level(peak)))
    }
    if empty > 0 {
        pieces.append(Piece(text: String(repeating: percent == nil ? "-" : "░", count: empty), tone: .muted))
    }
    return pieces
}

private func metricRow(_ label: String, _ value: String, unit: String = "",
                       percent: Double? = nil, peak: Double? = nil, bar: Bool = false, neutral: Bool = false,
                       child: Bool = false, detail: String = "", alert: String? = nil) -> Row {
    var result = [Piece(text: "  " + rightPad(label, textLabelWidth), tone: child ? .muted : .plain)]
    if bar {
        result += barPieces(percent: percent, peak: peak, neutral: neutral)
        result.append(Piece(text: String(repeating: " ", count: textBarWidth - 10)))
    } else {
        result.append(Piece(text: String(repeating: " ", count: textBarWidth)))
    }
    result.append(Piece(text: leftPad(value, textValueWidth) + " "))
    result.append(Piece(text: rightPad(unit, 6) + detail, tone: .muted))
    if let alert {
        result.append(Piece(text: "  " + alert, tone: .orange))
    }
    return result
}

private func tableRow(_ label: String, _ values: [String], header: Bool = false, tones: [Tone] = []) -> Row {
    let tone: Tone = header ? .muted : .plain
    var row = [Piece(text: "  " + rightPad(label, textLabelWidth) + String(repeating: " ", count: textBarWidth), tone: tone)]
    for (index, value) in values.enumerated() {
        row.append(Piece(text: (index > 0 ? "  " : "") + leftPad(value, textValueWidth),
                         tone: index < tones.count ? tones[index] : tone))
    }
    return row
}

private func coreSection(_ group: CoreGroup) -> Section {
    let cellWidth = 20
    var rows: [Row] = []
    if !group.summaries.isEmpty {
        rows.append([Piece(text: "  " + group.summaries.map {
            rightPad($0.label, 11) + leftPad($0.value, 6) + rightPad($0.unit, 3)
        }.joined(separator: "    "), tone: .muted)])
    }
    if !group.columns.isEmpty {
        rows.append([Piece(text: "  " + group.columns.map { rightPad($0.title, cellWidth) }
            .joined(separator: "    "), tone: .muted)])
    }
    for index in 0..<group.rowCount {
        var pieces: Row = [Piece(text: "  ")]
        for (columnIndex, column) in group.columns.enumerated() {
            if columnIndex > 0 { pieces.append(Piece(text: "    ")) }
            guard index < column.cores.count else {
                pieces.append(Piece(text: String(repeating: " ", count: cellWidth)))
                continue
            }
            let core = column.cores[index]
            pieces.append(Piece(text: leftPad(String(core.id), 2) + " ["))
            pieces += barPieces(percent: core.percent, peak: core.peak)
            pieces.append(Piece(text: "] " + fixed(core.percent, places: 0, width: 3, suffix: "%")))
        }
        rows.append(pieces)
    }
    if let status = group.status { rows.append([Piece(text: "  " + status, tone: .orange)]) }
    return Section(title: group.title, rows: rows)
}

private func gpuUnitsSection(_ sample: GPUCoreSample) -> Section? {
    guard !sample.units.isEmpty else { return nil }
    let window = sample.windowMilliseconds ?? 10
    let rows = GPUUnitKind.displayUnits.map { kind -> Row in
        let unit = sample.units[kind]
        let peakDetail = "peak " + fixed(unit?.peak, places: 0, width: 3, suffix: "%")
        return metricRow(kind.label, fixed(unit?.mean, places: 0), unit: "%",
                         percent: unit?.mean, peak: unit?.peak, bar: true,
                         detail: peakDetail, alert: unit?.imbalanceTag)
    }
    return Section(title: "GPU EXECUTION UNITS | % peak (\(window) ms)", rows: rows)
}

func sections(_ snapshot: Snapshot, gpuUnit: GPUUnitKind = .mxu) -> [Section] {
    func n(_ key: String) -> Double? { snapshot.number(key) }
    func gib(_ key: String) -> String { fixed(n(key)) }
    func share(_ key: String, of total: String) -> String {
        fixed(snapshot.percent(key, of: total), places: 0, width: 3, suffix: "%")
    }
    let total = fixed(n("memory.total_gb"), places: 0) + " GiB"
    let bandwidth = snapshot.bandwidth
    var gpuRows = [
        metricRow("Utilization", fixed(n("gpu.utilization"), places: 0), unit: "%", percent: n("gpu.utilization"), bar: true),
        metricRow("Renderer", fixed(n("gpu.renderer_util"), places: 0), unit: "%"),
        metricRow("Tiler", fixed(n("gpu.tiler_util"), places: 0), unit: "%"),
        metricRow("Clock", fixed(n("gpu.clock_mhz"), places: 0), unit: "MHz",
                  detail: "active " + fixed(n("gpu.active_pct"), places: 0, suffix: "%")),
        metricRow("Power", fixed(n("gpu.power_watts")), unit: "W"),
        metricRow("Shared memory", fixed(n("memory.total_gb"), places: 0), unit: "GiB"),
        metricRow("Allocated", gib("gpu.alloc_sys_mem_gb"), unit: "GiB",
                  percent: snapshot.percent("gpu.alloc_sys_mem_gb", of: "memory.total_gb"), bar: true,
                  detail: share("gpu.alloc_sys_mem_gb", of: "memory.total_gb")),
        metricRow("In use", gib("gpu.in_use_sys_mem_gb"), unit: "GiB",
                  percent: snapshot.percent("gpu.in_use_sys_mem_gb", of: "memory.total_gb"), bar: true,
                  detail: share("gpu.in_use_sys_mem_gb", of: "memory.total_gb")),
        metricRow("Read bandwidth", fixed(bandwidth.read), unit: "GB/s",
                  percent: bandwidth.read.map { $0 * 100 / bandwidth.scale }, bar: true, neutral: true),
        metricRow("Write bandwidth", fixed(bandwidth.write), unit: "GB/s",
                  percent: bandwidth.write.map { $0 * 100 / bandwidth.scale }, bar: true, neutral: true),
        [Piece(text: "  Bandwidth scale | 0-\(fixed(bandwidth.scale, places: 0)) GB/s", tone: .muted)]
    ]
    if bandwidth.status != "Live" {
        gpuRows.append([Piece(text: "  Bandwidth ", tone: .muted),
                        Piece(text: bandwidth.status.lowercased(), tone: .orange)])
    }
    let gpu = Section(title: "GPU | \(clean(snapshot.text("gpu.model"))) | \(fixed(n("gpu.core_count"), places: 0)) cores", rows: gpuRows)
    let cpu = Section(title: "CPU | \(fixed(n("cpu.count"), places: 0)) cores", rows: [
        metricRow("Utilization", fixed(n("cpu.utilization"), places: 0), unit: "%", percent: n("cpu.utilization"), bar: true),
        metricRow("Load 1m", fixed(n("cpu.load_avg"), places: 2))
    ])
    var memoryRows = [metricRow("In use", gib("memory.in_use_gb"), unit: "GiB",
                                percent: snapshot.percent("memory.in_use_gb", of: "memory.total_gb"), bar: true,
                                detail: share("memory.in_use_gb", of: "memory.total_gb"))]
    for (label, key) in [("Free", "free_gb"), ("Active", "active_gb"), ("Wired", "wired_gb"),
                         ("  Kernel (est.)", "wired_context.kernel_baseline_gb"),
                         ("  Other wired (est.)", "wired_context.other_wired_estimate_gb"),
                         ("Inactive", "inactive_gb"), ("Speculative", "speculative_gb"),
                         ("Purgeable", "purgeable_gb"), ("Compressor", "compressor_gb"),
                         ("Reclaimable (est.)", "reclaimable_gb")] {
        memoryRows.append(metricRow(label, gib("memory." + key), unit: "GiB", child: label.hasPrefix(" ")))
    }
    let memory = Section(title: "MEMORY | " + total, rows: memoryRows)
    let ssd = Section(title: "SSD | internal", rows: [
        metricRow("Read", fixed(n("ssd.read_gb_s"), places: 2), unit: "GB/s",
                  detail: fixed(n("ssd.read_ops_s"), places: 0) + " ops/s"),
        metricRow("Write", fixed(n("ssd.write_gb_s"), places: 2), unit: "GB/s",
                  detail: fixed(n("ssd.write_ops_s"), places: 0) + " ops/s"),
        metricRow("Read time", fixed(n("ssd.read_ms_avg"), places: 2), unit: "ms", detail: "per operation")
    ])
    let swap = Section(title: "SWAP | " + fixed(n("swap.total_mb"), places: 0) + " MiB", rows: [
        metricRow("Used", fixed(n("swap.used_mb"), places: 0), unit: "MiB",
                  percent: snapshot.percent("swap.used_mb", of: "swap.total_mb"), bar: true,
                  detail: share("swap.used_mb", of: "swap.total_mb"))
    ])
    let pressure = snapshot.text("memory_pressure")
    let pressureTone: Tone = pressure == "OK" ? .green : pressure == "MODERATE" ? .yellow : pressure == "CRITICAL" ? .red : .plain
    let pressureSection = Section(title: "PRESSURE", rows: [[Piece(text: "  " + pressure, tone: pressureTone)]])
    var thermalRows = [tableRow("Sensor", ["Current", "Peak", "Sensors"], header: true)]
    for (label, key) in [("CPU", "cpu"), ("GPU", "gpu"), ("Memory", "mem"), ("SoC", "soc")] {
        let current = key == "soc" ? n("thermals.soc") : n("thermals.\(key)_max")
        let count = key == "soc" ? (current == nil ? nil : 1) : n("thermals.\(key)_count")
        let peak = n("thermals.\(key)_peak")
        thermalRows.append(tableRow(label, [fixed(current), fixed(peak), fixed(count, places: 0)],
                                    tones: [temperatureTone(current), temperatureTone(peak), .plain]))
    }
    let thermal = Section(title: "THERMALS | °C | peaks since launch", rows: thermalRows)
    let fanCount = Int(n("fans.count") ?? 0)
    var fanRows = [tableRow("Fan", ["RPM", "Min", "Max"], header: true)]
    for index in 0..<fanCount {
        let key = "fans.F\(index)"
        fanRows.append(tableRow("F\(index)", [fixed(n(key + ".rpm"), places: 0),
                                             fixed(n(key + ".min"), places: 0), fixed(n(key + ".max"), places: 0)]))
    }
    let fans = Section(title: "FANS | \(fanCount)", rows: fanRows)
    let top = processSection("TOP CPU", snapshot.value("cpu.top") as? [[String: Any]] ?? [],
                             valueTitle: "CPU %", key: "cpu", places: 1)
    let topMemory = processSection("TOP MEMORY", snapshot.value("memory.top") as? [[String: Any]],
                                   valueTitle: "GiB", key: "gb", places: 2)
    let limit = n("power.charge_limit_pct").map { $0 < 100 ? fixed($0, places: 0, suffix: "%") : "none" } ?? "-"
    let power = Section(title: "POWER", rows: [
        metricRow("Battery", fixed(n("power.battery_pct"), places: 0), unit: "%", detail: "Limit " + limit),
        metricRow("Adapter", fixed(n("power.adapter_watts")), unit: "W"),
        metricRow("System", fixed(n("power.system_watts")), unit: "W"),
        metricRow("Net", n("power.net_watts").map { String(format: "%+.1f", $0) } ?? "-", unit: "W")
    ])
    var result = [cpu, coreSection(.cpu(snapshot)), top, gpu]
    if let units = gpuUnitsSection(snapshot.shaderCores) { result.append(units) }
    result += [coreSection(.gpu(snapshot.shaderCores, unit: gpuUnit)),
               memory, topMemory, swap, pressureSection, ssd, thermal, fans, power]
    return result
}

// Nil rows mean the source is unavailable, not that no process uses the resource.
private func processSection(_ title: String, _ processes: [[String: Any]]?, valueTitle: String,
                            key: String, places: Int) -> Section {
    guard let processes else { return Section(title: title, rows: [[Piece(text: "  Unavailable", tone: .muted)]]) }
    var rows: [Row] = [[Piece(text: "  " + leftPad("PID", 8) + "  " + leftPad(valueTitle, 9) + "  Process", tone: .muted)]]
    for process in processes {
        let pid = (process["pid"] as? NSNumber)?.stringValue ?? "-"
        let value = (process[key] as? NSNumber)?.doubleValue
        rows.append([Piece(text: "  " + leftPad(pid, 8) + "  " + fixed(value, places: places, width: 9)
                           + "  " + clean(process["name"] as? String ?? "-"))])
    }
    return Section(title: title, rows: rows)
}

func dashboard(_ snapshot: Snapshot, gpuUnit: GPUUnitKind = .mxu) -> [Row] {
    let formatter = DateFormatter()
    formatter.dateFormat = "HH:mm:ss"
    let header = " | \(snapshot.text("cpu.model")) | Uptime \(snapshot.uptime) | \(formatter.string(from: snapshot.sampledAt))"
    var rows: [Row] = [[Piece(text: "M5 MAX", tone: .heading), Piece(text: header, tone: .muted)], []]
    for section in sections(snapshot, gpuUnit: gpuUnit) {
        rows.append([Piece(text: section.title, tone: .heading)])
        rows += section.rows
        rows.append([])
    }
    return rows
}
