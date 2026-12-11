import AppKit
import Foundation

nonisolated struct AICaptureContext: Codable, Sendable {
    let appName: String?
    let windowTitle: String?
    let ocrText: String?
}

nonisolated struct AgentJob: Sendable {
    let id: UUID
    let preset: AIAgentPreset
    let jobDirectory: URL
    let imageURL: URL
    let promptURL: URL
    let contextURL: URL
    let logURL: URL
    let outputMessageURL: URL
    let workspaceURL: URL
    let promptText: String
    let context: AICaptureContext
}

nonisolated struct AgentJobResult: Sendable {
    let job: AgentJob
    let exitCode: Int32
    let summaryText: String
    let logText: String
    let succeeded: Bool
}

@MainActor
final class AgentJobHandle {
    let job: AgentJob
    var onLogChunk: ((String) -> Void)?
    var onCompletion: ((AgentJobResult) -> Void)?

    private(set) var isRunning = true
    private(set) var accumulatedLog = ""
    private(set) var finalResult: AgentJobResult?
    fileprivate var cancelWork: (() -> Void)?

    private var logFile: FileHandle?
    private var pendingUTF8 = Data()
    private var cancellationRequested = false
    private var logError: Error?

    fileprivate init(job: AgentJob) throws {
        self.job = job
        logFile = try FileHandle(forWritingTo: job.logURL)
    }

    func cancel() {
        guard isRunning, !cancellationRequested else { return }
        cancellationRequested = true
        cancelWork?()
    }

    fileprivate func appendLog(_ data: Data) {
        guard isRunning, !data.isEmpty else { return }
        do {
            try logFile?.write(contentsOf: data)
        } catch {
            logError = error
        }

        pendingUTF8.append(data)
        let count = Self.completeUTF8PrefixLength(pendingUTF8)
        guard count > 0 else { return }
        let text = String(decoding: pendingUTF8.prefix(count), as: UTF8.self)
        pendingUTF8.removeFirst(count)
        accumulatedLog += text
        onLogChunk?(text)
    }

    fileprivate func finish(exitCode: Int32, summary: String? = nil) {
        guard isRunning else { return }
        isRunning = false
        cancelWork = nil

        if !pendingUTF8.isEmpty {
            let text = String(decoding: pendingUTF8, as: UTF8.self)
            pendingUTF8.removeAll()
            accumulatedLog += text
            onLogChunk?(text)
        }
        try? logFile?.close()
        logFile = nil

        let cancelled = cancellationRequested || exitCode == -1
        let output = summary?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let tail = String(accumulatedLog.suffix(4_000)).trimmingCharacters(in: .whitespacesAndNewlines)
        let fallback = tail.isEmpty && exitCode != 0 ? "Agent exited with code \(exitCode)." : tail
        let result = AgentJobResult(
            job: job,
            exitCode: cancelled ? -1 : (logError != nil && exitCode == 0 ? 1 : exitCode),
            summaryText: cancelled ? "Cancelled."
                : (logError?.localizedDescription ?? (output.isEmpty ? fallback : output)),
            logText: accumulatedLog,
            succeeded: !cancelled && exitCode == 0 && logError == nil
        )
        finalResult = result
        onCompletion?(result)
    }

    private static func completeUTF8PrefixLength(_ data: Data) -> Int {
        let trailingBytes = data.suffix(4)
        var continuationCount = 0
        for byte in trailingBytes.reversed() {
            if byte & 0xC0 == 0x80 {
                continuationCount += 1
                continue
            }
            let expected: Int
            switch byte {
            case 0xC2...0xDF: expected = 1
            case 0xE0...0xEF: expected = 2
            case 0xF0...0xF4: expected = 3
            default: expected = 0
            }
            return continuationCount < expected ? data.count - continuationCount - 1 : data.count
        }
        return data.count
    }
}

@MainActor
final class AgentDispatcher {
    static let shared = AgentDispatcher()
    static var jobsRootDirectory = URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
        .appendingPathComponent("Library/Application Support/ShotCraft/jobs", isDirectory: true)

    func prepareJob(
        image: NSImage, prompt: String, preset: AIAgentPreset, workspacePath: String, context: AICaptureContext
    ) throws -> AgentJob {
        try prepareJob(png: Self.pngData(for: image), prompt: prompt, preset: preset, workspacePath: workspacePath, context: context)
    }

