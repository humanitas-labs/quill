import AVFoundation
import XCTest

@testable import quill

@MainActor
final class HandyEngineTests: XCTestCase {
    private var root: URL!

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("quill-handy-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    }

    override func tearDown() async throws {
        try FileManager.default.removeItem(at: root)
    }

    private func script(_ body: String) throws -> URL {
        let url = root.appendingPathComponent("fake handy \(UUID().uuidString)")
        try Data(("#!/bin/sh\nset -eu\n" + body + "\n").utf8).write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
        return url
    }

    private func handy(
        models: String = #"[{"id":"installed","is_downloaded":true}]"#,
        transcribe: String = #"echo '{"text":"hello"}'"#
    ) throws -> URL {
        try script(
            """
            case "$1" in
                --help) echo '--transcribe-file --model --list-models --json' ;;
                --list-models) test "$2" = --json; echo '\(models)' ;;
                --transcribe-file)
                    test "$#" -eq 5 && test -f "$2" && test "$3" = --model && test "$5" = --json || exit 2
                    \(transcribe)
                    ;;
                *) exit 2 ;;
            esac
            """)
    }

    private func configuration(_ executable: URL, model: String? = nil) -> [String: Any] {
        var config: [String: Any] = ["engine": "handy", "handy_executable": executable.path]
        config["handy_model"] = model
        return config
    }

    private func audio(duration: Double, name: String = "input with spaces.caf", compressed: Bool = false) throws -> URL {
        let url = root.appendingPathComponent(name)
        let rate = 48_000.0
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: rate, channels: 2))
        var settings = format.settings
        if compressed {
            settings = [AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: rate, AVNumberOfChannelsKey: 2]
        } else {
            settings[AVLinearPCMIsNonInterleaved] = false
        }
        let file = try AVAudioFile(forWriting: url, settings: settings)
        let frames = AVAudioFrameCount(duration * rate)
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: max(1, frames)))
        buffer.frameLength = frames
        for frame in 0..<Int(frames) {
            buffer.floatChannelData![0][frame] = 0
            buffer.floatChannelData![1][frame] = 0.25
        }
        if frames > 0 { try file.write(from: buffer) }
        return url
    }

    func testDefaultStillUsesNativeParakeet() throws {
        XCTAssertTrue(try TranscriptionCoordinator.makeEngine(configuration: [:]) is ParakeetEngine)
        XCTAssertTrue(try TranscriptionCoordinator.makeEngine(configuration: ["engine": "parakeet"]) is ParakeetEngine)
    }

    func testAutoSelectsDownloadedRecommendedModelThenBreaksTiesByID() throws {
        let executable = try handy(
            models: """
                [{"id":"z-recommended","is_downloaded":true,"is_recommended":true},
                 {"id":"b-recommended","is_downloaded":true,"is_recommended":true},
                 {"id":"a-unavailable","is_downloaded":false,"is_recommended":true},
                 {"id":"a-installed","is_downloaded":true}]
                """.replacingOccurrences(of: "\n", with: ""))
        XCTAssertEqual(try TranscriptionCoordinator.makeEngine(configuration: configuration(executable)).model, "b-recommended")
        XCTAssertEqual(try HandyEngine.select(configuration: configuration(executable, model: "a-installed")).model, "a-installed")
        let onlyInstalled = try handy(models: #"[{"id":"unavailable","is_downloaded":false},{"id":"local","is_downloaded":true}]"#)
        XCTAssertEqual(try HandyEngine.select(configuration: configuration(onlyInstalled)).model, "local")
        let report = DoctorReport.checkTranscription(configuration: configuration(onlyInstalled))
        guard case .ok = report.status else { return XCTFail("installed Handy should pass doctor") }
        XCTAssertEqual(report.remediation, "Handy model: local")
    }

    func testNoDownloadedModelOrUnavailableExplicitModelFailsDoctorAndJob() throws {
        let executable = try handy(models: #"[{"id":"missing","is_downloaded":false},{"id":"installed","is_downloaded":true}]"#)
        let noDownloads = try handy(models: #"[{"id":"missing","is_downloaded":false}]"#)
        for (config, message) in [
            (configuration(executable, model: "missing"), "not downloaded"),
            (configuration(executable, model: "does-not-exist"), "unknown"),
            (configuration(noDownloads), "no Handy models are downloaded"),
            (configuration(executable, model: " "), "nonempty string"),
        ] {
            XCTAssertThrowsError(try TranscriptionCoordinator.makeEngine(configuration: config)) {
                XCTAssertTrue(String(describing: $0).contains(message))
            }
            guard case .fail(let detail) = DoctorReport.checkTranscription(configuration: config).status else {
                return XCTFail("doctor must fail for an unusable model")
            }
            XCTAssertTrue(detail.contains(message))
        }
    }

    func testOldCLIAndBrokenInventoryFailReadiness() throws {
        let old = try script("echo 'Handy --toggle-transcription'")
        let brokenInventory = try handy(models: "not JSON")
        for (executable, message) in [(old, "headless JSON CLI"), (brokenInventory, "invalid model inventory")] {
            guard case .fail(let detail) = DoctorReport.checkTranscription(configuration: configuration(executable)).status else {
                return XCTFail("doctor must fail for an unusable executable")
            }
            XCTAssertTrue(detail.contains(message))
        }
    }

    func testDrainsLargeStdoutAndStderrTogether() throws {
        let executable = try script(
            """
            /usr/bin/awk 'BEGIN { printf "{\\"text\\":\\""; for(i=0;i<200000;i++) printf "a"; print "\\"}" }' &
            /usr/bin/awk 'BEGIN { for(i=0;i<200000;i++) printf "e" }' >&2 &
            wait
            """)
        let output = try HandyProcess.run(executable: executable, arguments: [], timeout: 5)
        XCTAssertEqual(try HandyEngine.decodeText(output).count, 200_000)
    }

    func testTimeoutKillsWrapperAndChild() throws {
        let pidFile = root.appendingPathComponent("child-pid")
        let executable = try script("/bin/sleep 30 &\necho $! > '\(pidFile.path)'\nwait")
        XCTAssertThrowsError(try HandyProcess.run(executable: executable, arguments: [], timeout: 1)) {
            XCTAssertTrue(String(describing: $0).contains("timed out"))
        }
        let pid = try String(contentsOf: pidFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        let process = Process()
        let pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: "/bin/ps")
        process.arguments = ["-o", "stat=", "-p", pid]
        process.standardOutput = pipe
        try process.run()
        let state = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        process.waitUntilExit()
        XCTAssertTrue(state.isEmpty || state.hasPrefix("Z"), "child must not still be running")
    }

    func testOutputLimitTerminatesProcessAndKeepsDiagnostics() throws {
        let executable = try script("echo 'model diagnostic' >&2; /usr/bin/yes")
        XCTAssertThrowsError(try HandyProcess.run(executable: executable, arguments: [], timeout: 5)) {
            XCTAssertTrue(String(describing: $0).contains("output limit"))
            XCTAssertTrue(String(describing: $0).contains("model diagnostic"))
        }
    }

    func testCAFConversionPreservesChunkBoundariesAndDownmixes() throws {
        let source = try audio(duration: 2.25, compressed: true)
        try HandyProcess.withTemporaryDirectory { directory in
            let chunks = try HandyAudio.chunks(from: source, in: directory, maxDuration: 1)
            XCTAssertEqual(chunks.map(\.start), [0, 1, 2])
            XCTAssertEqual(chunks.reduce(0) { $0 + $1.duration }, 2.25, accuracy: 0.03)
            let first = try AVAudioFile(forReading: XCTUnwrap(chunks.first?.url))
            XCTAssertEqual(first.fileFormat.sampleRate, 16_000)
            XCTAssertEqual(first.fileFormat.channelCount, 1)
            XCTAssertEqual(first.fileFormat.settings[AVLinearPCMBitDepthKey] as? Int, 16)
            let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: first.processingFormat, frameCapacity: 4096))
            try first.read(into: buffer)
            XCTAssertGreaterThan(abs(buffer.floatChannelData![0][2048]), 0.01)
        }
    }

    func testHandyPreservesSilentChunkTimeAndRemovesTemporaryAudio() async throws {
        let log = root.appendingPathComponent("paths")
        let executable = try handy(
            transcribe: """
                test "$4" = installed
                printf '%s\\n' "$2" >> '\(log.path)'
                case "$2" in
                    *chunk-1.wav) echo '{"text":" "}' ;;
                    *) echo '{"text":" hello ","audio_secs":9999}' ;;
                esac
                """)
        let engine = HandyEngine(selection: try HandyEngine.select(configuration: configuration(executable)), chunkDuration: 1)
        let segments = try await engine.transcribe(audio(duration: 2.25))
        XCTAssertEqual(segments.map(\.text), ["hello", "hello"])
        XCTAssertEqual(segments.map(\.start), [0, 2])
        XCTAssertEqual(segments.map(\.end), [1, 2.25])
        let paths = try String(contentsOf: log, encoding: .utf8).split(separator: "\n")
        XCTAssertEqual(paths.count, 3)
        for path in paths { XCTAssertFalse(FileManager.default.fileExists(atPath: String(path))) }
    }

    func testFailureAfterEarlierSuccessLeavesSessionPendingAndRetrySucceeds() async throws {
        let source = try audio(duration: 2, name: "mic.caf")
        let metadata: [String: Any] = ["files": ["mic": source.lastPathComponent], "start_offset_ms": ["mic": 250]]
        try JSONSerialization.data(withJSONObject: metadata).write(to: root.appendingPathComponent("meta.json"))
        let retry = root.appendingPathComponent("retry")
        let loggedPath = root.appendingPathComponent("chunk-path")
        let executable = try handy(
            transcribe: """
                printf '%s' "$2" > '\(loggedPath.path)'
                case "$2" in
                    *chunk-1.wav) if test ! -f '\(retry.path)'; then echo 'broken model' >&2; exit 4; fi ;;
                esac
                echo '{"text":"recognized"}'
                """)
        let engine = HandyEngine(selection: try HandyEngine.select(configuration: configuration(executable)), chunkDuration: 1)
        let coordinator = TranscriptionCoordinator(engineFactory: { engine })
        let output = root.appendingPathComponent("transcript.json")
        do {
            try await coordinator.transcribe(root)
            XCTFail("expected failure from second chunk")
        } catch {
            XCTAssertTrue(String(describing: error).contains("broken model"))
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: output.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("transcript.md").path))
        let chunk = try String(contentsOf: loggedPath, encoding: .utf8)
        XCTAssertFalse(FileManager.default.fileExists(atPath: URL(fileURLWithPath: chunk).deletingLastPathComponent().path))

        try Data().write(to: retry)
        try await coordinator.transcribe(root)
        let transcript = try JSONDecoder().decode(Transcript.self, from: Data(contentsOf: output))
        XCTAssertEqual(transcript.engine, "handy")
        XCTAssertEqual(transcript.model, "installed")
        XCTAssertEqual(transcript.segments.map(\.start_ms), [250, 1250])
        XCTAssertEqual(transcript.segments.map(\.end_ms), [1250, 2250])
        XCTAssertEqual(transcript.segments.map(\.speaker), ["me", "me"])
    }

    func testInvalidJSONIsProviderFailureAndMalformedAudioIsSkippable() async throws {
        let malformed = root.appendingPathComponent("bad.caf")
        try Data("not audio".utf8).write(to: malformed)
        let executable = try handy(transcribe: #"echo '{"text":42}'"#)
        let engine = HandyEngine(selection: try HandyEngine.select(configuration: configuration(executable)))
        do {
            _ = try await engine.transcribe(malformed)
            XCTFail("expected unreadable audio")
        } catch is UnreadableTranscriptionInput {}
        do {
            _ = try await engine.transcribe(audio(duration: 0.5))
            XCTFail("expected invalid Handy response")
        } catch let error as HandyError {
            XCTAssertTrue(error.description.contains("invalid JSON"))
        }
    }

    /// Optional: point QUILL_HANDY_TEST_AUDIO at a synthetic recording containing “meeting”.
    func testInstalledHandyWithSyntheticSpeech() async throws {
        guard let path = ProcessInfo.processInfo.environment["QUILL_HANDY_TEST_AUDIO"] else {
            throw XCTSkip("set QUILL_HANDY_TEST_AUDIO to verify against installed Handy models")
        }
        let config = ["engine": "handy"] as [String: Any]
        guard case .ok = DoctorReport.checkTranscription(configuration: config).status else {
            return XCTFail("installed Handy and its downloaded model should pass doctor")
        }
        let engine = try TranscriptionCoordinator.makeEngine(configuration: config)
        try await engine.prepare()
        let segments = try await engine.transcribe(URL(fileURLWithPath: path))
        XCTAssertTrue(segments.map(\.text).joined(separator: " ").lowercased().contains("meeting"))
        XCTAssertEqual(segments.first?.start, 0)
        XCTAssertGreaterThan(segments.last?.end ?? 0, 1)
        await engine.release()
    }
}
