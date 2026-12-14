import AppKit
import Darwin

var rawArgs = Array(CommandLine.arguments.dropFirst())
var once = false, watchFlag = false, json = false, showHelp = false, includePerCore = false
var perCoreOutPath: String? = nil
var selectedGPUUnit: GPUUnitKind = .mxu
var index = 0
while index < rawArgs.count {
    let arg = rawArgs[index]
    switch arg {
    case "--once": once = true
    case "--watch": watchFlag = true
    case "--json": json = true
    case "--per-core": includePerCore = true
    case "--per-core-out":
        guard index + 1 < rawArgs.count, !rawArgs[index + 1].isEmpty else {
            FileHandle.standardError.write(Data("m5-max-dashboard: --per-core-out requires a file path\n".utf8))
            exit(2)
        }
        perCoreOutPath = rawArgs[index + 1]
        index += 1
    case "--help", "-h": showHelp = true
    case "--gpu-unit":
        guard index + 1 < rawArgs.count, let unit = GPUUnitKind(cliArgument: rawArgs[index + 1]) else {
            FileHandle.standardError.write(Data("m5-max-dashboard: invalid --gpu-unit (use --help)\n".utf8))
            exit(2)
        }
        selectedGPUUnit = unit
        index += 1
    default:
        if arg.hasPrefix("--gpu-unit=") {
            let value = String(arg.dropFirst("--gpu-unit=".count))
            guard let unit = GPUUnitKind(cliArgument: value) else {
                FileHandle.standardError.write(Data("m5-max-dashboard: invalid --gpu-unit (use --help)\n".utf8))
                exit(2)
            }
            selectedGPUUnit = unit
        } else if arg.hasPrefix("--per-core-out=") {
            let value = String(arg.dropFirst("--per-core-out=".count))
            guard !value.isEmpty else {
                FileHandle.standardError.write(Data("m5-max-dashboard: --per-core-out requires a file path\n".utf8))
                exit(2)
            }
            perCoreOutPath = value
        } else {
            FileHandle.standardError.write(Data("m5-max-dashboard: use --help for usage\n".utf8))
            exit(2)
        }
    }
    index += 1
}
if showHelp {
    let unitList = GPUUnitKind.allCases.map(\.cliName).joined(separator: ", ")
    print("""
    m5-max-dashboard [--once | --watch] [--json] [--per-core] [--per-core-out <path>] [--gpu-unit <unit>]

    System pulse - CPU (all 18 cores), GPU execution units & derived counters, memory/VM, thermals, fans, SSD/NVMe, power rails, AMC bandwidth, PMP0, top CPU and top memory.
    GPU unit, derived counter and AMC memory-controller meters use the bridge at 127.0.0.1:8766.
    Interactive terminals watch by default. Pipes get one snapshot.
      --once                  Print one reading and exit
      --watch                 Refresh every second
      --json                  Emit JSON (all 18 CPU cores + chip-wide GPU summaries; full 40-core GPU detail on disk)
      --per-core              Include full 40-core GPU arrays inline in --json output
      --per-core-out <path>   Write full 40-core GPU detail JSON to <path> and reference it in per_core_path
      --gpu-unit <unit>       Unit for the 40-core GPU grid: \(unitList) (default: mxu)

    Watch keys: j/k or arrows scroll - h/l scroll sideways - g/G start/end - q quit
    """)
    exit(0)
}
if once && watchFlag {
    FileHandle.standardError.write(Data("m5-max-dashboard: use --help for usage\n".utf8))
    exit(2)
}
let terminal = isatty(STDOUT_FILENO) != 0 && ProcessInfo.processInfo.environment["TERM"] != "dumb"
let watch = watchFlag || (terminal && !once && !json)
let screen = terminal && watch && !json
let keyboard = screen && isatty(STDIN_FILENO) != 0

