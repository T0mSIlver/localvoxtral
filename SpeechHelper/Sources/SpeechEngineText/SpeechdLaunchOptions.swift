#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

public struct SpeechdLaunchOptions: Equatable {
    public var modelID: String?
    /// Exact HF commit prepared by the app. Nil keeps `--model` useful for
    /// development against a custom repo that intentionally follows main.
    public var modelRevision: String?
    public var modelDirectory: String?
    /// `--engine voxtral|nemotron|cohere`, from the app's catalog. Nil infers
    /// the engine from the model (`SpeechASREngineKind.resolve`).
    public var engine: SpeechASREngineKind?
    public var port: UInt16 = 8471
    public var parentPID: pid_t?
    public var transcriptionDelayMs: Int?
    /// `--transcript-mode clean|verbatim` for engines with native output modes
    /// (Cohere Transcribe 2). Nil defaults to `.clean` on Cohere 2.
    public var transcriptMode: SpeechTranscriptMode?
    /// `--trailing-silence-ms <ms>`: extra trailing silence fed on stop before
    /// flush (e.g. `800` ms `pad08` for 80 ms Voxtral). Nil uses the engine default
    /// (800 ms when Voxtral delay <= 80 ms, 0 otherwise).
    public var trailingSilenceMilliseconds: Int?
    /// `--nudge-window <k>` & `--nudge-threshold <tau>`: greedy word-nudge for
    /// low-latency Voxtral (`8`, `0.35` by default when delay <= 80 ms; `0` disables).
    public var wordNudgeWindow: Int?
    public var wordNudgeThreshold: Float?
    public var cacheLimitMB = 2048
    /// The smallest streaming step (`--step-ms`); see `CoalescingStepFeed`.
    public var stepMilliseconds = 80
    /// Maximum length of one utterance (one engine stream session); see `UtteranceLimit`.
    public var utteranceLimit = UtteranceLimit()
    public var benchmark: SpeechdBenchmarkOptions?

    public init() {}
}

public struct SpeechdBenchmarkOptions: Equatable, Sendable {
    public let seconds: Int
    public let cadenceMilliseconds: Int
    /// Shifts every step this far past a cadence multiple (`--phase-ms`), so the
    /// first step carries `cadence + phase` ms. In the app, steps land wherever the
    /// send timer drains the mic, not on multiples of the cadence (#1670).
    public let phaseMilliseconds: Int
    /// Nonzero models the app's sends (`--mic-buffer-us`): a timer every cadence
    /// that drains whole mic buffers of this length, and the server's minimum step.
    public let micBufferMicroseconds: Int
    public let wavPath: String?

    public init(
        seconds: Int,
        cadenceMilliseconds: Int,
        phaseMilliseconds: Int = 0,
        micBufferMicroseconds: Int = 0,
        wavPath: String?
    ) {
        self.seconds = seconds
        self.cadenceMilliseconds = cadenceMilliseconds
        self.phaseMilliseconds = phaseMilliseconds
        self.micBufferMicroseconds = micBufferMicroseconds
        self.wavPath = wavPath
    }
}

public enum SpeechdOptionError: Error, CustomStringConvertible, Equatable {
    case missingValue(String)
    case invalidValue(String)
    case unknownFlag(String)
    case missingModel
    case mutuallyExclusive(String, String)

    public var description: String {
        switch self {
        case .missingValue(let flag): return "missing value for \(flag)"
        case .invalidValue(let flag): return "invalid value for \(flag)"
        case .unknownFlag(let flag): return "unknown flag \(flag)"
        case .missingModel: return "one of --model or --model-dir is required"
        case .mutuallyExclusive(let first, let second):
            return "\(first) and \(second) are mutually exclusive"
        }
    }
}

