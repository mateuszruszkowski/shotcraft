import Foundation
import Speech

nonisolated protocol TranscriptionProvider: Sendable {
    func transcribe(wavURL: URL, language: String?) async throws -> String
}

nonisolated enum TranscriptionError: LocalizedError, Sendable {
    case missingEndpoint
    case invalidEndpoint(String)
    case hostApprovalRequired(host: String, url: String)
    case httpError(statusCode: Int, body: String)
    case emptyTranscript
    case speechRecognizerUnavailable
    case speechPermissionDenied
    case allProvidersFailed([String])

    var errorDescription: String? {
        switch self {
        case .missingEndpoint:
            return "Enter a transcription endpoint."
        case .invalidEndpoint:
            return "Enter a valid HTTP or HTTPS endpoint."
        case .hostApprovalRequired(let host, _):
            return "Approve \(host) before sending any capture data."
        case .httpError(let code, let body):
            return body.isEmpty ? "The server returned HTTP \(code)." : "HTTP \(code): \(body)"
        case .emptyTranscript:
            return "No speech was transcribed."
        case .speechRecognizerUnavailable:
            return "Apple Speech is unavailable for the selected language."
        case .speechPermissionDenied:
            return "Allow speech recognition in System Settings to use Apple Speech."
        case .allProvidersFailed(let errors):
            return errors.joined(separator: "\n")
        }
    }
}

nonisolated struct OpenAICompatibleTranscriber: TranscriptionProvider {
    let endpoint: URL
    let model: String
    let apiKey: String

    @concurrent
    func transcribe(wavURL: URL, language: String?) async throws -> String {
#if OFFLINE
        throw AIEndpointError.networkUnavailable
#else
        let boundary = UUID().uuidString
        var request = AIEndpoint.request(url: endpoint, apiKey: apiKey)
        request.httpMethod = "POST"
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        request.httpBody = try Self.buildMultipartBody(
            boundary: boundary, wavData: Data(contentsOf: wavURL), model: model, language: language
        )
        let (data, response) = try await URLSession.shared.data(for: request, delegate: AIEndpoint.noRedirects)
        try AIEndpoint.checkResponse(response, body: String(decoding: data.prefix(2048), as: UTF8.self))

        struct Response: Decodable { let text: String }
        let transcript: String
        if let decoded = try? JSONDecoder().decode(Response.self, from: data) {
            transcript = decoded.text
        } else if (try? JSONSerialization.jsonObject(with: data)) != nil {
            throw TranscriptionError.emptyTranscript
        } else {
            transcript = String(decoding: data, as: UTF8.self)
        }
        let trimmed = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw TranscriptionError.emptyTranscript }
        return trimmed
#endif
    }

    static func buildMultipartBody(boundary: String, wavData: Data, model: String, language: String?) -> Data {
        var form = AIMultipartForm(boundary: boundary)
        form.append("file", filename: "clip.wav", contentType: "audio/wav", data: wavData)
        form.append("model", data: Data(model.utf8))
        if let language = language?.trimmingCharacters(in: .whitespacesAndNewlines),
           !language.isEmpty, language.lowercased() != "auto" {
            form.append("language", data: Data(language.utf8))
        }
        return form.finished()
    }
}

nonisolated struct AppleSpeechTranscriber: TranscriptionProvider {
    static func locale(for language: String?) -> Locale {
        let language = language?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        switch language.lowercased() {
        case "", "auto": return .current
        case "pl": return Locale(identifier: "pl-PL")
        default: return Locale(identifier: language)
        }
    }

    @MainActor
    func transcribe(wavURL: URL, language: String?) async throws -> String {
        var authorization = SFSpeechRecognizer.authorizationStatus()
        if authorization == .notDetermined {
            authorization = await withCheckedContinuation { continuation in
                SFSpeechRecognizer.requestAuthorization { continuation.resume(returning: $0) }
            }
        }
        try Task.checkCancellation()
        guard authorization == .authorized else { throw TranscriptionError.speechPermissionDenied }
        guard let recognizer = SFSpeechRecognizer(locale: Self.locale(for: language)), recognizer.isAvailable else {
            throw TranscriptionError.speechRecognizerUnavailable
        }

        let deadline = ProcessInfo.processInfo.systemUptime + 15
        if recognizer.supportsOnDeviceRecognition {
            do {
                return try await SpeechRecognitionAttempt().recognize(
                    recognizer, wavURL: wavURL, onDevice: true, deadline: deadline
                )
            } catch {
                try Task.checkCancellation()
#if OFFLINE
                throw error
#endif
            }
        }
#if OFFLINE
        throw TranscriptionError.speechRecognizerUnavailable
#else
        return try await SpeechRecognitionAttempt().recognize(
            recognizer, wavURL: wavURL, onDevice: false, deadline: deadline
        )
#endif
    }
}

