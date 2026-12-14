import Foundation

enum GPUUnitKind: String, CaseIterable, Identifiable {
    case mxu
    case limiter
    case alu
    case addressGen = "address_gen"
    case controlFlow = "control_flow"
    case occupancy
    case l1
    case shader

    var id: String { rawValue }

    static let displayUnits: [GPUUnitKind] = [.mxu, .limiter, .alu, .addressGen, .controlFlow, .occupancy, .l1]
    static let coreGridUnits: [GPUUnitKind] = [.mxu, .limiter, .alu, .occupancy, .l1]

    var label: String {
        switch self {
        case .mxu: return "MXU Utilization"
        case .limiter: return "Shader Core Limiter"
        case .alu: return "ALU Utilization"
        case .addressGen: return "Address Gen"
        case .controlFlow: return "Control Flow"
        case .occupancy: return "Compute Occupancy"
        case .l1: return "L1 Total Occupancy"
        case .shader: return "Shader Core Util"
        }
    }

    var shortLabel: String {
        switch self {
        case .mxu: return "MXU"
        case .limiter: return "Limiter"
        case .alu: return "ALU"
        case .addressGen: return "Addr Gen"
        case .controlFlow: return "Ctrl Flow"
        case .occupancy: return "Occupancy"
        case .l1: return "L1 Cache"
        case .shader: return "Shader"
        }
    }

    var cliName: String {
        rawValue.replacingOccurrences(of: "_", with: "-")
    }

    init?(cliArgument: String) {
        let normalized = cliArgument.lowercased().replacingOccurrences(of: "-", with: "_")
        self.init(rawValue: normalized)
    }

    var description: String {
        switch self {
        case .mxu: return "Neural Accelerator matrix-multiply throughput (% peak)"
        case .limiter: return "Instruction Throughput Limiter across shader pipelines (% peak)"
        case .alu: return "F32, F16, Int32/Cond, and complex/convert ALU throughput (% peak)"
        case .addressGen: return "Address Generation unit throughput (% peak)"
        case .controlFlow: return "Control Flow branch and loop throughput (% peak)"
        case .occupancy: return "Compute simdgroups in flight relative to hardware maximum"
        case .l1: return "On-core L1 cache bytes occupied relative to capacity"
        case .shader: return "Combined instruction throughput across MXU, ALU, Address Gen and Control Flow (% peak)"
        }
    }
}

struct GPUUnitReading {
    let kind: GPUUnitKind
    let name: String
    let cores: [Double?]
    let peaks: [Double?]

    var validMeans: [Double] { cores.compactMap { $0 } }
    var validPeaks: [Double] { peaks.compactMap { $0 } }
    var readings: Int { validMeans.count }
    var mean: Double? { validMeans.isEmpty ? nil : validMeans.reduce(0, +) / Double(validMeans.count) }
    var peak: Double? { validPeaks.max() }
    var minCore: Double? { validMeans.min() }
    var maxCore: Double? { validMeans.max() }
    var activeCores: Int { validPeaks.filter { $0 >= 0.5 }.count }

    // Surface core imbalance only when some cores sit idle or lag materially.
    var imbalanceTag: String? {
        guard let peak, peak >= 5, readings > 0 else { return nil }
        if activeCores < readings { return "\(activeCores)/\(readings) cores" }
        if let lo = minCore, let hi = maxCore, hi - lo >= 15 {
            return "\(Int(lo.rounded()))-\(Int(hi.rounded()))%"
        }
        return nil
    }

    var tooltip: String {
        var parts = ["\(name) — \(kind.description)"]
        if let mean { parts.append("Mean \(fixed(mean))%") }
        if let peak { parts.append("Burst peak \(fixed(peak, places: 0))%") }
        if let lo = minCore, let hi = maxCore {
            parts.append("Cores \(fixed(lo))-\(fixed(hi))% (\(activeCores)/\(readings) active)")
        }
        return parts.joined(separator: " | ")
    }

    var summaryJson: [String: Any] {
        ["name": name,
         "mean": mean.map { $0 as Any } ?? NSNull(),
         "peak": peak.map { $0 as Any } ?? NSNull(),
         "min": minCore.map { $0 as Any } ?? NSNull(),
         "max": maxCore.map { $0 as Any } ?? NSNull(),
         "active_cores": activeCores,
         "readings": readings]
    }