    private func prepareJob(
        png: Data, prompt: String, preset: AIAgentPreset, workspacePath: String, context: AICaptureContext
    ) throws -> AgentJob {
        let id = UUID()
        let directory = Self.jobsRootDirectory.appendingPathComponent(id.uuidString, isDirectory: true)
        let workspace = workspacePath.isEmpty ? NSHomeDirectory() : (workspacePath as NSString).expandingTildeInPath
        let imageURL = directory.appendingPathComponent("capture.png")
        let promptURL = directory.appendingPathComponent("prompt.txt")
        let contextURL = directory.appendingPathComponent("context.json")
        let logURL = directory.appendingPathComponent("agent.log")

        var promptParts = [prompt, "Capture image: \(imageURL.path)"]
        if let app = context.appName, !app.isEmpty { promptParts.append("App: \(app)") }
        if let window = context.windowTitle, !window.isEmpty { promptParts.append("Window: \(window)") }
        if let ocr = context.ocrText, !ocr.isEmpty { promptParts.append("Screenshot OCR:\n\(ocr)") }
        let promptText = promptParts.joined(separator: "\n\n")

        let files = FileManager.default
        try files.createDirectory(at: Self.jobsRootDirectory, withIntermediateDirectories: true)
        try files.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        do {
            try png.write(to: imageURL, options: [.atomic])
            try Data(promptText.utf8).write(to: promptURL, options: [.atomic])
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            try encoder.encode(context).write(to: contextURL, options: [.atomic])
            try Data().write(to: logURL, options: [.atomic])
        } catch {
            try? files.removeItem(at: directory)
            throw error
        }

        return AgentJob(
            id: id, preset: preset, jobDirectory: directory, imageURL: imageURL, promptURL: promptURL,
            contextURL: contextURL, logURL: logURL, outputMessageURL: directory.appendingPathComponent("last_message.txt"),
            workspaceURL: URL(fileURLWithPath: workspace, isDirectory: true), promptText: promptText, context: context
        )
    }

    nonisolated static func buildLaunchSpec(
        for job: AgentJob, settings: AICaptureSettings
    ) throws -> (executableURL: URL, arguments: [String], stdinData: Data?, currentDirectoryURL: URL) {
        let executable: URL
        var arguments: [String]
        var stdinData: Data?
        let workspace = job.workspaceURL
        let image = job.imageURL.path

        switch job.preset {
        case .hermes:
            executable = try executableURL(for: job.preset, settings: settings)
            arguments = ["chat", "--oneshot", "--image", image, "--in", workspace.path, "--query-file", job.promptURL.path]
            arguments += try parseArguments(settings.hermesExtraArgs)
        case .codex:
            executable = try executableURL(for: job.preset, settings: settings)
            arguments = ["exec", "-i", image, "-C", workspace.path, "--skip-git-repo-check", "-o", job.outputMessageURL.path]
            arguments += try parseArguments(settings.codexExtraArgs)
            arguments.append("-")
            stdinData = Data(job.promptText.utf8)
        case .claude:
            executable = try executableURL(for: job.preset, settings: settings)
            arguments = ["-p", "-", "--add-dir", job.jobDirectory.path]
            arguments += try parseArguments(settings.claudeExtraArgs)
            stdinData = Data("Read and inspect the screenshot at this absolute path before answering: \(image)\n\n\(job.promptText)".utf8)
        case .customCommand:
            let template = settings.customCommandTemplate
            guard !template.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw AgentDispatchError.missingCommand
            }
            let values = [
                "{image}": image, "{prompt_file}": job.promptURL.path, "{cwd}": workspace.path,
                "{job_dir}": job.jobDirectory.path, "{context_file}": job.contextURL.path,
            ]
            if settings.customCommandUseShell {
                executable = URL(fileURLWithPath: "/bin/zsh")
                let bindings = values.keys.sorted().enumerated().map { index, placeholder in
                    (placeholder, "SHOTCRAFT_JOB_\(index)")
                }
                let references = Dictionary(uniqueKeysWithValues: bindings)
                let assignments = bindings.compactMap { placeholder, name -> String? in
                    guard template.contains(placeholder), let value = values[placeholder] else { return nil }
                    return "readonly \(name)=\(shellLiteral(value))"
                }
                let command = expandPlaceholders(in: template, using: references, shell: true)
                arguments = ["-lc", (assignments + [command]).joined(separator: "\n")]
            } else {
                let expanded = try parseArguments(template).map { expandPlaceholders(in: $0, using: values, shell: false) }
                guard let command = expanded.first, !command.isEmpty else { throw AgentDispatchError.missingCommand }
                let expandedPath = (command as NSString).expandingTildeInPath
                if expandedPath.hasPrefix("/") {
                    executable = URL(fileURLWithPath: expandedPath)
                    arguments = Array(expanded.dropFirst())
                } else if expandedPath.contains("/") {
                    executable = workspace.appendingPathComponent(expandedPath).standardizedFileURL
                    arguments = Array(expanded.dropFirst())
                } else {
                    executable = URL(fileURLWithPath: "/usr/bin/env")
                    arguments = ["--"] + expanded
                }
            }
        case .clipboardBundle, .webhook:
            throw AgentDispatchError.processNotSupported(job.preset)
        }

