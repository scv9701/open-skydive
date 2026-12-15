// Voice input: microphone -> Apple Speech (ko-KR by default) -> text command.
// macOS only. The process needs NSMicrophoneUsageDescription and
// NSSpeechRecognitionUsageDescription in its Info.plist (scripts/build-app.sh adds them),
// otherwise TCC terminates it on the first access.
#if os(macOS)
import AVFoundation
import Foundation
import Speech

public enum VoiceError: Error, CustomStringConvertible {
    case speechDenied(String)
    case microphoneDenied
    case recognizerUnavailable(String)
    case noSpeech
    case audio(String)

    public var description: String {
        switch self {
        case .speechDenied(let s):
            return "speech recognition not allowed (\(s)): System Settings > Privacy & Security > Speech Recognition"
        case .microphoneDenied:
            return "microphone not allowed: System Settings > Privacy & Security > Microphone"
        case .recognizerUnavailable(let l): return "speech recognizer for \(l) is unavailable"
        case .noSpeech: return "no speech recognized"
        case .audio(let s): return "audio error: \(s)"
        }
    }
}

/// One-utterance-at-a-time speech recognizer.
///
/// `listen` starts the microphone and calls `onPartial` with the live transcript. The utterance
/// ends after `silenceTimeout` seconds without new words (once something was heard), after
/// `maxDuration`, or when `stop()` is called; then `onFinal` gets the transcript (or an error).
public final class VoiceInput: @unchecked Sendable {
    public let locale: Locale
    public var silenceTimeout: TimeInterval = 1.2
    public var maxDuration: TimeInterval = 15
    /// Leading wake words that are stripped from the transcript ("스카이, 메모 써줘" -> "메모 써줘").
    public var wakeWords = ["스카이다이브", "스카이", "skydive", "sky"]

    private let recognizer: SFSpeechRecognizer?
    private let engine = AVAudioEngine()
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var task: SFSpeechRecognitionTask?
    private var silenceTimer: DispatchWorkItem?
    private var maxTimer: DispatchWorkItem?
    private var latest = ""
    private var finished = true
    private var onFinal: ((Result<String, Error>) -> Void)?
    private let q = DispatchQueue(label: "open-skydive.voice")

    /// When the last word of the current utterance was heard (for latency measurements).
    public private(set) var lastSpeechAt: Date?

    public init(locale: Locale = Locale(identifier: "ko-KR")) {
        self.locale = locale
        self.recognizer = SFSpeechRecognizer(locale: locale)
    }

    public var isListening: Bool { q.sync { !finished } }
    public var supportsOnDevice: Bool { recognizer?.supportsOnDeviceRecognition ?? false }

    // MARK: Authorization

    /// Asks for Speech Recognition and Microphone access (shows the system prompts once).
    public static func requestAuthorization() async throws {
        let speech: SFSpeechRecognizerAuthorizationStatus = await withCheckedContinuation { c in
            SFSpeechRecognizer.requestAuthorization { c.resume(returning: $0) }
        }
        switch speech {
        case .authorized: break
        case .denied: throw VoiceError.speechDenied("denied")
        case .restricted: throw VoiceError.speechDenied("restricted")
        case .notDetermined: throw VoiceError.speechDenied("not determined")
        @unknown default: throw VoiceError.speechDenied("unknown")
        }
        let mic = await AVCaptureDevice.requestAccess(for: .audio)
        if !mic { throw VoiceError.microphoneDenied }
    }

    /// Speech Recognition only (enough for `transcribe(file:)`).
    public static func requestSpeechAuthorization() async throws {
        let speech: SFSpeechRecognizerAuthorizationStatus = await withCheckedContinuation { c in
            SFSpeechRecognizer.requestAuthorization { c.resume(returning: $0) }
        }
        guard speech == .authorized else { throw VoiceError.speechDenied("\(speech.rawValue)") }
    }

    // MARK: Live microphone

