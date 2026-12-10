import Foundation

/// Runs the installed Handy binary without bundling a runtime or downloading models.
actor HandyEngine: TranscriptionEngine {
    nonisolated let name = "handy"
    nonisolated let model: String
    private let executable: URL
    private let chunkDuration: TimeInterval
    private let timeout: TimeInterval

    init(selection: Selection, chunkDuration: TimeInterval = 300, timeout: TimeInterval = 600) {
        executable = selection.executable
        model = selection.model
        self.chunkDuration = chunkDuration
        self.timeout = timeout
    }

    struct Selection: Sendable {
        let executable: URL
        let model: String
    }

    static func select(configuration: [String: Any]) throws -> Selection {
        let requestedModel = try option("handy_model", in: configuration)
        let executable = try findExecutable(preferredPath: option("handy_executable", in: configuration))
        return Selection(executable: executable, model: try installedModel(at: executable, requested: requestedModel))
    }

    // Selection already checked readiness and resolved the model ID used for provenance.
    func prepare() async throws {}
    func release() async {}

    func transcribe(_ audio: URL) async throws -> [TranscriptSegment] {
        try HandyProcess.withTemporaryDirectory { directory in
            let chunks = try HandyAudio.chunks(from: audio, in: directory, maxDuration: chunkDuration)
            var segments: [TranscriptSegment] = []
            for chunk in chunks {
                try Task.checkCancellation()
                let output = try HandyProcess.run(
                    executable: executable,
                    arguments: ["--transcribe-file", chunk.url.path, "--model", model, "--json"],
                    timeout: timeout
                )
                let text = try Self.decodeText(output)
                if !text.isEmpty {
                    segments.append(TranscriptSegment(start: chunk.start, end: chunk.start + chunk.duration, text: text))
                }
                try FileManager.default.removeItem(at: chunk.url)
            }
            return segments
        }
    }

    private static func option(_ key: String, in configuration: [String: Any]) throws -> String? {
        guard let value = configuration[key] else { return nil }
        guard let text = value as? String, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
            !text.contains("\0")
        else { throw HandyError("transcription.\(key) must be a nonempty string without NUL characters") }
        return text
    }

    private static func findExecutable(preferredPath: String?) throws -> URL {
        if let preferredPath {
            let url = try HandyProcess.executable(at: preferredPath)
            try HandyProcess.checkExecutable(url)
            return url
        }
        let candidates = [
            "/Applications/Handy.app/Contents/MacOS/handy",
            "/Applications/Handy.app/Contents/MacOS/Handy",
            "~/Applications/Handy.app/Contents/MacOS/handy",
            "~/Applications/Handy.app/Contents/MacOS/Handy",
            "/opt/homebrew/bin/handy",
            "/usr/local/bin/handy",
        ]
        for path in candidates {
            if let url = try? HandyProcess.executable(at: path), (try? HandyProcess.checkExecutable(url)) != nil {
                return url
            }
        }
        throw HandyError("Handy executable not found; install Handy or set transcription.handy_executable")
    }

    private struct Model: Decodable {
        let id: String
        let isDownloaded: Bool
        let isRecommended: Bool?
    }

    private static func installedModel(at executable: URL, requested: String?) throws -> String {
        let help = try HandyProcess.run(executable: executable, arguments: ["--help"], timeout: 5)
        let usage = String(decoding: help, as: UTF8.self)
        guard ["--transcribe-file", "--list-models", "--model", "--json"].allSatisfy(usage.contains) else {
            throw HandyError("this Handy build lacks the headless JSON CLI; install a build with --transcribe-file and --list-models")
        }
        let output = try HandyProcess.run(executable: executable, arguments: ["--list-models", "--json"], timeout: 15)
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        guard let models = try? decoder.decode([Model].self, from: output),
            models.allSatisfy({ !$0.id.isEmpty && !$0.id.contains("\0") })
        else { throw HandyError("Handy --list-models returned an invalid model inventory") }
        if let requested {
            guard let selected = models.first(where: { $0.id == requested }) else {
                throw HandyError("Handy model \"\(requested)\" is unknown; select an ID from handy --list-models")
            }
            guard selected.isDownloaded else {
                throw HandyError("Handy model \"\(requested)\" is not downloaded; download it in Handy first")
            }
            return selected.id
        }
        let downloaded = models.filter(\.isDownloaded)
        let recommended = downloaded.filter { $0.isRecommended == true }
        guard let selected = (recommended.isEmpty ? downloaded : recommended).map(\.id).min() else {
            throw HandyError("no Handy models are downloaded; download a model in Handy first")
        }
        return selected
    }

    static func decodeText(_ output: Data) throws -> String {
        struct Response: Decodable { let text: String }
        guard let response = try? JSONDecoder().decode(Response.self, from: output) else {
            throw HandyError("Handy --transcribe-file returned invalid JSON: expected a text string")
        }
        return response.text.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

struct HandyError: Error, CustomStringConvertible {
    let description: String

    init(_ description: String) { self.description = description }
}
