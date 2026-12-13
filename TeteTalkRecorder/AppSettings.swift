import Foundation

/// User-tunable parameters. The silence detection itself is adaptive
/// (noise floor measured at the start of each recording, plus hysteresis);
/// these settings only tune its behaviour.
final class AppSettings: ObservableObject {
    static let shared = AppSettings()

    private let defaults = UserDefaults.standard
    private enum Key {
        static let silenceSeconds = "silenceSeconds"
        static let maxSeconds = "maxSeconds"
        static let sensitivityDB = "sensitivityDB"
    }

    /// Silence duration (after voice was detected) that triggers auto-stop.
    @Published var silenceSeconds: Double {
        didSet { defaults.set(silenceSeconds, forKey: Key.silenceSeconds) }
    }
    /// Hard cap on recording length.
    @Published var maxSeconds: Double {
        didSet { defaults.set(maxSeconds, forKey: Key.maxSeconds) }
    }
    /// Voice-onset margin above the measured noise floor, in dB.
    /// Higher = less sensitive (fewer false triggers in noise).
    @Published var sensitivityDB: Double {
        didSet { defaults.set(sensitivityDB, forKey: Key.sensitivityDB) }
    }

    /// Never silence-stop before this many seconds have elapsed.
    let minRecordSeconds: Double = 2.0
    /// If no voice is detected within this time, discard without uploading.
    let noVoiceTimeoutSeconds: Double = 5.0
    /// Total detected voice shorter than this is treated as a misfire
    /// (cough, clothing noise, button click) and discarded on auto-stop.
    let minVoiceSeconds: Double = 0.4

    private init() {
        silenceSeconds = defaults.object(forKey: Key.silenceSeconds) as? Double ?? 1.5
        maxSeconds = defaults.object(forKey: Key.maxSeconds) as? Double ?? 20.0
        sensitivityDB = defaults.object(forKey: Key.sensitivityDB) as? Double ?? 11.0
    }
}