    public func listen(onPartial: @escaping (String) -> Void,
                       onFinal: @escaping (Result<String, Error>) -> Void) throws {
        guard let recognizer, recognizer.isAvailable else {
            throw VoiceError.recognizerUnavailable(locale.identifier)
        }
        stopNow(deliver: false)

        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = true
        if recognizer.supportsOnDeviceRecognition { request.requiresOnDeviceRecognition = true }
        request.taskHint = .dictation
        if #available(macOS 13, *) { request.addsPunctuation = false }

        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else {
            throw VoiceError.audio("no microphone input (format \(format))")
        }
        input.removeTap(onBus: 0)
        input.installTap(onBus: 0, bufferSize: 1024, format: format) { buffer, _ in
            request.append(buffer)
        }
        engine.prepare()
        do { try engine.start() } catch {
            input.removeTap(onBus: 0)
            throw VoiceError.audio("\(error)")
        }

        q.sync {
            self.request = request
            self.latest = ""
            self.lastSpeechAt = nil
            self.finished = false
            self.onFinal = onFinal
        }
        armMaxTimer()

        task = recognizer.recognitionTask(with: request) { [weak self] result, error in
            guard let self else { return }
            if let result {
                let text = result.bestTranscription.formattedString
                var changed = false
                self.q.sync {
                    if text != self.latest { self.latest = text; self.lastSpeechAt = Date(); changed = true }
                }
                if changed, !text.isEmpty {
                    onPartial(text)
                    self.armSilenceTimer()
                }
                if result.isFinal { self.finish(error: nil) }
            } else if let error {
                self.finish(error: error)
            }
        }
    }

    /// Ends the current utterance now and delivers what was heard so far.
    public func stop() { finish(error: nil) }

    /// Cancels without delivering a result.
    public func cancel() { stopNow(deliver: false) }

    private func armSilenceTimer() {
        let item = DispatchWorkItem { [weak self] in self?.finish(error: nil) }
        q.sync { silenceTimer?.cancel(); silenceTimer = item }
        DispatchQueue.global().asyncAfter(deadline: .now() + silenceTimeout, execute: item)
    }

    private func armMaxTimer() {
        let item = DispatchWorkItem { [weak self] in self?.finish(error: nil) }
        q.sync { maxTimer?.cancel(); maxTimer = item }
        DispatchQueue.global().asyncAfter(deadline: .now() + maxDuration, execute: item)
    }

    private func finish(error: Error?) {
        let (cb, text): (((Result<String, Error>) -> Void)?, String) = q.sync {
            if finished { return (nil, "") }
            finished = true
            let cb = onFinal
            onFinal = nil
            return (cb, latest)
        }
        guard let cb else { return }
        stopNow(deliver: false)
        let cleaned = stripWakeWord(text)
        if !cleaned.isEmpty {
            cb(.success(cleaned))
        } else if let error {
            cb(.failure(error))
        } else {
            cb(.failure(VoiceError.noSpeech))
        }
    }

    private func stopNow(deliver: Bool) {
        q.sync {
            silenceTimer?.cancel(); silenceTimer = nil
            maxTimer?.cancel(); maxTimer = nil
            if !deliver { finished = true; onFinal = nil }
        }
        if engine.isRunning { engine.stop() }
        engine.inputNode.removeTap(onBus: 0)
        request?.endAudio()
        task?.cancel()
        task = nil
        request = nil
    }

    // MARK: File (tests / no microphone)

    /// Transcribes an audio file (e.g. made with `say -v Yuna ... -o cmd.aiff`).
    public func transcribe(file: URL) async throws -> String {
        guard let recognizer, recognizer.isAvailable else {
            throw VoiceError.recognizerUnavailable(locale.identifier)
        }
        let request = SFSpeechURLRecognitionRequest(url: file)
        request.shouldReportPartialResults = false
        if recognizer.supportsOnDeviceRecognition { request.requiresOnDeviceRecognition = true }
        if #available(macOS 13, *) { request.addsPunctuation = false }
        let text: String = try await withCheckedThrowingContinuation { c in
            var resumed = false
            let lock = NSLock()
            func resume(_ r: Result<String, Error>) {
                lock.lock(); defer { lock.unlock() }
                if resumed { return }
                resumed = true
                c.resume(with: r)
            }
            _ = recognizer.recognitionTask(with: request) { result, error in
                if let result, result.isFinal {
                    resume(.success(result.bestTranscription.formattedString))
                } else if let error {
                    resume(.failure(error))
                }
            }
        }
        let cleaned = stripWakeWord(text)
        if cleaned.isEmpty { throw VoiceError.noSpeech }
        return cleaned
    }

    // MARK: Helpers

    public func stripWakeWord(_ text: String) -> String {
        var t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = t.lowercased()
        let seps: Set<Character> = [" ", ",", ".", "!"]
        for w in wakeWords.sorted(by: { $0.count > $1.count }) where lower.hasPrefix(w.lowercased()) {
            var rest = Substring(t.dropFirst(w.count))
            // Vocative "스카이야/스카이아" -> drop the particle.
            if let f = rest.first, f == "야" || f == "아", rest.dropFirst().first.map({ seps.contains($0) }) ?? true {
                rest = rest.dropFirst()
            }
            // Only a separate word ("스카이, ..."), not "스카이다이빙 ...".
            guard rest.first.map({ seps.contains($0) }) ?? true else { continue }
            t = String(rest.drop(while: { seps.contains($0) }))
            break
        }
        return t.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
#endif
