import AVFoundation
import Dispatch
import Foundation

@MainActor
final class VoiceRecorder {
    static let maxDuration: TimeInterval = 120.0

    var onLevelUpdate: ((Float) -> Void)?
    var onDurationUpdate: ((TimeInterval) -> Void)?
    var onAutoStop: ((URL) -> Void)?
    var onError: ((Error) -> Void)?
    private(set) var isRecording = false

    private var recording: Recording?

    func requestPermissionIfNeeded() async -> Bool {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: return true
        case .notDetermined: return await AVCaptureDevice.requestAccess(for: .audio)
        default: return false
        }
    }

    func startRecording() throws {
        guard recording == nil else { throw VoiceRecorderError.alreadyRecording }
        guard AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else {
            throw VoiceRecorderError.microphonePermissionRequired
        }

        let engine = AVAudioEngine()
        let input = engine.inputNode
        let inputFormat = input.outputFormat(forBus: 0)
        guard inputFormat.sampleRate > 0, inputFormat.channelCount > 0,
              let pcm = PCMRecording(inputFormat: inputFormat, maxFrames: Int(Self.maxDuration * 16_000)) else {
            throw VoiceRecorderError.audioFormatUnavailable
        }

        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("shotcraft-voice-\(UUID().uuidString).wav")
        try Self.makeWAVHeader(dataSize: 0).write(to: url, options: [.atomic])
        let recording = Recording(engine: engine, pcm: pcm, url: url)
        input.installTap(onBus: 0, bufferSize: 2_048, format: inputFormat) { buffer, _ in
            pcm.consume(buffer)
        }
        recording.hasTap = true
        engine.prepare()
        try engine.start()

        self.recording = recording
        isRecording = true
        let id = recording.id
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + .milliseconds(100), repeating: .milliseconds(100))
        timer.setEventHandler { [weak self] in
            MainActor.assumeIsolated { self?.tick(recordingID: id) }
        }
        recording.timer = timer
        timer.resume()
    }

    func stopRecording() throws -> URL {
        guard let recording else { throw VoiceRecorderError.notRecording }
        self.recording = nil
        isRecording = false
        recording.stop()

        let samples = try recording.pcm.finish()
        var wav = Self.makeWAVHeader(dataSize: UInt32(samples.count))
        wav.append(samples)
        try wav.write(to: recording.url, options: [.atomic])
        recording.preserveFile = true
        return recording.url
    }

    func cancelRecording() {
        recording?.stop()
        recording = nil
        isRecording = false
    }

    nonisolated static func makeWAVHeader(
        dataSize: UInt32,
        sampleRate: UInt32 = 16_000,
        channels: UInt16 = 1,
        bitsPerSample: UInt16 = 16
    ) -> Data {
        var header = Data()
        let blockAlignment = channels * (bitsPerSample / 8)

        func append<T: FixedWidthInteger>(_ value: T) {
            var littleEndian = value.littleEndian
            withUnsafeBytes(of: &littleEndian) { header.append(contentsOf: $0) }
        }

        header.append(contentsOf: "RIFF".utf8)
        append(dataSize + 36 + (dataSize % 2))
        header.append(contentsOf: "WAVEfmt ".utf8)
        append(UInt32(16))
        append(UInt16(1)) // WAVE_FORMAT_PCM
        append(channels)
        append(sampleRate)
        append(sampleRate * UInt32(blockAlignment))
        append(blockAlignment)
        append(bitsPerSample)
        header.append(contentsOf: "data".utf8)
        append(dataSize)
        return header
    }

    private func tick(recordingID: UUID) {
        guard let recording, recording.id == recordingID else { return }
        let levels = recording.pcm.snapshot()
        if let error = levels.error {
            cancelRecording()
            onError?(error)
            return
        }

        let duration = min(ProcessInfo.processInfo.systemUptime - recording.startedAt, Self.maxDuration)
        onLevelUpdate?(levels.level)
        guard self.recording === recording else { return }
        onDurationUpdate?(duration)
        guard self.recording === recording, duration >= Self.maxDuration || levels.full else { return }
        do {
            let url = try stopRecording()
            onAutoStop?(url)
        } catch {
            onError?(error)
        }
    }

    private final class Recording {
        let id = UUID()
        let engine: AVAudioEngine
        let pcm: PCMRecording
        let url: URL
        let startedAt = ProcessInfo.processInfo.systemUptime
        var timer: DispatchSourceTimer?
        var hasTap = false
        var preserveFile = false

        init(engine: AVAudioEngine, pcm: PCMRecording, url: URL) {
            self.engine = engine
            self.pcm = pcm
            self.url = url
        }

        func stop() {
            timer?.cancel()
            timer = nil
            engine.stop()
            if hasTap {
                engine.inputNode.removeTap(onBus: 0)
                hasTap = false
            }
        }

        deinit {
            timer?.cancel()
            if hasTap {
                engine.stop()
                engine.inputNode.removeTap(onBus: 0)
            }
            if !preserveFile {
                try? FileManager.default.removeItem(at: url)
            }
        }
    }
}

