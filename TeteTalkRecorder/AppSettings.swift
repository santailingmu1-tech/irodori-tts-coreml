import Foundation

/// User-tunable parameters. Defaults follow the design baseline agreed for v1;
/// they live in one place so they can be adjusted without touching the engine.
final class AppSettings: ObservableObject {
    static let shared = AppSettings()

    private let defaults = UserDefaults.standard
    private enum Key {
        static let silenceSeconds = "silenceSeconds"
        static let maxSeconds = "maxSeconds"
        static let thresholdDB = "thresholdDB"
        static let minRecordSeconds = "minRecordSeconds"
        static let noVoiceTimeoutSeconds = "noVoiceTimeoutSeconds"
    }

    /// Silence duration (after voice was detected) that triggers auto-stop.
    @Published var silenceSeconds: Double {
        didSet { defaults.set(silenceSeconds, forKey: Key.silenceSeconds) }
    }
    /// Hard cap on recording length.
    @Published var maxSeconds: Double {
        didSet { defaults.set(maxSeconds, forKey: Key.maxSeconds) }
    }
    /// Voice/silence threshold in dBFS (average power). Levels above are "voice".
    @Published var thresholdDB: Double {
        didSet { defaults.set(thresholdDB, forKey: Key.thresholdDB) }
    }
    /// Never auto-stop before this many seconds have elapsed.
    let minRecordSeconds: Double = 2.0
    /// If no voice is detected at all, stop after this many seconds
    /// (0 = keep recording until the hard cap).
    @Published var noVoiceTimeoutSeconds: Double {
        didSet { defaults.set(noVoiceTimeoutSeconds, forKey: Key.noVoiceTimeoutSeconds) }
    }

    private init() {
        silenceSeconds = defaults.object(forKey: Key.silenceSeconds) as? Double ?? 2.0
        maxSeconds = defaults.object(forKey: Key.maxSeconds) as? Double ?? 20.0
        thresholdDB = defaults.object(forKey: Key.thresholdDB) as? Double ?? -40.0
        noVoiceTimeoutSeconds = defaults.object(forKey: Key.noVoiceTimeoutSeconds) as? Double ?? 0.0
    }
}