        return (executable, arguments, stdinData, workspace)
    }

    func dispatch(
        image: NSImage, prompt: String, preset: AIAgentPreset, workspacePath: String,
        context: AICaptureContext, settings: AICaptureSettings = .shared
    ) throws -> AgentJobHandle {
        let png = try Self.pngData(for: image)
        if settings.autoCopyImageOnDispatch {
            try Self.copy(png: png)
        }
#if OFFLINE
        if preset == .webhook { throw AIEndpointError.networkUnavailable }
#else
        var webhook: URL?
        if preset == .webhook {
            guard !settings.webhookURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw AgentDispatchError.missingWebhook
            }
            webhook = try AIEndpoint.approvedURL(settings.webhookURL, settings: settings)
        }
#endif

        let includedContext = AICaptureContext(
            appName: settings.includeAppContext ? context.appName : nil,
            windowTitle: settings.includeAppContext ? context.windowTitle : nil,
            ocrText: settings.includeOCRContext ? context.ocrText : nil
        )
        let job = try prepareJob(
            png: png, prompt: prompt, preset: preset, workspacePath: workspacePath, context: includedContext
        )
        let handle = try AgentJobHandle(job: job)
        switch preset {
        case .clipboardBundle:
            try Self.copy(png: png, text: "@\(job.imageURL.path)\n\n\(job.promptText)")
            handle.finish(exitCode: 0, summary: "Capture and prompt copied to the clipboard.")
        case .webhook:
#if !OFFLINE
            guard let webhook else { throw AgentDispatchError.missingWebhook }
            startWebhook(handle: handle, endpoint: webhook, apiKey: settings.webhookAPIKey, png: png)
#else
            throw AIEndpointError.networkUnavailable
#endif
        case .hermes, .codex, .claude, .customCommand:
            try startProcess(handle: handle, settings: settings)
        }
        return handle
    }

    static func pruneExpiredJobs(olderThanDays days: Int = 7, in root: URL? = nil) {
        let resolvedRoot = root ?? jobsRootDirectory
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isSymbolicLinkKey, .contentModificationDateKey]
        let files = FileManager.default
        guard days >= 0, let directories = try? files.contentsOfDirectory(
            at: resolvedRoot, includingPropertiesForKeys: Array(keys), options: [.skipsHiddenFiles]
        ) else { return }
        let cutoff = Date().addingTimeInterval(-TimeInterval(days) * 86_400)
        for directory in directories {
            guard UUID(uuidString: directory.lastPathComponent) != nil,
                  let values = try? directory.resourceValues(forKeys: keys),
                  values.isDirectory == true, values.isSymbolicLink != true,
                  let modified = values.contentModificationDate, modified < cutoff else { continue }
            let log = directory.appendingPathComponent("agent.log")
            if let logValues = try? log.resourceValues(forKeys: [.contentModificationDateKey]),
               let logModified = logValues.contentModificationDate, logModified >= cutoff { continue }
            try? files.removeItem(at: directory)
        }
    }

    nonisolated static func tokenizeArguments(_ input: String) -> [String] {
        (try? parseArguments(input)) ?? []
    }

    private nonisolated static func parseArguments(_ input: String) throws -> [String] {
        var arguments: [String] = []
        var token = ""
        var quote: Character?
        var started = false
        var iterator = input.makeIterator()
        while let character = iterator.next() {
            if character == "\\", quote != "'" {
                guard let escaped = iterator.next() else { throw AgentDispatchError.malformedArguments }
                if escaped != "\n" {
                    if quote == "\"", !"\"\\$`".contains(escaped) { token.append("\\") }
                    token.append(escaped)
                    started = true
                }
            } else if let activeQuote = quote {
                if character == activeQuote {
                    quote = nil
                } else {
                    token.append(character)
                }
            } else if character == "'" || character == "\"" {
                quote = character
                started = true
            } else if character.isWhitespace {
                if started { arguments.append(token) }
                token = ""
                started = false
            } else {
                token.append(character)
                started = true
            }
        }
        guard quote == nil else { throw AgentDispatchError.malformedArguments }
        if started { arguments.append(token) }
        return arguments
    }

    private nonisolated static func expandPlaceholders(
        in template: String, using values: [String: String], shell: Bool
    ) -> String {
        var output = ""
        var index = template.startIndex
        var quote: Character?
        while index < template.endIndex {
            let character = template[index]
            if character == "{", let end = template[index...].firstIndex(of: "}"),
               let value = values[String(template[index...end])] {
                if shell {
                    let expansion = "${\(value)}"
                    switch quote {
                    case "'": output += "'\"\(expansion)\"'"
                    case "\"": output += expansion
                    default: output += "\"\(expansion)\""
                    }
                } else {
                    output += value
                }
                index = template.index(after: end)
                continue
            }

            output.append(character)
            index = template.index(after: index)
            if shell, character == "\\", quote != "'", index < template.endIndex {
                output.append(template[index])
                index = template.index(after: index)
            } else if shell, character == "'" || character == "\"" {
                if quote == character {
                    quote = nil
                } else if quote == nil {
                    quote = character
                }
            }
        }
        return output
    }

    private nonisolated static func shellLiteral(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    private nonisolated static func executableURL(for preset: AIAgentPreset, settings: AICaptureSettings) throws -> URL {
        guard let path = settings.resolveBinaryPath(for: preset) else {
            throw AgentDispatchError.binaryNotFound(preset)
        }
        return URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
    }

    private static func pngData(for image: NSImage) throws -> Data {
        guard let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil),
              let png = NSBitmapImageRep(cgImage: cgImage).representation(using: .png, properties: [:]) else {
            throw AgentDispatchError.imageEncodingFailed
        }
        return png
    }

    private static func copy(png: Data, text: String? = nil) throws {
        let pasteboard = NSPasteboard.general
        let item = NSPasteboardItem()
        item.setData(png, forType: .png)
        if let text { item.setString(text, forType: .string) }
        pasteboard.clearContents()
        guard pasteboard.writeObjects([item]) else { throw AgentDispatchError.clipboardWriteFailed }
    }

    private func startProcess(handle: AgentJobHandle, settings: AICaptureSettings) throws {
        let job = handle.job
        let spec = try Self.buildLaunchSpec(for: job, settings: settings)
        let process = Process()
        let pipe = Pipe()
        process.executableURL = spec.executableURL
        process.arguments = spec.arguments
        process.currentDirectoryURL = spec.currentDirectoryURL
        process.environment = settings.launchEnvironment()
        process.standardOutput = pipe
        process.standardError = pipe

        // Stdin belongs to this process. A file keeps launching and cancellation independent of pipe backpressure.
        var inputFile: FileHandle?
        defer { try? inputFile?.close() }
        if let data = spec.stdinData {
            let inputURL = job.jobDirectory.appendingPathComponent(".stdin")
            defer { try? FileManager.default.removeItem(at: inputURL) }
            try data.write(to: inputURL)
            inputFile = try FileHandle(forReadingFrom: inputURL)
        }
        process.standardInput = inputFile ?? FileHandle.nullDevice

        let output = ProcessOutput(handle: handle)
        pipe.fileHandleForReading.readabilityHandler = { file in
            let data = file.availableData
            if data.isEmpty { file.readabilityHandler = nil }
            DispatchQueue.main.async { output.receive(data) }
        }
        process.terminationHandler = { [weak pipe] process in
            let exitCode = process.terminationStatus
            DispatchQueue.main.async { [weak pipe] in
                output.processExited(exitCode, pipe: pipe)
            }
        }
        do {
            try process.run()
        } catch {
            pipe.fileHandleForReading.readabilityHandler = nil
            process.terminationHandler = nil
            throw error
        }
        handle.cancelWork = {
            if process.isRunning { process.terminate() }
        }
    }

