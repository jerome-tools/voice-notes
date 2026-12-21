import AVFoundation
import Foundation
import Speech

/// Turns a voice message into text with Apple's on-device speech recognition (free, and nothing leaves the Mac).
/// It listens in English and in French, and keeps whichever it's more confident about.
enum Transcriber {
    struct Transcript {
        let language: String        // "English" or "French"
        let text: String
        let confidence: Double      // 0...1, average over the words
    }

    struct Failure: LocalizedError {
        let errorDescription: String?
        init(_ message: String) { errorDescription = message }
    }

    /// English and French, matching your Mac's region when it's one of them (en-GB, fr-CA…).
    static var locales: [Locale] {
        let current = Locale.current
        let english = current.language.languageCode == .english ? current : Locale(identifier: "en-US")
        let french = current.language.languageCode == .french ? current : Locale(identifier: "fr-FR")
        return [english, french]
    }

    /// Both transcripts, most likely language first.
    static func transcribe(_ url: URL, status: @escaping @Sendable (String) -> Void = { _ in }) async throws -> [Transcript] {
        guard SpeechTranscriber.isAvailable else {
            throw Failure("Speech recognition isn't available on this Mac.")
        }
        let audio = try await readableAudio(url)
        defer { if audio != url { try? FileManager.default.removeItem(at: audio) } }

        var results: [Transcript] = []
        for wanted in locales {
            guard let locale = await SpeechTranscriber.supportedLocale(equivalentTo: wanted) else { continue }
            let name = Locale.current.localizedString(forLanguageCode: locale.language.languageCode?.identifier ?? "")?
                .capitalized ?? locale.identifier
            results.append(try await transcribe(audio, locale: locale, language: name, status: status))
        }
        guard !results.isEmpty else { throw Failure("English and French speech recognition aren't available.") }
        return results.sorted { $0.confidence > $1.confidence }
    }

    private static func transcribe(_ url: URL, locale: Locale, language: String,
                                   status: @escaping @Sendable (String) -> Void) async throws -> Transcript {
        let transcriber = SpeechTranscriber(locale: locale, transcriptionOptions: [], reportingOptions: [],
                                            attributeOptions: [.transcriptionConfidence])
        // The first time, macOS downloads the speech model for this language.
        if let install = try await AssetInventory.assetInstallationRequest(supporting: [transcriber]) {
            status("Downloading the \(language) speech model (one time only)…")
            try await install.downloadAndInstall()
        }
        status("Listening in \(language)…")

        let file = try AVAudioFile(forReading: url)
        let analyzer = SpeechAnalyzer(modules: [transcriber])
        let collect = Task { () -> (String, Double, Int) in
            var text = ""
            var weighted = 0.0
            var characters = 0
            for try await result in transcriber.results {
                text += String(result.text.characters)
                for run in result.text.runs {
                    guard let confidence = run.transcriptionConfidence else { continue }
                    let count = result.text[run.range].characters.count
                    weighted += confidence * Double(count)
                    characters += count
                }
            }
            return (text, weighted, characters)
        }
        if let end = try await analyzer.analyzeSequence(from: file) {
            try await analyzer.finalizeAndFinish(through: end)
        } else {
            await analyzer.cancelAndFinishNow()
        }
        let (text, weighted, characters) = try await collect.value
        let cleaned = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return Transcript(language: language, text: cleaned,
                          confidence: characters > 0 ? weighted / Double(characters) : 0)
    }

    /// macOS can't open WhatsApp's .opus files itself, so those are converted to WAV with ffmpeg first.
    private static func readableAudio(_ url: URL) async throws -> URL {
        if (try? AVAudioFile(forReading: url)) != nil { return url }
        guard let ffmpeg = ["/opt/homebrew/bin/ffmpeg", "/usr/local/bin/ffmpeg"]
            .first(where: FileManager.default.isExecutableFile) else {
            throw Failure("This voice message needs ffmpeg to be read. Install it with: brew install ffmpeg")
        }
        let wav = URL(fileURLWithPath: ProcessInfo.processInfo.environment["TMPDIR"] ?? NSTemporaryDirectory())
            .appendingPathComponent(UUID().uuidString).appendingPathExtension("wav")
        let process = Process()
        process.executableURL = URL(fileURLWithPath: ffmpeg)
        process.arguments = ["-loglevel", "error", "-y", "-i", url.path, "-ac", "1", "-ar", "16000", wav.path]
        let errors = Pipe()
        process.standardOutput = FileHandle.nullDevice
        process.standardError = errors
        try process.run()
        let output = await withCheckedContinuation { done in
            DispatchQueue.global().async {
                let data = errors.fileHandleForReading.readDataToEndOfFile()
                process.waitUntilExit()
                done.resume(returning: String(decoding: data, as: UTF8.self))
            }
        }
        guard process.terminationStatus == 0, (try? AVAudioFile(forReading: wav)) != nil else {
            let detail = output.trimmingCharacters(in: .whitespacesAndNewlines)
            throw Failure("Couldn't read this audio file." + (detail.isEmpty ? "" : "\n\(detail)"))
        }
        return wav
    }
}
