import ArgumentParser
import NaturalLanguage
@preconcurrency import Noora
import Speech

// MARK: - Transcribe

@MainActor struct Transcribe: AsyncParsableCommand {
    @Option(
        name: .shortAndLong,
        help: "(default: current)",
        transform: Locale.init(identifier:)
    ) var locale: Locale = .init(identifier: Locale.current.identifier)

    @Flag(
        help: "Replaces certain words and phrases with a redacted form."
    ) var censor: Bool = false

    @Argument(
        help: "Path to an audio or video file to transcribe.",
        transform: URL.init(fileURLWithPath:)
    ) var inputFile: URL

    @Flag(
        help: "Output format for the transcription.",
    ) var outputFormat: OutputFormat = .txt

    @Option(
        name: .shortAndLong,
        help: "Path to save the transcription output. If not provided, output will be printed to stdout.",
        transform: URL.init(fileURLWithPath:)
    ) var outputFile: URL?

    @Option(
        name: .shortAndLong,
        help: "Maximum sentence length in characters. If not provided, it will be set to 40.",
    ) var maxLength: Int = 40

    @Flag(
        help: "Include word-level timestamps in JSON output."
    ) var wordTimestamps: Bool = false

    #if DEBUG
        @Flag(
            help: "Print AVAudioFile decoder diagnostics before and after transcription."
        ) var debugAudio: Bool = false
    #endif

    mutating func run() async throws {
        guard FileManager.default.fileExists(atPath: inputFile.path) else {
            throw ValidationError("File not found: \(inputFile.path)")
        }

        let piped = isatty(STDOUT_FILENO) == 0
        struct DevNull: StandardPipelining { func write(content _: String) {} }
        let noora = if piped {
            Noora(standardPipelines: .init(output: DevNull()))
        } else {
            Noora()
        }

        guard SpeechTranscriber.isAvailable else {
            noora.error(.alert("SpeechTranscriber is not available on this device"))
            throw Error.speechTranscriberNotAvailable
        }

        let supportedLocales = await SpeechTranscriber.supportedLocales
        guard supportedLocales.contains(where: { $0.identifier(.bcp47) == locale.identifier(.bcp47) }) else {
            noora.error(.alert("Locale \"\(locale.identifier)\" is not supported. Supported locales:\n\(supportedLocales.map(\.identifier))"))
            throw Error.unsupportedLocale
        }

        for locale in await AssetInventory.reservedLocales {
            await AssetInventory.release(reservedLocale: locale)
        }
        try await AssetInventory.reserve(locale: locale)

        let transcriber = SpeechTranscriber(
            locale: locale,
            transcriptionOptions: censor ? [.etiquetteReplacements] : [],
            reportingOptions: [],
            attributeOptions: outputFormat.needsAudioTimeRange ? [.audioTimeRange] : []
        )
        let modules: [any SpeechModule] = [transcriber]
        let installedLocales = await SpeechTranscriber.installedLocales
        if !installedLocales.contains(where: { $0.identifier(.bcp47) == locale.identifier(.bcp47) }) {
            if let request = try await AssetInventory.assetInstallationRequest(supporting: modules) {
                try await noora.progressBarStep(
                    message: "Downloading required assets…"
                ) { @Sendable progressCallback in
                    struct ReportProgress: @unchecked Sendable {
                        let callAsFunction: (Double) -> Void
                    }
                    let reportProgress = ReportProgress(callAsFunction: progressCallback)
                    try await withThrowingDiscardingTaskGroup { group in
                        group.addTask {
                            while !Task.isCancelled, !request.progress.isFinished {
                                reportProgress.callAsFunction(request.progress.fractionCompleted)
                                try await Task.sleep(for: .seconds(0.1))
                            }
                        }
                        try await request.downloadAndInstall()
                        group.cancelAll()
                    }
                }
            }
        }

        let analyzer = SpeechAnalyzer(modules: modules)

        #if DEBUG
            if debugAudio {
                debugAudioPreflight(inputFile)
            }
        #endif

        let audioFile = try AVAudioFile(forReading: inputFile)
        let audioFileDuration: TimeInterval = Double(audioFile.length) / audioFile.processingFormat.sampleRate
        try await analyzer.start(inputAudioFile: audioFile, finishAfterFile: true)

        var transcript: AttributedString = ""

        var w = winsize()
        let terminalColumns = if ioctl(STDOUT_FILENO, UInt(TIOCGWINSZ), &w) == 0 {
            max(Int(w.ws_col), 9)
        } else { 64 }

        let formatPrimary: @Sendable (String) -> String = { noora.format("\(.primary($0))") }
        let useOSCProgress = isatty(STDERR_FILENO) != 0
        do {
            try await noora.progressStep(
                message: "Transcribing audio using locale: \"\(locale.identifier)\"…",
                successMessage: "Audio transcribed using locale: \"\(locale.identifier)\"",
                errorMessage: "Failed to transcribe audio using locale: \"\(locale.identifier)\"",
                showSpinner: true
            ) { @Sendable progressHandler in
                for try await result in transcriber.results {
                    await MainActor.run {
                        transcript += result.text
                    }
                    let progress = min(max(result.resultsFinalizationTime.seconds / audioFileDuration, 0), 1)
                    let percent = Int(progress * 100)
                    if useOSCProgress {
                        FileHandle.standardError.write(Data("\u{1b}]9;4;1;\(percent)\u{7}".utf8))
                    }
                    let preview = String(result.text.characters).trimmingCharacters(in: .whitespaces)
                    let message = "\(formatPrimary("[\(String(format: "%3d%%", percent))]")) \(preview.prefix(terminalColumns - "⠋ [100%] ".count))"
                    progressHandler(message)
                }
            }
        } catch {
            #if DEBUG
                if debugAudio {
                    debugAudioFailure(error, audioFile: audioFile, context: "SpeechAnalyzer")
                }
            #endif
            throw error
        }
        if useOSCProgress {
            FileHandle.standardError.write(Data("\u{1b}]9;4;0\u{7}".utf8))
        }

        let output = outputFormat.text(for: transcript, maxLength: maxLength, locale: locale, wordTimestamps: wordTimestamps)
        if let outputFile {
            try output.write(
                to: outputFile,
                atomically: false,
                encoding: .utf8
            )
            noora.success(.alert("Transcription written to \(outputFile.path)"))
        }

        if piped || outputFile == nil {
            print(output)
        }
    }
}