nonisolated final class TranscriptionService: Sendable {
    static let shared = TranscriptionService()

    func transcribe(wavURL: URL, settings: AICaptureSettings = .shared) async throws -> String {
        let language = settings.transcriptionLanguage
        let mode = settings.transcriptionMode
        let endpoint = settings.transcriptionEndpointURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let apple = AppleSpeechTranscriber()

        if mode == .appleSpeech || (mode == .auto && endpoint.isEmpty) {
            return try await apple.transcribe(wavURL: wavURL, language: language)
        }

#if OFFLINE
        if mode == .auto {
            return try await apple.transcribe(wavURL: wavURL, language: language)
        }
#endif
        let url = try AIEndpoint.approvedURL(endpoint, settings: settings)
        let openAI = OpenAICompatibleTranscriber(
            endpoint: url, model: settings.transcriptionModel, apiKey: settings.transcriptionAPIKey
        )
        do {
            return try await openAI.transcribe(wavURL: wavURL, language: language)
        } catch {
            try Task.checkCancellation()
            guard mode == .auto, Self.canFallBack(after: error) else { throw error }
            let remoteError = error.localizedDescription
            do {
                return try await apple.transcribe(wavURL: wavURL, language: language)
            } catch {
                try Task.checkCancellation()
                throw TranscriptionError.allProvidersFailed([
                    "OpenAI-compatible: \(remoteError)", "Apple Speech: \(error.localizedDescription)",
                ])
            }
        }
    }

    func testConnection(settings: AICaptureSettings = .shared) async -> Result<String, Error> {
        do {
            let mode = settings.transcriptionMode
            let endpoint = settings.transcriptionEndpointURL.trimmingCharacters(in: .whitespacesAndNewlines)
            if mode == .appleSpeech || (mode == .auto && endpoint.isEmpty) {
                return try await Self.checkAppleSpeech(language: settings.transcriptionLanguage)
            }

#if OFFLINE
            if mode == .auto {
                return try await Self.checkAppleSpeech(language: settings.transcriptionLanguage)
            }
            throw AIEndpointError.networkUnavailable
#else
            let url = try AIEndpoint.approvedURL(endpoint, settings: settings)
            guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
                throw TranscriptionError.invalidEndpoint(endpoint)
            }
            components.path = "/health"
            components.query = nil
            components.fragment = nil
            guard let healthURL = components.url else { throw TranscriptionError.invalidEndpoint(endpoint) }
            let request = AIEndpoint.request(url: healthURL, apiKey: settings.transcriptionAPIKey)
            let (body, response) = try await URLSession.shared.data(for: request, delegate: AIEndpoint.noRedirects)
            try AIEndpoint.checkResponse(response, body: String(decoding: body.prefix(2048), as: UTF8.self))
            return .success("Transcription endpoint is reachable.")
#endif
        } catch {
            return .failure(error)
        }
    }

    @MainActor
    private static func checkAppleSpeech(language: String) throws -> Result<String, Error> {
        guard let recognizer = SFSpeechRecognizer(locale: AppleSpeechTranscriber.locale(for: language)),
              recognizer.isAvailable else { throw TranscriptionError.speechRecognizerUnavailable }
#if OFFLINE
        guard recognizer.supportsOnDeviceRecognition else { throw TranscriptionError.speechRecognizerUnavailable }
#endif
        let authorization = SFSpeechRecognizer.authorizationStatus()
        guard authorization != .denied, authorization != .restricted else {
            throw TranscriptionError.speechPermissionDenied
        }
        return .success("Apple Speech is available for \(recognizer.locale.identifier).")
    }

    private static func canFallBack(after error: Error) -> Bool {
        if let urlError = error as? URLError { return urlError.code != .cancelled }
        if case .httpError = error as? TranscriptionError { return true }
        return false
    }
}