    var json: [String: Any] {
        var result = summaryJson
        result["cores"] = cores.map { $0.map { $0 as Any } ?? NSNull() }
        result["peaks"] = peaks.map { $0.map { $0 as Any } ?? NSNull() }
        return result
    }
}

struct CoreReading {
    let id: Int
    let percent: Double?
    var peak: Double? = nil
}

struct CoreColumn {
    let title: String
    let cores: [CoreReading]

    var mean: Double? {
        let values = cores.compactMap(\.percent)
        guard !values.isEmpty, values.count == cores.count else { return nil }
        return values.reduce(0, +) / Double(values.count)
    }
}

struct CoreSummary {
    let label: String
    let value: String
    var unit = "%"
}

struct CoreGroup {
    let title: String
    let summaries: [CoreSummary]
    let detail: String
    let status: String?
    let columns: [CoreColumn]

    var summary: String {
        summaries.map { "\($0.label) \($0.value)\($0.unit)" }.joined(separator: " | ")
    }

    var rowCount: Int { columns.map { $0.cores.count }.max() ?? 0 }

    static func cpu(_ snapshot: Snapshot) -> CoreGroup {
        let rows = snapshot.value("cpu.cores") as? [[String: Any]] ?? []
        let kinds = Array(Set(rows.compactMap { $0["kind"] as? String })).sorted { first, second in
            let order = ["Super", "Performance", "Efficiency", "CPU"]
            return (order.firstIndex(of: first) ?? order.count, first)
                < (order.firstIndex(of: second) ?? order.count, second)
        }
        let groups = kinds.map { kind in
            CoreColumn(title: kind, cores: rows.filter { $0["kind"] as? String == kind }.compactMap { row in
                guard let id = (row["id"] as? NSNumber)?.intValue else { return nil }
                return CoreReading(id: id, percent: (row["utilization"] as? NSNumber)?.doubleValue)
            }.sorted { $0.id < $1.id })
        }
        let columns = groups.flatMap { group in
            stride(from: 0, to: group.cores.count, by: 6).map { start in
                let cores = Array(group.cores[start..<min(start + 6, group.cores.count)])
                let range = " \(cores[0].id)-\(cores[cores.count - 1].id)"
                return CoreColumn(title: group.title + range, cores: cores)
            }
        }
        return CoreGroup(title: "CPU CORES",
                         summaries: groups.map { CoreSummary(label: $0.title, value: fixed($0.mean, places: 0)) },
                         detail: "% time busy since previous sample",
                         status: columns.isEmpty ? "Unavailable" : nil, columns: columns)
    }

    static func gpu(_ sample: GPUCoreSample, unit requested: GPUUnitKind = .mxu) -> CoreGroup {
        let kind = sample.preferredGridUnit(requested)
        let reading = sample.unit(kind)
        let coreValues = reading?.cores ?? sample.cores
        let corePeaks = reading?.peaks
        let columns = (0..<4).map { column in
            let start = column * 10
            // Counter-source ranges, not a claimed physical chip floorplan.
            return CoreColumn(title: "Cores \(start)-\(start + 9)", cores: (start..<(start + 10)).map {
                CoreReading(id: $0, percent: coreValues[$0], peak: corePeaks?[$0])
            })
        }
        let values = coreValues.compactMap { $0 }
        let mean = values.isEmpty ? nil : values.reduce(0, +) / Double(values.count)
        let peak = reading?.peak ?? values.max()
        let countLabel = reading != nil && values.count == 40 ? "Active" : "Readings"
        let countValue = reading != nil && values.count == 40
            ? "\(reading!.activeCores)/40" : "\(values.count)/40"
        let summaries = [CoreSummary(label: "Mean", value: fixed(mean)),
                         CoreSummary(label: reading != nil ? "Burst peak" : "Peak", value: fixed(peak, places: 0)),
                         CoreSummary(label: countLabel, value: countValue, unit: "")]
        let window = sample.windowMilliseconds.map { " | \($0) ms snapshots" } ?? ""
        let title = reading != nil
            ? "GPU CORES | \(kind.label.uppercased()) | % peak"
            : "GPU SHADER THROUGHPUT | % peak"
        return CoreGroup(title: title, summaries: summaries,
                         detail: "\(kind.description)\(window) | \(sample.status)",
                         status: !values.isEmpty ? nil : sample.status == "Starting" ? "Starting"
                            : sample.status.hasPrefix("Stale") ? "Stale" : "Unavailable",
                         columns: columns)
    }
}