private nonisolated enum VoiceRecorderError: LocalizedError {
    case microphonePermissionRequired
    case alreadyRecording
    case notRecording
    case audioFormatUnavailable
    case conversionFailed

    var errorDescription: String? {
        switch self {
        case .microphonePermissionRequired: return "Microphone access is required to record a voice instruction."
        case .alreadyRecording: return "A voice recording is already in progress."
        case .notRecording: return "There is no voice recording in progress."
        case .audioFormatUnavailable: return "The microphone audio format is unavailable."
        case .conversionFailed: return "ShotCraft could not convert the microphone audio."
        }
    }
}

private nonisolated final class PCMRecording: @unchecked Sendable {
    private let converter: AVAudioConverter
    private let maxBytes: Int
    private let lock = NSLock()
    private var samples = Data()
    private var level: Float = 0
    private var conversionError: Error?

    init?(inputFormat: AVAudioFormat, maxFrames: Int) {
        guard let outputFormat = AVAudioFormat(
            commonFormat: .pcmFormatInt16, sampleRate: 16_000, channels: 1, interleaved: true
        ), let converter = AVAudioConverter(from: inputFormat, to: outputFormat) else { return nil }

        self.converter = converter
        maxBytes = maxFrames * MemoryLayout<Int16>.size
        samples.reserveCapacity(maxBytes)
    }

    func consume(_ input: AVAudioPCMBuffer) {
        lock.withLock {
            guard conversionError == nil, samples.count < maxBytes, input.frameLength > 0 else { return }
            let ratio = converter.outputFormat.sampleRate / converter.inputFormat.sampleRate
            let capacity = AVAudioFrameCount(ceil(Double(input.frameLength) * ratio)) + 256
            convert(input, capacity: capacity)
        }
    }

    func snapshot() -> (level: Float, full: Bool, error: Error?) {
        lock.withLock { (level, samples.count >= maxBytes, conversionError) }
    }

    func finish() throws -> Data {
        try lock.withLock {
            if conversionError == nil, samples.count < maxBytes {
                convert(nil, capacity: 1_024)
            }
            if let conversionError { throw conversionError }
            return samples
        }
    }

    private func convert(_ input: AVAudioPCMBuffer?, capacity: AVAudioFrameCount) {
        guard let output = AVAudioPCMBuffer(pcmFormat: converter.outputFormat, frameCapacity: capacity) else {
            conversionError = VoiceRecorderError.conversionFailed
            return
        }
        var pendingInput = input
        var error: NSError?
        let status = converter.convert(to: output, error: &error) { _, inputStatus in
            guard let buffer = pendingInput else {
                inputStatus.pointee = input == nil ? .endOfStream : .noDataNow
                return nil
            }
            pendingInput = nil
            inputStatus.pointee = .haveData
            return buffer
        }
        if status == .error {
            conversionError = error ?? VoiceRecorderError.conversionFailed
            return
        }
        guard let channel = output.int16ChannelData?.pointee else { return }
        let sampleSize = MemoryLayout<Int16>.size
        let count = min(Int(output.frameLength), (maxBytes - samples.count) / sampleSize)
        guard count > 0 else { return }

        let values = UnsafeBufferPointer(start: channel, count: count)
        var squareSum: Float = 0
        for value in values {
            let normalized = Float(value) / 32_768
            squareSum += normalized * normalized
        }
        level = sqrt(squareSum / Float(count))
        samples.append(contentsOf: UnsafeRawBufferPointer(values))
    }
}