@MainActor
private final class SpeechRecognitionAttempt {
    private var continuation: CheckedContinuation<String, Error>?
    private var recognitionTask: SFSpeechRecognitionTask?
    private var timeoutTask: Task<Void, Never>?

    func recognize(_ recognizer: SFSpeechRecognizer, wavURL: URL, onDevice: Bool, deadline: TimeInterval) async throws -> String {
        let remaining = deadline - ProcessInfo.processInfo.systemUptime
        guard remaining > 0 else { throw URLError(.timedOut) }
        try Task.checkCancellation()

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                self.continuation = continuation
                let request = SFSpeechURLRecognitionRequest(url: wavURL)
                request.requiresOnDeviceRecognition = onDevice
                request.shouldReportPartialResults = false
                recognitionTask = recognizer.recognitionTask(with: request) { [weak self] result, error in
                    let transcript = result?.isFinal == true
                        ? result?.bestTranscription.formattedString.trimmingCharacters(in: .whitespacesAndNewlines)
                        : nil
                    Task { @MainActor [weak self] in
                        if let transcript {
                            self?.complete(transcript.isEmpty ? .failure(TranscriptionError.emptyTranscript) : .success(transcript))
                        } else if let error {
                            self?.complete(.failure(error))
                        }
                    }
                }
                timeoutTask = Task { [weak self] in
                    do {
                        try await Task.sleep(nanoseconds: UInt64(remaining * 1_000_000_000))
                        self?.complete(.failure(URLError(.timedOut)))
                    } catch {}
                }
            }
        } onCancel: { [weak self] in
            Task { @MainActor [weak self] in self?.complete(.failure(CancellationError())) }
        }
    }

    private func complete(_ result: Result<String, Error>) {
        guard let continuation else { return }
        self.continuation = nil
        timeoutTask?.cancel()
        timeoutTask = nil
        recognitionTask?.cancel()
        recognitionTask = nil
        continuation.resume(with: result)
    }
}

nonisolated struct AIMultipartForm {
    let boundary: String
    private var data = Data()

    init(boundary: String) {
        self.boundary = boundary
    }

    mutating func append(_ name: String, filename: String? = nil, contentType: String? = nil, data bytes: Data) {
        var header = "--\(boundary)\r\nContent-Disposition: form-data; name=\"\(name)\""
        if let filename { header += "; filename=\"\(filename)\"" }
        header += "\r\n"
        if let contentType { header += "Content-Type: \(contentType)\r\n" }
        data.append(contentsOf: (header + "\r\n").utf8)
        data.append(bytes)
        data.append(contentsOf: "\r\n".utf8)
    }

    func finished() -> Data {
        var body = data
        body.append(contentsOf: "--\(boundary)--\r\n".utf8)
        return body
    }
}

nonisolated enum AIEndpointError: LocalizedError {
    case networkUnavailable

    var errorDescription: String? { "Network AI providers are unavailable in the offline build." }
}

nonisolated enum AIEndpoint {
    static func approvedURL(_ input: String, settings: AICaptureSettings) throws -> URL {
        let endpoint = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !endpoint.isEmpty else { throw TranscriptionError.missingEndpoint }
        guard let components = AICaptureSettings.httpEndpoint(endpoint), let url = components.url else {
            throw TranscriptionError.invalidEndpoint(endpoint)
        }
        guard settings.isHostApprovedOrLocal(endpoint) else {
            throw TranscriptionError.hostApprovalRequired(host: AICaptureSettings.endpointHost(components), url: endpoint)
        }
        return url
    }

#if !OFFLINE
    static let noRedirects = NoRedirects()

    static func request(url: URL, apiKey: String) -> URLRequest {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
        request.httpShouldHandleCookies = false
        if !apiKey.isEmpty {
            request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        }
        return request
    }

    static func checkResponse(_ response: URLResponse, body: @autoclosure () -> String) throws {
        guard let response = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        guard (200..<300).contains(response.statusCode) else {
            throw TranscriptionError.httpError(statusCode: response.statusCode, body: body())
        }
    }

    final class NoRedirects: NSObject, URLSessionTaskDelegate {
        func urlSession(
            _ session: URLSession,
            task: URLSessionTask,
            willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest,
            completionHandler: @escaping @Sendable (URLRequest?) -> Void
        ) {
            completionHandler(nil)
        }
    }
#endif
}