#if !OFFLINE
    private func startWebhook(handle: AgentJobHandle, endpoint: URL, apiKey: String, png: Data) {
        let task = Task {
            var buffer = Data()
            do {
                let job = handle.job
                let boundary = UUID().uuidString
                let context = try Data(contentsOf: job.contextURL)
                var form = AIMultipartForm(boundary: boundary)
                form.append("image", filename: "capture.png", contentType: "image/png", data: png)
                form.append("prompt", data: Data(job.promptText.utf8))
                form.append("context", contentType: "application/json", data: context)
                var request = AIEndpoint.request(url: endpoint, apiKey: apiKey)
                request.httpMethod = "POST"
                request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
                request.httpBody = form.finished()

                let (bytes, response) = try await URLSession.shared.bytes(for: request, delegate: AIEndpoint.noRedirects)
                for try await byte in bytes {
                    buffer.append(byte)
                    if byte == 10 || buffer.count == 4_096 {
                        handle.appendLog(buffer)
                        buffer.removeAll(keepingCapacity: true)
                    }
                }
                handle.appendLog(buffer)
                buffer.removeAll()
                try AIEndpoint.checkResponse(response, body: String(handle.accumulatedLog.prefix(2_048)))
                handle.finish(exitCode: 0, summary: handle.accumulatedLog.isEmpty ? "Webhook completed." : nil)
            } catch {
                handle.appendLog(buffer)
                if Task.isCancelled {
                    handle.finish(exitCode: -1)
                } else {
                    handle.finish(exitCode: 1, summary: error.localizedDescription)
                }
            }
        }
        handle.cancelWork = { task.cancel() }
    }