#if DEBUG
    private extension Transcribe {
        func debugAudioPreflight(_ url: URL) {
            debugAudioWrite("[yap audio debug] Preflighting AVAudioFile decoder")
            debugAudioWrite("  path: \(url.path)")

            var audioFile: AVAudioFile?
            do {
                let file = try AVAudioFile(forReading: url)
                audioFile = file
                debugAudioWrite("  file format: \(file.fileFormat)")
                debugAudioWrite("  processing format: \(file.processingFormat)")
                debugAudioWrite("  AVAudioFile.length (promised decoded PCM): \(file.length) frames (\(debugAudioSeconds(file.length, file: file))s)")
                debugAudioWrite("  frames per packet: \(file.fileFormat.streamDescription.pointee.mFramesPerPacket)")

                let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 32_768)!
                while file.framePosition < file.length {
                    let requestedFrames = AVAudioFrameCount(min(
                        AVAudioFramePosition(buffer.frameCapacity),
                        file.length - file.framePosition
                    ))
                    try file.read(into: buffer, frameCount: requestedFrames)
                    if buffer.frameLength == 0 {
                        debugAudioWrite("  decoder returned zero frames before its reported end")
                        debugAudioState(file)
                        return
                    }
                }
                debugAudioWrite("  decoder result: PASS")
                debugAudioState(file)
            } catch {
                debugAudioWrite("  decoder result: FAIL")
                if let audioFile {
                    debugAudioFailure(error, audioFile: audioFile, context: "AVAudioFile.read")
                } else {
                    debugAudioError(error)
                }
            }
        }

        func debugAudioFailure(_ error: Swift.Error, audioFile: AVAudioFile, context: String) {
            debugAudioWrite("[yap audio debug] \(context) failed")
            debugAudioError(error)
            debugAudioState(audioFile)

            let nsError = error as NSError
            let decodedFrames = audioFile.framePosition
            let reportedFrames = audioFile.length
            let remainingFrames = max(audioFile.length - audioFile.framePosition, 0)
            let framesPerPacket = AVAudioFramePosition(audioFile.fileFormat.streamDescription.pointee.mFramesPerPacket)
            let terminalTolerance = max(framesPerPacket * 4, AVAudioFramePosition(audioFile.processingFormat.sampleRate / 10))
            if nsError.domain == "Foundation._GenericObjCError", nsError.code == 0,
               remainingFrames > 0, remainingFrames <= terminalTolerance
            {
                debugAudioWrite("  diagnosis: AVAudioFile promised \(reportedFrames) decoded PCM frames but returned \(decodedFrames) before nilError")
                if framesPerPacket > 0 {
                    let missingPackets = Double(remainingFrames) / Double(framesPerPacket)
                    debugAudioWrite("  shortfall: \(remainingFrames) frames = \(missingPackets.formatted(.number.precision(.fractionLength(3)))) source packets")
                }
            }
        }

        func debugAudioError(_ error: Swift.Error) {
            let nsError = error as NSError
            debugAudioWrite("  Swift error type: \(type(of: error))")
            debugAudioWrite("  reflected error: \(String(reflecting: error))")
            debugAudioWrite("  NSError: domain=\(nsError.domain) code=\(nsError.code) userInfo=\(nsError.userInfo)")
        }

        func debugAudioState(_ audioFile: AVAudioFile) {
            let position = audioFile.framePosition
            let length = audioFile.length
            let remaining = max(length - position, 0)
            let percent = length > 0 ? 100 * Double(position) / Double(length) : 0
            debugAudioWrite("  PCM frames returned: \(position)/\(length) (\(percent.formatted(.number.precision(.fractionLength(5))))%)")
            debugAudioWrite("  decoded duration returned: \(debugAudioSeconds(position, file: audioFile))s")
            debugAudioWrite("  promised but unreadable tail: \(remaining) frames (\(debugAudioSeconds(remaining, file: audioFile))s)")
        }

        func debugAudioSeconds(_ frames: AVAudioFramePosition, file: AVAudioFile) -> String {
            (Double(frames) / file.processingFormat.sampleRate).formatted(.number.precision(.fractionLength(6)))
        }

        func debugAudioWrite(_ message: String) {
            FileHandle.standardError.write(Data("\(message)\n".utf8))
        }
    }
#endif

// MARK: Transcribe.Error

extension Transcribe {
    enum Error: Swift.Error, LocalizedError {
        case unsupportedLocale
        case speechTranscriberNotAvailable

        // MARK: Internal

        var errorDescription: String? {
            switch self {
            case .unsupportedLocale:
                "The specified locale is not supported for speech transcription."
            case .speechTranscriberNotAvailable:
                "SpeechTranscriber is not available on this device."
            }
        }
    }
}
