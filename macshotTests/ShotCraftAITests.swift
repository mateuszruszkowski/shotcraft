import AppKit
import XCTest

nonisolated final class ShotCraftAITests: XCTestCase {
    func testWAVHeaderExactBytes() {
        let header = VoiceRecorder.makeWAVHeader(dataSize: 32_000)
        let expected: [UInt8] = [
            0x52, 0x49, 0x46, 0x46, 0x24, 0x7d, 0x00, 0x00,
            0x57, 0x41, 0x56, 0x45, 0x66, 0x6d, 0x74, 0x20,
            0x10, 0x00, 0x00, 0x00, 0x01, 0x00, 0x01, 0x00,
            0x80, 0x3e, 0x00, 0x00, 0x00, 0x7d, 0x00, 0x00,
            0x02, 0x00, 0x10, 0x00, 0x64, 0x61, 0x74, 0x61,
            0x00, 0x7d, 0x00, 0x00,
        ]
        XCTAssertEqual(Array(header), expected)
    }

    func testWAVHeaderUsesCustomFormatAndAccountsForRIFFPadding() {
        let header = VoiceRecorder.makeWAVHeader(dataSize: 3, sampleRate: 8_000, channels: 1, bitsPerSample: 8)
        XCTAssertEqual(Array(header[4..<8]), [40, 0, 0, 0])
        XCTAssertEqual(Array(header[24..<32]), [0x40, 0x1f, 0, 0, 0x40, 0x1f, 0, 0])
        XCTAssertEqual(Array(header[32..<36]), [1, 0, 8, 0])
        XCTAssertEqual(Array(header[40..<44]), [3, 0, 0, 0])
    }

    func testTranscriptionMultipartIsByteExactWithLanguage() {
        let wav = Data([0, 255, 13, 10])
        let multipart = OpenAICompatibleTranscriber.buildMultipartBody(
            boundary: "unit-boundary", wavData: wav, model: "whisper-1", language: " pl "
        )
        var expected = Data((
            "--unit-boundary\r\nContent-Disposition: form-data; name=\"file\"; filename=\"clip.wav\"\r\n"
            + "Content-Type: audio/wav\r\n\r\n"
        ).utf8)
        expected.append(wav)
        expected.append(contentsOf: (
            "\r\n--unit-boundary\r\nContent-Disposition: form-data; name=\"model\"\r\n\r\nwhisper-1"
            + "\r\n--unit-boundary\r\nContent-Disposition: form-data; name=\"language\"\r\n\r\npl"
            + "\r\n--unit-boundary--\r\n"
        ).utf8)
        XCTAssertEqual(multipart, expected)
    }

    func testTranscriptionMultipartOmitsUnspecifiedLanguage() {
        for language in [nil, "", " \n ", "auto", " Auto "] as [String?] {
            let body = OpenAICompatibleTranscriber.buildMultipartBody(
                boundary: "limit", wavData: Data("RIFF".utf8), model: "model", language: language
            )
            let text = String(decoding: body, as: UTF8.self)
            XCTAssertFalse(text.contains("name=\"language\""))
            XCTAssertTrue(text.hasSuffix("\r\n--limit--\r\n"))
        }
        XCTAssertEqual(AppleSpeechTranscriber.locale(for: "pl").identifier, "pl-PL")
    }

    func testSettingsDefaultsAndPortableKeys() throws {
        try withSettings { settings, defaults in
            XCTAssertEqual(settings.transcriptionMode, .auto)
            XCTAssertEqual(settings.transcriptionEndpointURL, "")
            XCTAssertEqual(settings.transcriptionModel, "whisper-1")
            XCTAssertEqual(settings.transcriptionLanguage, "pl")
            XCTAssertEqual(settings.transcriptionAPIKey, "")
            XCTAssertEqual(settings.selectedPreset, .clipboardBundle)
            XCTAssertEqual(settings.hermesBinaryPath, "")
            XCTAssertEqual(settings.codexBinaryPath, "")
            XCTAssertEqual(settings.claudeBinaryPath, "")
            XCTAssertEqual(settings.hermesExtraArgs, "")
            XCTAssertEqual(settings.codexExtraArgs, "")
            XCTAssertEqual(settings.claudeExtraArgs, "")
            XCTAssertEqual(settings.customCommandTemplate, "")
            XCTAssertFalse(settings.customCommandUseShell)
            XCTAssertEqual(settings.webhookURL, "")
            XCTAssertEqual(settings.webhookAPIKey, "")
            XCTAssertEqual(settings.recentWorkspaces, [])
            XCTAssertEqual(settings.selectedWorkspace, "")
            XCTAssertEqual(settings.appWorkspaceMap, [:])
            XCTAssertFalse(settings.includeOCRContext)
            XCTAssertTrue(settings.includeAppContext)
            XCTAssertTrue(settings.autoCopyImageOnDispatch)
            XCTAssertTrue(settings.approvedExternalHosts.isEmpty)

            settings.transcriptionMode = .openAICompatible
            settings.selectedPreset = .customCommand
            settings.includeAppContext = false
            XCTAssertEqual(defaults.string(forKey: "aiCaptureTranscriptionMode"), "openai")
            XCTAssertEqual(defaults.string(forKey: "aiCaptureSelectedPreset"), "custom")
            XCTAssertNotNil(defaults.object(forKey: "aiCaptureIncludeAppContext"))
            XCTAssertFalse(settings.includeAppContext)

            let fixture = UUID().uuidString
            defer {
                settings.transcriptionAPIKey = ""
                settings.webhookAPIKey = ""
            }
            settings.transcriptionAPIKey = fixture
            settings.webhookAPIKey = fixture
            XCTAssertNil(defaults.object(forKey: "aiCaptureTranscriptionAPIKey"))
            XCTAssertNil(defaults.object(forKey: "aiCaptureWebhookAPIKey"))
            XCTAssertFalse(defaults.dictionaryRepresentation().values.contains { ($0 as? String) == fixture })
        }
    }

    func testWorkspaceMRUAndSuggestionOrder() throws {
        try withSettings { settings, _ in
            XCTAssertEqual(settings.suggestedWorkspace(forAppName: nil), NSHomeDirectory())
            for index in 0..<12 {
                settings.recordRecentWorkspace("/fixture/project-\(index)")
            }
            XCTAssertEqual(settings.recentWorkspaces, (2...11).reversed().map { "/fixture/project-\($0)" })
            settings.recordRecentWorkspace("/fixture/project-5")
            XCTAssertEqual(settings.recentWorkspaces.filter { $0 == "/fixture/project-5" }.count, 1)
            XCTAssertEqual(settings.recentWorkspaces.count, 10)
            XCTAssertEqual(settings.recentWorkspaces.first, "/fixture/project-5")
            XCTAssertEqual(settings.selectedWorkspace, "/fixture/project-5")
            settings.appWorkspaceMap = ["Xcode": "/fixture/mapped"]
            XCTAssertEqual(settings.suggestedWorkspace(forAppName: "Xcode"), "/fixture/mapped")
            settings.selectedWorkspace = "/fixture/selected"
            XCTAssertEqual(settings.suggestedWorkspace(forAppName: "Other"), "/fixture/selected")
            settings.selectedWorkspace = ""
            XCTAssertEqual(settings.suggestedWorkspace(forAppName: nil), "/fixture/project-5")
        }
    }

    func testOnlyLoopbackAndApprovedHostsAreTrusted() throws {
        try withSettings { settings, _ in
            for local in ["http://localhost:9000/v1/audio", "http://127.0.0.1/health", "http://[::1]:9000/health"] {
                XCTAssertTrue(settings.isHostApprovedOrLocal(local), local)
            }
            for other in ["https://transcription.example.test/v1", "https://localhost.example.test", "file:///localhost",
                          "https://localhost@transcription.example.test", "not a URL"] {
                XCTAssertFalse(settings.isHostApprovedOrLocal(other), other)
            }
            settings.approveHost(for: "https://TRANSCRIPTION.example.test/api")
            XCTAssertEqual(settings.approvedExternalHosts, ["transcription.example.test"])
            XCTAssertTrue(settings.isHostApprovedOrLocal("https://transcription.example.test:8443/health"))
            XCTAssertFalse(settings.isHostApprovedOrLocal("https://sub.transcription.example.test"))
            XCTAssertFalse(settings.isHostApprovedOrLocal("https://transcription.example.test@elsewhere.example.test"))
        }
    }

#if !OFFLINE
    func testTranscriptionAndHealthCheckRequireApprovalBeforeContactingHost() async throws {
        let (settings, _) = try makeSettings()
        let endpoint = "https://transcription.example.test/v1/audio/transcriptions"
        settings.transcriptionEndpointURL = endpoint
        let wav = URL(fileURLWithPath: "/fixture/unused.wav")
        for mode in [AITranscriptionMode.auto, .openAICompatible] {
            settings.transcriptionMode = mode
            do {
                _ = try await TranscriptionService.shared.transcribe(wavURL: wav, settings: settings)
                XCTFail("Expected host approval to be required")
            } catch TranscriptionError.hostApprovalRequired(let host, let url) {
                XCTAssertEqual(host, "transcription.example.test")
                XCTAssertEqual(url, endpoint)
            }
        }
        let status = await TranscriptionService.shared.testConnection(settings: settings)
        guard case .failure(let error) = status,
              case .hostApprovalRequired(let host, _) = error as? TranscriptionError else {
            return XCTFail("Health checks must wait for host approval too")
        }
        XCTAssertEqual(host, "transcription.example.test")
    }
#endif

    func testFixedSourceContainsNoPrivateIPEndpoints() throws {
        let source = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("macshot/AI", isDirectory: true)
        let matcher = try NSRegularExpression(pattern: #"(?<![\d.])(?:\d{1,3}\.){3}\d{1,3}(?![\d.])"#)
        let privateIPv6 = try NSRegularExpression(pattern: #"(?i)(?<![0-9a-f])(?:f[cd][0-9a-f]{2}|fe[89ab][0-9a-f]):[0-9a-f:]"#)
        for file in ["AICaptureSettings.swift", "VoiceRecorder.swift", "TranscriptionService.swift", "AgentDispatcher.swift"] {
            let content = try String(contentsOf: source.appendingPathComponent(file), encoding: .utf8)
            let fullRange = NSRange(content.startIndex..., in: content)
            XCTAssertNil(privateIPv6.firstMatch(in: content, range: fullRange), "Unexpected embedded address in \(file)")
            let matches = matcher.matches(in: content, range: fullRange)
            for match in matches {
                let range = try XCTUnwrap(Range(match.range, in: content))
                let octets = content[range].split(separator: ".").compactMap { Int($0) }
                guard octets.count == 4, octets.allSatisfy({ (0...255).contains($0) }) else { continue }
                let privateAddress = octets[0] == 10
                    || (octets[0] == 172 && (16...31).contains(octets[1]))
                    || (octets[0] == 192 && octets[1] == 168)
                    || (octets[0] == 100 && (64...127).contains(octets[1]))
                    || (octets[0] == 169 && octets[1] == 254)
                XCTAssertFalse(privateAddress, "Unexpected embedded address in \(file)")
            }
        }
    }

    func testTokenizerPreservesQuotedAndEscapedArguments() {
        let input = #"agent "two words" 'three words' four\ words "" '' a" b"' c' "say \"hi\"" 'back\slash'"#
        XCTAssertEqual(AgentDispatcher.tokenizeArguments(input), [
            "agent", "two words", "three words", "four words", "", "", "a b c", "say \"hi\"", #"back\slash"#,
        ])
        XCTAssertEqual(AgentDispatcher.tokenizeArguments(" \t\n "), [])
        XCTAssertEqual(AgentDispatcher.tokenizeArguments(#"agent "unterminated"#), [])
        XCTAssertEqual(AgentDispatcher.tokenizeArguments("agent \\"), [])
    }

    func testHermesAndCodexLaunchSpecifications() throws {
        try withSettings { settings, _ in
            settings.hermesBinaryPath = "/fixture/bin/hermes"
            settings.hermesExtraArgs = #"--profile "My Profile""#
            var job = fixtureJob(preset: .hermes)
            let hermes = try AgentDispatcher.buildLaunchSpec(for: job, settings: settings)
            XCTAssertEqual(hermes.executableURL.path, "/fixture/bin/hermes")
            XCTAssertEqual(hermes.arguments, [
                "chat", "--oneshot", "--image", job.imageURL.path, "--in", job.workspaceURL.path,
                "--query-file", job.promptURL.path, "--profile", "My Profile",
            ])
            XCTAssertEqual(hermes.currentDirectoryURL, job.workspaceURL)
            XCTAssertNil(hermes.stdinData)

            settings.codexBinaryPath = "/fixture/bin/codex"
            settings.codexExtraArgs = #"--model "Example Model""#
            job = fixtureJob(preset: .codex)
            let codex = try AgentDispatcher.buildLaunchSpec(for: job, settings: settings)
            XCTAssertEqual(codex.executableURL.path, "/fixture/bin/codex")
            XCTAssertEqual(codex.arguments, [
                "exec", "-i", job.imageURL.path, "-C", job.workspaceURL.path, "--skip-git-repo-check",
                "-o", job.outputMessageURL.path, "--model", "Example Model", "-",
            ])
            XCTAssertEqual(codex.stdinData, Data(job.promptText.utf8))
            XCTAssertEqual(codex.currentDirectoryURL, job.workspaceURL)
        }
    }

    func testClaudeLaunchSpecIncludesScreenshotAndPromptInStdin() throws {
        try withSettings { settings, _ in
            settings.claudeBinaryPath = "/fixture/bin/claude"
            settings.claudeExtraArgs = "--verbose"
            let job = fixtureJob(preset: .claude)
            let spec = try AgentDispatcher.buildLaunchSpec(for: job, settings: settings)
            XCTAssertEqual(spec.executableURL.path, "/fixture/bin/claude")
            XCTAssertEqual(spec.arguments, ["-p", "-", "--add-dir", job.jobDirectory.path, "--verbose"])
            XCTAssertEqual(spec.currentDirectoryURL, job.workspaceURL)
            let stdin = String(decoding: try XCTUnwrap(spec.stdinData), as: UTF8.self)
            XCTAssertTrue(stdin.contains(job.imageURL.path))
            XCTAssertTrue(stdin.contains(job.promptText))
        }
    }

    func testCustomCommandSubstitutesPathsAsSingleArguments() throws {
        try withSettings { settings, _ in
            settings.customCommandTemplate = #"/bin/echo "{image}" --file={prompt_file} '{cwd}' {job_dir} {context_file}"#
            let job = fixtureJob(preset: .customCommand)
            let spec = try AgentDispatcher.buildLaunchSpec(for: job, settings: settings)
            XCTAssertEqual(spec.executableURL.path, "/bin/echo")
            XCTAssertEqual(spec.arguments, [
                job.imageURL.path, "--file=\(job.promptURL.path)", job.workspaceURL.path,
                job.jobDirectory.path, job.contextURL.path,
            ])
            XCTAssertEqual(spec.currentDirectoryURL, job.workspaceURL)
            XCTAssertNil(spec.stdinData)
            settings.customCommandTemplate = #"/bin/echo "{image}" '"#
            XCTAssertThrowsError(try AgentDispatcher.buildLaunchSpec(for: job, settings: settings))
        }
    }

    func testCustomShellCommandPreservesLiteralPathsAcrossQuotingStyles() throws {
        try withSettings { settings, _ in
            settings.customCommandUseShell = true
            settings.customCommandTemplate = #"/usr/bin/printf '%s\n' {image} "{prompt_file}" '{context_file}'"#
            let job = fixtureJob(preset: .customCommand)
            let spec = try AgentDispatcher.buildLaunchSpec(for: job, settings: settings)
            XCTAssertEqual(spec.executableURL.path, "/bin/zsh")
            XCTAssertEqual(spec.arguments.first, "-lc")
            XCTAssertEqual(spec.currentDirectoryURL, job.workspaceURL)
            // Use the rendered script without sourcing the test runner's interactive shell configuration.
            let process = Process()
            process.executableURL = spec.executableURL
            process.arguments = ["-fc", spec.arguments[1]]
            let output = Pipe()
            process.standardOutput = output
            try process.run()
            let text = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            process.waitUntilExit()
            XCTAssertEqual(process.terminationStatus, 0)
            XCTAssertEqual(text, "\(job.imageURL.path)\n\(job.promptURL.path)\n\(job.contextURL.path)\n")
        }
    }

    @MainActor
    func testPrepareJobAndPruneExpiredJobs() throws {
        try withJobRoot { root in
            let context = AICaptureContext(appName: "Editor", windowTitle: "Untitled", ocrText: "Detected text")
            let expired = try AgentDispatcher().prepareJob(
                image: makeImage(), prompt: "Explain this", preset: .codex,
                workspacePath: "/fixture/workspace", context: context
            )
            let recent = try AgentDispatcher().prepareJob(
                image: makeImage(), prompt: "Keep this", preset: .clipboardBundle, workspacePath: "", context: context
            )
            XCTAssertEqual(expired.jobDirectory, root.appendingPathComponent(expired.id.uuidString, isDirectory: true))
            XCTAssertEqual(expired.imageURL.lastPathComponent, "capture.png")
            XCTAssertEqual(expired.promptURL.lastPathComponent, "prompt.txt")
            XCTAssertEqual(expired.contextURL.lastPathComponent, "context.json")
            XCTAssertEqual(expired.logURL.lastPathComponent, "agent.log")
            XCTAssertEqual(expired.outputMessageURL.lastPathComponent, "last_message.txt")
            let png = try Data(contentsOf: expired.imageURL)
            XCTAssertEqual(Array(png.prefix(8)), [137, 80, 78, 71, 13, 10, 26, 10])
            XCTAssertEqual(NSBitmapImageRep(data: png)?.pixelsWide, 2)
            let prompt = try String(contentsOf: expired.promptURL, encoding: .utf8)
            XCTAssertEqual(prompt, expired.promptText)
            for included in ["Explain this", expired.imageURL.path, "Editor", "Untitled", "Detected text"] {
                XCTAssertTrue(prompt.contains(included), included)
            }
            let json = try JSONDecoder().decode(AICaptureContext.self, from: Data(contentsOf: expired.contextURL))
            XCTAssertEqual(json.appName, "Editor")
            XCTAssertEqual(json.windowTitle, "Untitled")
            XCTAssertEqual(json.ocrText, "Detected text")
            XCTAssertEqual(try Data(contentsOf: expired.logURL), Data())
            XCTAssertEqual(recent.workspaceURL.path, NSHomeDirectory())
            let old = Date().addingTimeInterval(-8 * 86_400)
            let unrelated = root.appendingPathComponent("other-folder", isDirectory: true)
            try FileManager.default.createDirectory(at: unrelated, withIntermediateDirectories: false)
            for url in [expired.jobDirectory, expired.logURL, unrelated] {
                try FileManager.default.setAttributes([.modificationDate: old], ofItemAtPath: url.path)
            }
            AgentDispatcher.pruneExpiredJobs(in: root)
            XCTAssertFalse(FileManager.default.fileExists(atPath: expired.jobDirectory.path))
            XCTAssertTrue(FileManager.default.fileExists(atPath: recent.jobDirectory.path))
            XCTAssertTrue(FileManager.default.fileExists(atPath: unrelated.path))
        }
    }

    @MainActor
    func testDispatchReadsCodexStdinAndCollectsLogAndLastMessage() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let previous = AgentDispatcher.jobsRootDirectory
        AgentDispatcher.jobsRootDirectory = root
        defer {
            AgentDispatcher.jobsRootDirectory = previous
            try? FileManager.default.removeItem(at: root)
        }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let executable = root.appendingPathComponent("fake-codex")
        let script = """
        #!/bin/sh
        while [ "$#" -gt 0 ]; do
            if [ "$1" = -o ]; then
                shift
                output=$1
            fi
            shift
        done
        cat
        printf '\\nagent diagnostics\\n' >&2
        printf 'final answer\\n' > "$output"
        """
        try Data(script.utf8).write(to: executable)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)

        let (settings, _) = try makeSettings()
        settings.codexBinaryPath = executable.path
        settings.autoCopyImageOnDispatch = false
        settings.includeAppContext = false
        let handle = try AgentDispatcher().dispatch(
            image: makeImage(), prompt: "Check stdout and stderr", preset: .codex,
            workspacePath: root.path, context: AICaptureContext(appName: "Omitted", windowTitle: nil, ocrText: "Omitted"),
            settings: settings
        )
        let completed = expectation(description: "CLI completed")
        var chunks = ""
        handle.onLogChunk = { chunks += $0 }
        handle.onCompletion = { _ in completed.fulfill() }
        await fulfillment(of: [completed], timeout: 5)

        let result = try XCTUnwrap(handle.finalResult)
        XCTAssertEqual(result.exitCode, 0)
        XCTAssertTrue(result.succeeded)
        XCTAssertFalse(handle.isRunning)
        XCTAssertEqual(result.summaryText, "final answer")
        XCTAssertTrue(result.logText.contains("Check stdout and stderr"))
        XCTAssertTrue(result.logText.contains("agent diagnostics"))
        XCTAssertFalse(result.logText.contains("Omitted"))
        XCTAssertEqual(chunks, result.logText)
        XCTAssertEqual(try String(contentsOf: handle.job.logURL, encoding: .utf8), result.logText)
        XCTAssertFalse(FileManager.default.fileExists(atPath: handle.job.jobDirectory.appendingPathComponent(".stdin").path))
    }

    private func fixtureJob(preset: AIAgentPreset) -> AgentJob {
        let id = UUID()
        let directory = URL(fileURLWithPath: "/fixture/jobs/it's a $(printf misread); folder/{cwd}", isDirectory: true)
        return AgentJob(
            id: id, preset: preset, jobDirectory: directory, imageURL: directory.appendingPathComponent("capture.png"),
            promptURL: directory.appendingPathComponent("prompt.txt"), contextURL: directory.appendingPathComponent("context.json"),
            logURL: directory.appendingPathComponent("agent.log"),
            outputMessageURL: directory.appendingPathComponent("last_message.txt"),
            workspaceURL: URL(fileURLWithPath: "/fixture/project with spaces", isDirectory: true),
            promptText: "Explain this capture.\n\nApp: Editor",
            context: AICaptureContext(appName: "Editor", windowTitle: nil, ocrText: nil)
        )
    }

    private func makeSettings() throws -> (AICaptureSettings, UserDefaults) {
        let name = "shotcraft.tests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        addTeardownBlock { UserDefaults(suiteName: name)?.removePersistentDomain(forName: name) }
        return (AICaptureSettings(defaults: defaults, keychainService: name), defaults)
    }

    private func withSettings(_ test: (AICaptureSettings, UserDefaults) throws -> Void) throws {
        let (settings, defaults) = try makeSettings()
        try test(settings, defaults)
    }

    @MainActor
    private func withJobRoot(_ test: (URL) throws -> Void) rethrows {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let previous = AgentDispatcher.jobsRootDirectory
        AgentDispatcher.jobsRootDirectory = root
        defer {
            AgentDispatcher.jobsRootDirectory = previous
            try? FileManager.default.removeItem(at: root)
        }
        try test(root)
    }

    private func makeImage() throws -> NSImage {
        let rep = try XCTUnwrap(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: 2, pixelsHigh: 2, bitsPerSample: 8, samplesPerPixel: 4,
            hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 8, bitsPerPixel: 32
        ))
        rep.setColor(NSColor(deviceRed: 1, green: 0, blue: 0, alpha: 1), atX: 0, y: 0)
        let image = NSImage(size: NSSize(width: 2, height: 2))
        image.addRepresentation(rep)
        return image
    }
}