#endif
}

@MainActor
private final class ProcessOutput {
    private let handle: AgentJobHandle
    private var exitCode: Int32?
    private var reachedEOF = false

    init(handle: AgentJobHandle) {
        self.handle = handle
    }

    func receive(_ data: Data) {
        if data.isEmpty {
            reachedEOF = true
            finishIfReady()
        } else {
            handle.appendLog(data)
        }
    }

    func processExited(_ exitCode: Int32, pipe: Pipe?) {
        self.exitCode = exitCode
        finishIfReady()
        if !reachedEOF {
            // A detached descendant may keep the inherited pipe open after the agent exits.
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
                guard !self.reachedEOF else { return }
                pipe?.fileHandleForReading.readabilityHandler = nil
                self.reachedEOF = true
                self.finishIfReady()
            }
        }
    }

    private func finishIfReady() {
        guard reachedEOF, let exitCode, handle.isRunning else { return }
        let output = handle.job.preset == .codex
            ? try? String(contentsOf: handle.job.outputMessageURL, encoding: .utf8) : nil
        handle.finish(exitCode: exitCode, summary: output)
    }
}

private nonisolated enum AgentDispatchError: LocalizedError {
    case imageEncodingFailed
    case clipboardWriteFailed
    case binaryNotFound(AIAgentPreset)
    case missingCommand
    case malformedArguments
    case missingWebhook
    case processNotSupported(AIAgentPreset)

    var errorDescription: String? {
        switch self {
        case .imageEncodingFailed: return "ShotCraft could not encode the capture as PNG."
        case .clipboardWriteFailed: return "ShotCraft could not write the capture to the clipboard."
        case .binaryNotFound(let preset): return "Set the executable path for \(preset.displayName) in Settings."
        case .missingCommand: return "Enter a custom command in Settings."
        case .malformedArguments: return "Close any open quotes or escapes in the command arguments."
        case .missingWebhook: return "Enter a webhook URL in Settings."
        case .processNotSupported(let preset): return "\(preset.displayName) does not launch a process."
        }
    }
}
