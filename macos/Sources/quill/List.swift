import ArgumentParser
import Foundation

/// Print a short index of past sessions under the recordings root.
struct List: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "list",
        abstract: "List recorded sessions and whether a transcript exists."
    )

    @Option(name: .long, help: "Recordings root directory (overrides the config file).")
    var out: String?

    @Flag(name: .long, help: "Also print the first few transcript lines.")
    var preview: Bool = false

    func run() throws {
        let root = Config.resolveRoot(cliOverride: out)
        let fm = FileManager.default
        guard fm.fileExists(atPath: root.path) else {
            print("no recordings yet at \(root.path)")
            return
        }

        let sessions = (try? fm.contentsOfDirectory(
            at: root,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ))?
            .filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true }
            .sorted { $0.lastPathComponent > $1.lastPathComponent }
            ?? []

        if sessions.isEmpty {
            print("no sessions in \(root.path)")
            return
        }

        print("recordings → \(root.path)\n")
        for dir in sessions {
            let meta = dir.appendingPathComponent("meta.json")
            let transcript = dir.appendingPathComponent("transcript.md")
            let json = dir.appendingPathComponent("transcript.json")

            var bits: [String] = [dir.lastPathComponent]
            if fm.fileExists(atPath: meta.path) {
                if let duration = Self.duration(from: meta) {
                    bits.append(duration)
                }
            } else {
                bits.append("incomplete")
            }

            if fm.fileExists(atPath: transcript.path) || fm.fileExists(atPath: json.path) {
                bits.append("transcript ✓")
            } else if fm.fileExists(atPath: meta.path) {
                bits.append("pending transcription")
            }

            print("• " + bits.joined(separator: " · "))

            if preview, fm.fileExists(atPath: transcript.path),
               let text = try? String(contentsOf: transcript, encoding: .utf8)
            {
                let lines = text
                    .split(separator: "\n", omittingEmptySubsequences: false)
                    .prefix(8)
                    .joined(separator: "\n")
                if !lines.isEmpty {
                    print(lines.split(separator: "\n").map { "    \($0)" }.joined(separator: "\n"))
                    print("")
                }
            }
        }
    }

    private static func duration(from metaURL: URL) -> String? {
        guard
            let data = try? Data(contentsOf: metaURL),
            let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return nil }

        if let seconds = json["duration_seconds"] as? Double {
            return format(seconds)
        }
        if let seconds = json["duration"] as? Double {
            return format(seconds)
        }
        return nil
    }

    private static func format(_ interval: TimeInterval) -> String {
        let total = Int(interval)
        let h = total / 3600, m = (total % 3600) / 60, s = total % 60
        return h > 0
            ? String(format: "%d:%02d:%02d", h, m, s)
            : String(format: "%d:%02d", m, s)
    }
}
