import Foundation

/// What the player remembers about one movie.
struct WatchEntry: Codable {
    /// Where playback stopped, in seconds; nil once the movie was watched to (nearly) the end.
    var position: Double?
    /// MKV track number of the chosen subtitle track, 0 = off, nil = never chosen.
    var subtitle: Int?
    var updated = Date()
}

/// Per-movie resume position and subtitle choice, kept in one JSON file keyed by file name (so the
/// library folder can move without losing it). Shared by the picker and the player.
final class WatchHistory {
    let path: String

    init(path: String) { self.path = path }

    static func key(for moviePath: String) -> String { (moviePath as NSString).lastPathComponent }

    func entries() -> [String: WatchEntry] {
        guard let data = FileManager.default.contents(atPath: path) else { return [:] }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return (try? decoder.decode([String: WatchEntry].self, from: data)) ?? [:]
    }

    func entry(for moviePath: String) -> WatchEntry? { entries()[Self.key(for: moviePath)] }

    /// Re-reads the file before writing so concurrent writers only lose each other's entry for the same movie.
    func update(_ moviePath: String, _ edit: (inout WatchEntry) -> Void) {
        var all = entries()
        var e = all[Self.key(for: moviePath)] ?? WatchEntry()
        edit(&e)
        e.updated = Date()
        all[Self.key(for: moviePath)] = e
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        do {
            try FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent,
                                                    withIntermediateDirectories: true)
            try encoder.encode(all).write(to: URL(fileURLWithPath: path), options: .atomic)
        } catch {
            log("could not save watch history to \(path): \(error)")
        }
    }

    /// The last 5 % (end credits) counts as finished: the next play starts from the beginning.
    static func resumePosition(_ seconds: Double, duration: Double) -> Double? {
        duration > 0 && seconds < duration * 0.95 && seconds >= 1 ? seconds : nil
    }
}
