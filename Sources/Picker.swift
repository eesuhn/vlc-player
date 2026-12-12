import Foundation

/// `--pick DIR`: arrow-key menu on the terminal listing the movies in DIR with their saved positions.
/// The menu is drawn on /dev/tty so stdout carries only the result for the Makefile: the chosen movie's
/// absolute path and the start time in seconds, one per line (nothing if the user quits the menu).
enum Picker {
    static func run(dir: String, history: WatchHistory?) -> Int32 {
        let base = URL(fileURLWithPath: dir).standardizedFileURL
        let names = ((try? FileManager.default.contentsOfDirectory(atPath: base.path)) ?? [])
            .filter { !$0.hasPrefix(".") && $0.lowercased().hasSuffix(".mkv") }
            .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
        guard !names.isEmpty else {
            log("no .mkv files in \(dir)/ — move your movies there")
            return 1
        }
        guard let tty = Terminal() else {
            log("--pick needs an interactive terminal")
            return 1
        }
        defer { tty.restore() }

        let saved = history?.entries() ?? [:]
        let width = names.map(\.count).max()!
        let rows = names.map { name -> String in
            let duration = (try? MKVFile(path: base.appendingPathComponent(name).path))?.duration ?? 0
            var row = name.padding(toLength: width, withPad: " ", startingAt: 0) + "   " + formatTime(duration)
            if let p = saved[name]?.position {
                row += "   ▶ " + formatTime(p) + (duration > 0 ? " (\(Int(p / duration * 100)) %)" : "")
            }
            return row
        }
        guard let i = tty.menu("Choose a movie", rows) else { return 0 }
        var start = 0.0
        if let p = saved[names[i]]?.position {
            guard let choice = tty.menu(names[i], ["Resume from \(formatTime(p))", "Start from the beginning"]) else {
                return 0
            }
            if choice == 0 { start = p }
        }
        tty.write("▶ \(names[i])" + (start > 0 ? " from \(formatTime(start))" : "") + "\n")
        print(base.appendingPathComponent(names[i]).path)
        print(start)
        return 0
    }
}

/// /dev/tty in raw mode: keys arrive one at a time without echo. ISIG is off too, so ctrl-C is just a
/// key and `restore()` always gets to run.
private final class Terminal {
    private let fd: Int32
    private var saved = termios()
    private var raw = termios()

    enum Key { case up, down, enter, cancel, other }

    init?() {
        fd = open("/dev/tty", O_RDWR)
        guard fd >= 0 else { return nil }
        guard tcgetattr(fd, &saved) == 0 else { close(fd); return nil }
        raw = saved
        raw.c_lflag &= ~tcflag_t(ICANON | ECHO | ISIG)
        setReadTimeout(nil)
        write("\u{1B}[?25l")                                   // hide the cursor
    }

    func restore() {
        write("\u{1B}[?25h")
        tcsetattr(fd, TCSAFLUSH, &saved)
        close(fd)
    }

    func write(_ s: String) {
        _ = s.withCString { Darwin.write(fd, $0, strlen($0)) }
    }

    /// Shows `items` under `title` and returns the chosen index, or nil when cancelled. Erases itself.
    func menu(_ title: String, _ items: [String]) -> Int? {
        var selected = 0
        func draw() {
            var s = "\u{1B}[1m\(title)\u{1B}[0m  \u{1B}[2m↑/↓ choose · enter select · q quit\u{1B}[0m\n"
            for (i, item) in items.enumerated() {
                s += i == selected ? "\u{1B}[7m › \(item) \u{1B}[0m\n" : "   \(item)\n"
            }
            write(s)
        }
        draw()
        while true {
            let key = readKey()
            write("\u{1B}[\(items.count + 1)A\r\u{1B}[J")          // back to the title line, clear below
            switch key {
            case .enter: return selected
            case .cancel: return nil
            case .up: selected = (selected + items.count - 1) % items.count
            case .down: selected = (selected + 1) % items.count
            case .other: break
            }
            draw()
        }
    }

    /// nil blocks until a byte arrives; otherwise `read` gives up after `deciseconds`. (poll() can't be
    /// used: on macOS it doesn't support tty devices and reports them readable straight away.)
    private func setReadTimeout(_ deciseconds: UInt8?) {
        withUnsafeMutableBytes(of: &raw.c_cc) { cc in
            cc[Int(VMIN)] = deciseconds == nil ? 1 : 0
            cc[Int(VTIME)] = deciseconds ?? 0
        }
        tcsetattr(fd, TCSANOW, &raw)
    }

    private func readByte(timeout deciseconds: UInt8? = nil) -> UInt8? {
        if deciseconds != nil { setReadTimeout(deciseconds) }
        defer { if deciseconds != nil { setReadTimeout(nil) } }
        var c: UInt8 = 0
        return read(fd, &c, 1) == 1 ? c : nil
    }

    private func readKey() -> Key {
        guard let c = readByte() else { return .cancel }
        switch c {
        case 13, 10: return .enter
        case 3, 4, UInt8(ascii: "q"): return .cancel             // ctrl-C, ctrl-D
        case UInt8(ascii: "k"): return .up
        case UInt8(ascii: "j"): return .down
        case 27:
            // Arrows are ESC [ A / ESC O A; a lone ESC (nothing following within 0.1 s) cancels.
            guard let intro = readByte(timeout: 1) else { return .cancel }
            guard intro == UInt8(ascii: "[") || intro == UInt8(ascii: "O"), let code = readByte(timeout: 1) else {
                return .other
            }
            return code == UInt8(ascii: "A") ? .up : code == UInt8(ascii: "B") ? .down : .other
        default: return .other
        }
    }
}