struct GPUCoreSample {
    let cores: [Double?]
    let units: [GPUUnitKind: GPUUnitReading]
    let derived: [String: Any]
    let derivedSchema: String?
    let perCorePath: String?
    let sampledAt: Date?
    let windowMilliseconds: Int?
    let status: String

    static func unavailable(_ reason: String) -> GPUCoreSample {
        GPUCoreSample(cores: Array(repeating: nil, count: 40), units: [:], derived: [:],
                      derivedSchema: nil, perCorePath: nil, sampledAt: nil,
                      windowMilliseconds: nil, status: reason)
    }

    func unit(_ kind: GPUUnitKind) -> GPUUnitReading? {
        units[kind]
    }

    func preferredGridUnit(_ requested: GPUUnitKind = .mxu) -> GPUUnitKind {
        if units[requested] != nil { return requested }
        if units[.mxu] != nil { return .mxu }
        return .shader
    }

    private static func decodeSeries(_ raw: Any?) -> [Double?]? {
        guard let list = raw as? [Any], list.count == 40 else { return nil }
        var values: [Double?] = []
        values.reserveCapacity(40)
        for item in list {
            if item is NSNull { values.append(nil); continue }
            guard let number = item as? NSNumber, number.doubleValue.isFinite,
                  (0...100).contains(number.doubleValue) else {
                return nil
            }
            values.append(number.doubleValue)
        }
        return values
    }

    // Both existing research views expose /api: core-only or combined bandwidth.
    static func decode(_ data: Data) throws -> GPUCoreSample {
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return .unavailable("Invalid bridge response")
        }
        let source = root["core"] as? [String: Any] ?? root
        let status = source["status"] as? String ?? root["status"] as? String ?? "unavailable"
        guard ["live", "partial"].contains(status) else {
            return .unavailable(["starting", "idle"].contains(status) ? "Starting"
                : clean(source["error"] as? String ?? "Bridge \(status)"))
        }
        guard let cores = decodeSeries(source["values"] ?? source["cores"]),
              let timestamp = (source["timestamp"] as? NSNumber)?.doubleValue,
              timestamp.isFinite, timestamp > 0, timestamp <= Date().timeIntervalSince1970 + 2 else {
            return .unavailable("Invalid bridge readings")
        }
        var units: [GPUUnitKind: GPUUnitReading] = [:]
        if let rawUnits = source["units"] as? [String: Any] {
            for kind in GPUUnitKind.allCases {
                guard let entry = rawUnits[kind.rawValue] as? [String: Any],
                      let unitCores = decodeSeries(entry["cores"]),
                      let unitPeaks = decodeSeries(entry["peaks"]) else { continue }
                let name = entry["name"] as? String ?? kind.label
                units[kind] = GPUUnitReading(kind: kind, name: name, cores: unitCores, peaks: unitPeaks)
            }
        }
        let derived = source["derived"] as? [String: Any] ?? [:]
        let derivedSchema = source["derived_schema"] as? String
        let perCorePath = source["per_core_path"] as? String
        let partial = units.isEmpty
            ? cores.contains(where: { $0 == nil })
            : GPUUnitKind.displayUnits.contains(where: { (units[$0]?.readings ?? 0) < 40 })
        let window = ((source["window_ms"] ?? root["window_ms"]) as? NSNumber)?.intValue
        return GPUCoreSample(cores: cores, units: units, derived: derived,
                             derivedSchema: derivedSchema, perCorePath: perCorePath,
                             sampledAt: Date(timeIntervalSince1970: timestamp),
                             windowMilliseconds: window ?? 10,
                             status: partial ? "Partial reading" : "Live")
    }

    func json(includePerCore: Bool = false, perCorePathOverride: String? = nil,
              perCoreDerived: [String: Any]? = nil) -> [String: Any] {
        let validCores = cores.compactMap { $0 }
        let shaderUnit = units[.shader]
        var result: [String: Any] = [
            "timestamp": sampledAt.map { $0.timeIntervalSince1970 as Any } ?? NSNull(),
            "window_ms": windowMilliseconds.map { $0 as Any } ?? NSNull(),
            "status": status,
            "mean": (shaderUnit?.mean ?? (validCores.isEmpty ? nil : validCores.reduce(0, +) / Double(validCores.count))).map { $0 as Any } ?? NSNull(),
            "peak": (shaderUnit?.peak ?? validCores.max()).map { $0 as Any } ?? NSNull(),
            "min": (shaderUnit?.minCore ?? validCores.min()).map { $0 as Any } ?? NSNull(),
            "max": (shaderUnit?.maxCore ?? validCores.max()).map { $0 as Any } ?? NSNull(),
            "active_cores": shaderUnit?.activeCores ?? validCores.filter { $0 >= 0.5 }.count,
            "readings": shaderUnit?.readings ?? validCores.count,
            "per_core_path": (perCorePathOverride ?? perCorePath).map { $0 as Any } ?? NSNull(),
        ]
        if includePerCore {
            result["cores"] = cores.map { $0.map { $0 as Any } ?? NSNull() }
        }
        if !units.isEmpty {
            var encodedUnits: [String: Any] = [:]
            for kind in GPUUnitKind.allCases {
                if let reading = units[kind] {
                    encodedUnits[kind.rawValue] = includePerCore ? reading.json : reading.summaryJson
                }
            }
            result["units"] = encodedUnits
        }
        if !derived.isEmpty {
            result["derived"] = derived
            if let derivedSchema { result["derived_schema"] = derivedSchema }
        }
        if includePerCore, let perCoreDerived {
            result["derived_per_core"] = perCoreDerived
        }
        return result
    }

    var json: [String: Any] { json(includePerCore: false) }
}