public enum SpeechdOptionParser {
    public static func parse(_ arguments: [String]) throws -> SpeechdLaunchOptions {
        var options = SpeechdLaunchOptions()
        var benchmarkEnabled = false
        var benchmarkSeconds: Int?
        var benchmarkCadenceMilliseconds = 80
        var benchmarkPhaseMilliseconds = 0
        var benchmarkMicBufferMicroseconds = 0
        var benchmarkWAVPath: String?
        var sawBenchmarkOnlyFlag: String?
        var iterator = arguments.makeIterator()
        func value(_ flag: String) throws -> String {
            guard let value = iterator.next() else {
                throw SpeechdOptionError.missingValue(flag)
            }
            return value
        }

        while let flag = iterator.next() {
            switch flag {
            case "--model":
                options.modelID = try value(flag)
            case "--model-revision":
                options.modelRevision = try value(flag)
            case "--model-dir":
                options.modelDirectory = try value(flag)
            case "--engine":
                guard let engine = SpeechASREngineKind(rawValue: try value(flag)) else {
                    throw SpeechdOptionError.invalidValue(flag)
                }
                options.engine = engine
            case "--port":
                guard let port = UInt16(try value(flag)) else {
                    throw SpeechdOptionError.invalidValue(flag)
                }
                options.port = port
            case "--parent-pid":
                guard let pid = pid_t(try value(flag)) else {
                    throw SpeechdOptionError.invalidValue(flag)
                }
                options.parentPID = pid
            case "--transcription-delay-ms":
                guard let milliseconds = Int(try value(flag)), milliseconds > 0 else {
                    throw SpeechdOptionError.invalidValue(flag)
                }
                options.transcriptionDelayMs = milliseconds
            case "--transcript-mode":
                guard let mode = SpeechTranscriptMode(rawValue: try value(flag).lowercased()) else {
                    throw SpeechdOptionError.invalidValue(flag)
                }
                options.transcriptMode = mode
            case "--trailing-silence-ms":
                guard let milliseconds = Int(try value(flag)), milliseconds >= 0,
                      milliseconds <= 5_000
                else {
                    throw SpeechdOptionError.invalidValue(flag)
                }
                options.trailingSilenceMilliseconds = milliseconds
            case "--nudge-window":
                guard let window = Int(try value(flag)), window >= 0, window <= 64 else {
                    throw SpeechdOptionError.invalidValue(flag)
                }
                options.wordNudgeWindow = window
            case "--nudge-threshold":
                guard let threshold = Float(try value(flag)), threshold > 0, threshold <= 4.0 else {
                    throw SpeechdOptionError.invalidValue(flag)
                }
                options.wordNudgeThreshold = threshold
            case "--cache-limit-mb":
                guard let megabytes = Int(try value(flag)), megabytes >= 0 else {
                    throw SpeechdOptionError.invalidValue(flag)
                }
                options.cacheLimitMB = megabytes
            case "--step-ms":
                guard let milliseconds = Int(try value(flag)), milliseconds > 0,
                      !16_000.multipliedReportingOverflow(by: milliseconds).overflow
                else {
                    throw SpeechdOptionError.invalidValue(flag)
                }
                options.stepMilliseconds = milliseconds
            case "--max-utterance-seconds":
                guard let seconds = Int(try value(flag)), seconds > 0,
                      !16_000.multipliedReportingOverflow(by: seconds).overflow
                else {
                    throw SpeechdOptionError.invalidValue(flag)
                }
                options.utteranceLimit = UtteranceLimit(seconds: seconds)
            case "--bench":
                benchmarkEnabled = true
            case "--seconds":
                guard let seconds = Int(try value(flag)), seconds > 0,
                      !16_000.multipliedReportingOverflow(by: seconds).overflow
                else {
                    throw SpeechdOptionError.invalidValue(flag)
                }
                benchmarkSeconds = seconds
                sawBenchmarkOnlyFlag = flag
            case "--cadence-ms":
                guard let milliseconds = Int(try value(flag)), milliseconds > 0,
                      !16_000.multipliedReportingOverflow(by: milliseconds).overflow
                else {
                    throw SpeechdOptionError.invalidValue(flag)
                }
                benchmarkCadenceMilliseconds = milliseconds
                sawBenchmarkOnlyFlag = flag
            case "--phase-ms":
                guard let milliseconds = Int(try value(flag)), milliseconds >= 0,
                      !16_000.multipliedReportingOverflow(by: milliseconds).overflow
                else {
                    throw SpeechdOptionError.invalidValue(flag)
                }
                benchmarkPhaseMilliseconds = milliseconds
                sawBenchmarkOnlyFlag = flag
            case "--mic-buffer-us":
                guard let microseconds = Int(try value(flag)), microseconds >= 0,
                      !16_000.multipliedReportingOverflow(by: microseconds).overflow
                else {
                    throw SpeechdOptionError.invalidValue(flag)
                }
                benchmarkMicBufferMicroseconds = microseconds
                sawBenchmarkOnlyFlag = flag
            case "--wav":
                let path = try value(flag)
                guard !path.isEmpty else { throw SpeechdOptionError.invalidValue(flag) }
                benchmarkWAVPath = path
                sawBenchmarkOnlyFlag = flag
            default:
                throw SpeechdOptionError.unknownFlag(flag)
            }
        }

        if benchmarkEnabled {
            guard let benchmarkSeconds else {
                throw SpeechdOptionError.missingValue("--seconds")
            }
            options.benchmark = SpeechdBenchmarkOptions(
                seconds: benchmarkSeconds,
                cadenceMilliseconds: benchmarkCadenceMilliseconds,
                phaseMilliseconds: benchmarkPhaseMilliseconds,
                micBufferMicroseconds: benchmarkMicBufferMicroseconds,
                wavPath: benchmarkWAVPath
            )
        } else if let sawBenchmarkOnlyFlag {
            throw SpeechdOptionError.invalidValue(sawBenchmarkOnlyFlag)
        }

        if options.modelID != nil, options.modelDirectory != nil {
            throw SpeechdOptionError.mutuallyExclusive("--model", "--model-dir")
        }
        guard options.modelID != nil || options.modelDirectory != nil else {
            throw SpeechdOptionError.missingModel
        }
        return options
    }
}