// Accent colors are the popover's own system colors, resolved for the system
// appearance the popover follows and sent as 24-bit color. Primary text keeps
// the terminal's foreground and secondary text is dim.
let accents: [Tone: String] = {
    guard terminal else { return [:] }
    let dark = UserDefaults.standard.string(forKey: "AppleInterfaceStyle") == "Dark"
    let contrast = NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast
    let name: NSAppearance.Name = dark ? (contrast ? .accessibilityHighContrastDarkAqua : .darkAqua)
                                       : (contrast ? .accessibilityHighContrastAqua : .aqua)
    var codes: [Tone: String] = [:]
    NSAppearance(named: name)?.performAsCurrentDrawingAppearance {
        for (tone, color) in [(Tone.green, NSColor.systemGreen), (.yellow, .systemYellow), (.orange, .systemOrange),
                              (.red, .systemRed), (.blue, .systemBlue)] {
            guard let rgb = color.usingColorSpace(.sRGB) else { continue }
            codes[tone] = "38;2;" + [rgb.redComponent, rgb.greenComponent, rgb.blueComponent]
                .map { String(Int(($0 * 255).rounded())) }.joined(separator: ";")
        }
    }
    return codes
}()
var savedTermios = termios()
let hasTermios = keyboard && tcgetattr(STDIN_FILENO, &savedTermios) == 0
if hasTermios {
    // VMIN=0/VTIME=0 makes key reads return at once without O_NONBLOCK. On a
    // terminal, stdin and stdout share one open file, so O_NONBLOCK on stdin
    // would also make stdout writes fail with EAGAIN when the terminal lags.
    var settings = savedTermios
    settings.c_lflag &= ~tcflag_t(ICANON | ECHO)
    withUnsafeMutableBytes(of: &settings.c_cc) { characters in
        characters[Int(VMIN)] = 0
        characters[Int(VTIME)] = 0
    }
    tcsetattr(STDIN_FILENO, TCSANOW, &settings)
}

// Write everything, waiting out a full terminal buffer. The terminal may
// still be non-blocking if another program left it that way.
func writeAll(_ data: Data) {
    data.withUnsafeBytes { buffer in
        guard var pointer = buffer.baseAddress else { return }
        var remaining = buffer.count
        while remaining > 0 {
            let written = Darwin.write(STDOUT_FILENO, pointer, remaining)
            if written > 0 {
                pointer += written
                remaining -= written
            } else if written < 0 && errno == EINTR {
                continue
            } else if written < 0 && errno == EAGAIN {
                var output = pollfd(fd: STDOUT_FILENO, events: Int16(POLLOUT), revents: 0)
                _ = poll(&output, 1, -1)
            } else {
                return
            }
        }
    }
}
func write(_ string: String) { writeAll(Data(string.utf8)) }
func restore() {
    if hasTermios { tcsetattr(STDIN_FILENO, TCSANOW, &savedTermios) }
    if screen { write("\u{1b}[0m\u{1b}[?25h\u{1b}[?1049l") }
}
func render(_ piece: Piece) -> String {
    guard terminal, !piece.text.isEmpty else { return piece.text }
    let style: String
    switch piece.tone {
    case .plain: return piece.text
    case .muted: style = "2"
    case .heading: style = "1"
    case .green, .yellow, .orange, .red, .blue:
        guard let code = accents[piece.tone] else { return piece.text }
        style = code
    }
    return "\u{1b}[\(style)m\(piece.text)\u{1b}[0m"
}

func clipped(_ row: Row, start: Int, width: Int) -> Row {
    var position = 0
    return row.compactMap { piece in
        defer { position += piece.text.count }
        let lower = max(0, start - position)
        let upper = min(piece.text.count, start + width - position)
        guard upper > lower else { return nil }
        return Piece(text: String(piece.text.dropFirst(lower).prefix(upper - lower)), tone: piece.tone)
    }
}

func savePerCore(_ data: Data, to path: String) -> String? {
    let url = URL(fileURLWithPath: path)
    do {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        try data.write(to: url, options: .atomic)
        return url.path
    } catch {
        return nil
    }
}

var signals: [DispatchSourceSignal] = []
for value in [SIGINT, SIGTERM] {
    signal(value, SIG_IGN)
    let source = DispatchSource.makeSignalSource(signal: value, queue: .global())
    source.setEventHandler { restore(); exit(0) }
    source.resume()
    signals.append(source)
}
if screen { write("\u{1b}[?1049h\u{1b}[?25l") }
defer { restore() }