// An optional loopback source. Never launch a debugger or wait on HTTP in the
// metrics sampler; the CPU/system pulse continues if the bridge is unavailable.
final class GPUReader {
    private let lock = NSLock()
    private let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.connectionProxyDictionary = [:]
        configuration.timeoutIntervalForRequest = 0.75
        configuration.timeoutIntervalForResource = 1
        return URLSession(configuration: configuration)
    }()
    private var pending = false
    private var latest = GPUReadings.unavailable("Bridge not running :8766")

    func refresh() {
        lock.lock()
        guard !pending else { lock.unlock(); return }
        pending = true
        lock.unlock()
        let url = URL(string: "http://127.0.0.1:8766/api")!
        session.dataTask(with: url) { [weak self] data, response, error in
            guard let self else { return }
            let sample: GPUReadings
            if error != nil {
                sample = .unavailable("Bridge not running :8766")
            } else if (response as? HTTPURLResponse)?.statusCode == 200, let data,
                      let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
                sample = GPUReadings(cores: (try? GPUCoreSample.decode(data)) ?? .unavailable("Invalid shader reading"),
                                     bandwidth: GPUBandwidthSample.decode(root))
            } else {
                sample = .unavailable("Bridge request failed")
            }
            self.lock.lock()
            self.latest = sample
            self.pending = false
            self.lock.unlock()
        }.resume()
    }

    func fetchPerCore() -> Data? {
        let semaphore = DispatchSemaphore(value: 0)
        var fetched: Data?
        let url = URL(string: "http://127.0.0.1:8766/api/per-core")!
        session.dataTask(with: url) { data, response, error in
            if error == nil, (response as? HTTPURLResponse)?.statusCode == 200 {
                fetched = data
            }
            semaphore.signal()
        }.resume()
        _ = semaphore.wait(timeout: .now() + 1.0)
        return fetched
    }

    func sample() -> GPUReadings {
        lock.lock()
        let result = latest
        lock.unlock()
        let cores: GPUCoreSample
        if let timestamp = result.cores.sampledAt, Date().timeIntervalSince(timestamp) > 5 {
            cores = .unavailable("Stale bridge reading")
        } else {
            cores = result.cores
        }
        return GPUReadings(cores: cores, bandwidth: result.bandwidth.fresh)
    }
}
