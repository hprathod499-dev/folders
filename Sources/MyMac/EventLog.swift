import Foundation

/// A small log of requests other apps send to Folders (open, reveal…), in
/// ~/Library/Logs/Folders.log, for working out why a "Show in Finder" button doesn't arrive.
/// Kept under 200 KB.
enum EventLog {
    private static let url = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Logs/Folders.log")
    private static let queue = DispatchQueue(label: "Folders.EventLog")

    static func write(_ line: String) {
        let stamp = ISO8601DateFormatter().string(from: Date())
        queue.async {
            let text = "\(stamp) \(line)\n"
            if let size = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? Int, size > 200_000 {
                try? FileManager.default.removeItem(at: url)
            }
            if let handle = try? FileHandle(forWritingTo: url) {
                handle.seekToEndOfFile()
                handle.write(Data(text.utf8))
                try? handle.close()
            } else {
                try? Data(text.utf8).write(to: url)
            }
        }
    }
}