let gpu = GPUReader()
do {
    gpu.refresh()
    // Prime the CPU tick, IOReport, VM and SSD deltas. No lifetime-average
    // percentage masquerading as now.
    _ = try Snapshot(full: true)
    Thread.sleep(forTimeInterval: 1)
    // The bridge samples only while asked, so its reply to the request above
    // predates it. Wait for readings taken since, unless the bridge is down.
    let deadline = Date().addingTimeInterval(3)
    while Date() < deadline {
        gpu.refresh()
        let readings = gpu.sample()
        let waiting = ["Starting", "Stale"]
        guard waiting.contains(where: { readings.cores.status.hasPrefix($0) })
                || waiting.contains(readings.bandwidth.status) else { break }
        Thread.sleep(forTimeInterval: 0.1)
    }
    var nextSample = Date.distantPast
    var rows: [Row] = []
    var vertical = 0, horizontal = 0
    while true {
        var dirty = false
        if Date() >= nextSample {
            gpu.refresh()
            let readings = gpu.sample()
            var savedPath: String? = nil
            var perCoreDerived: [String: Any]? = nil
            if json && (perCoreOutPath != nil || includePerCore) {
                if let perCoreData = gpu.fetchPerCore() {
                    if let target = perCoreOutPath {
                        savedPath = savePerCore(perCoreData, to: target)
                    }
                    if includePerCore,
                       let obj = try? JSONSerialization.jsonObject(with: perCoreData) as? [String: Any] {
                        perCoreDerived = obj["derived"] as? [String: Any]
                    }
                }
            }
            let snapshot = try Snapshot(full: true, shaderCores: readings.cores, bandwidth: readings.bandwidth,
                                        includePerCore: includePerCore, perCorePathOverride: savedPath,
                                        perCoreDerived: perCoreDerived)
            if json {
                writeAll(try snapshot.json())
                write("\n")
            } else {
                rows = dashboard(snapshot, gpuUnit: selectedGPUUnit)
                if !screen { write(rows.map { $0.map(render).joined() }.joined(separator: "\n") + "\n") }
            }
            nextSample = Date().addingTimeInterval(1)
            dirty = true
        }
        if !watch { break }
        var window = winsize()
        _ = ioctl(STDOUT_FILENO, TIOCGWINSZ, &window)
        let height = max(1, Int(window.ws_row == 0 ? 24 : window.ws_row) - 1)
        let width = max(1, Int(window.ws_col == 0 ? 80 : window.ws_col) - 1)
        if hasTermios {
            var bytes = [UInt8](repeating: 0, count: 64)
            let count = read(STDIN_FILENO, &bytes, 64)
            if count > 0 {
                var keys = String(decoding: bytes.prefix(count), as: UTF8.self)
                for (sequence, key) in [("\u{1b}[A", "k"), ("\u{1b}[B", "j"), ("\u{1b}[C", "l"),
                                        ("\u{1b}[D", "h"), ("\u{1b}[5~", "u"), ("\u{1b}[6~", "d")] {
                    keys = keys.replacingOccurrences(of: sequence, with: key)
                }
                if keys.contains("q") { break }
                for key in keys {
                    switch key {
                    case "j": vertical += 1
                    case "k": vertical -= 1
                    case "h": horizontal -= 4
                    case "l": horizontal += 4
                    case "u": vertical -= height
                    case "d": vertical += height
                    case "g": vertical = 0
                    case "G": vertical = rows.count
                    default: break
                    }
                }
                dirty = true
            }
        }
        vertical = min(max(0, rows.count - height), max(0, vertical))
        horizontal = min(max(0, (rows.map { $0.map { $0.text.count }.reduce(0, +) }.max() ?? 0) - width), max(0, horizontal))
        if screen && dirty {
            let visible = rows.dropFirst(vertical).prefix(height).map { clipped($0, start: horizontal, width: width).map(render).joined() }
            let footer = "j/k h/l | g/G | q quit | \(vertical + 1)-\(min(rows.count, vertical + height))/\(rows.count)"
            write("\u{1b}[H\u{1b}[2J" + visible.joined(separator: "\n")
                  + String(repeating: "\n", count: max(1, height - visible.count + 1)) + String(footer.prefix(width)))
        }
        Thread.sleep(forTimeInterval: screen ? 0.05 : 0.1)
    }
} catch {
    restore()
    FileHandle.standardError.write(Data("m5-max-dashboard: \(error.localizedDescription)\n".utf8))
    exit(1)
}
