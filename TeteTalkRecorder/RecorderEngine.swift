import AVFoundation
import Foundation
import UIKit

enum RecorderState: Equatable {
    case idle
    case recording
    case sending
    case done
    case discarded(String)
    case error(String)
}

/// Records with AVAudioRecorder + metering (50 ms polling).
///
/// Silence detection is adaptive with hysteresis (design settled after
/// consultation with multiple AIs; see recorder_app_20261214.md):
///  - The noise floor is the median averagePower over 0.2–0.6 s after start
///    (the first 0.2 s is skipped: route-switch noise), and it slowly tracks
///    the environment while no voice has been detected yet.
///  - Voice-on threshold  = clamp(floor + sensitivity,    -42, -18) dBFS
///    Silence threshold   = clamp(floor + sensitivity - 5.5, -46, -22) dBFS
///  - Voice counts as detected after the level stays above the on-threshold
///    for 0.25 s continuously (debounce); the silence timer only resets when
///    the level stays above the on-threshold for 0.15 s.
/// Auto-stop rules:
///  - hard cap at maxSeconds
///  - silence: after voice detection, level at/below the silence threshold
///    for silenceSeconds (never before minRecordSeconds)
///  - no voice at all within noVoiceTimeoutSeconds -> discard, no upload
///  - auto-stop with total voice < minVoiceSeconds -> discard as misfire
final class RecorderEngine: NSObject, ObservableObject {
    static let shared = RecorderEngine()

    @Published private(set) var state: RecorderState = .idle
    @Published private(set) var elapsed: TimeInterval = 0
    @Published private(set) var levelDB: Float = -80
    @Published private(set) var voiceDetected = false

    private var recorder: AVAudioRecorder?
    private var timer: Timer?
    private var startedAt: Date?
    private var currentFileURL: URL?

    // Adaptive detection state
    private var calibrationSamples: [Float] = []
    private var noiseFloor: Float?
    private var onStreak: TimeInterval = 0
    private var silenceElapsed: TimeInterval = 0
    private var voiceTime: TimeInterval = 0

    private let settings = AppSettings.shared
    private let tickInterval: TimeInterval = 0.05

    private override init() { super.init() }

    var isRecording: Bool { state == .recording }

    func toggle() {
        if isRecording { stop(reason: .manual) } else { start() }
    }

    func start() {
        guard !isRecording else { return }
        AVAudioApplication.requestRecordPermission { [weak self] granted in
            DispatchQueue.main.async {
                guard let self else { return }
                guard granted else {
                    self.state = .error("マイクの許可がありません（設定アプリで許可してください）")
                    return
                }
                self.beginRecording()
            }
        }
    }

    private func beginRecording() {
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playAndRecord, mode: .default, options: [.allowBluetoothHFP])
            try session.setActive(true)

            let now = Date()
            let url = Uploader.pendingDirectory.appendingPathComponent(Uploader.fileName(for: now))
            let audioSettings: [String: Any] = [
                AVFormatIDKey: Int(kAudioFormatMPEG4AAC),
                AVSampleRateKey: 16_000,
                AVNumberOfChannelsKey: 1,
                AVEncoderAudioQualityKey: AVAudioQuality.medium.rawValue,
                AVEncoderBitRateKey: 48_000,
            ]
            let rec = try AVAudioRecorder(url: url, settings: audioSettings)
            rec.isMeteringEnabled = true
            rec.delegate = self
            guard rec.record() else {
                state = .error("録音を開始できませんでした")
                return
            }
            recorder = rec
            currentFileURL = url
            startedAt = now
            elapsed = 0
            levelDB = -80
            voiceDetected = false
            calibrationSamples = []
            noiseFloor = nil
            onStreak = 0
            silenceElapsed = 0
            voiceTime = 0
            state = .recording
            NotificationCenter.default.addObserver(
                self, selector: #selector(routeChanged),
                name: AVAudioSession.routeChangeNotification, object: session)
            timer = Timer.scheduledTimer(withTimeInterval: tickInterval, repeats: true) { [weak self] _ in
                self?.tick()
            }
        } catch {
            state = .error("録音の準備に失敗しました")
        }
    }

    @objc private func routeChanged() {
        // Input route changed mid-recording (e.g. AirPods removed):
        // stop safely instead of recording garbage.
        DispatchQueue.main.async { [weak self] in
            guard let self, self.isRecording else { return }
            self.stop(reason: .routeChange)
        }
    }

    private func onThreshold(floor: Float) -> Float {
        min(-18, max(-42, floor + Float(settings.sensitivityDB)))
    }

    private func offThreshold(floor: Float) -> Float {
        min(-22, max(-46, floor + Float(settings.sensitivityDB) - 5.5))
    }

    private func tick() {
        guard let rec = recorder, rec.isRecording else { return }
        rec.updateMeters()
        let power = rec.averagePower(forChannel: 0)
        levelDB = power
        elapsed = rec.currentTime

        // Calibration window: 0.2–0.6 s.
        if noiseFloor == nil {
            if elapsed >= 0.2 && elapsed <= 0.6 {
                calibrationSamples.append(power)
            } else if elapsed > 0.6 {
                let sorted = calibrationSamples.sorted()
                noiseFloor = sorted.isEmpty ? -50 : sorted[sorted.count / 2]
            }
        }

        if let floor = noiseFloor {
            // Slow floor tracking until the first voice is detected.
            if !voiceDetected && power < floor + 6 {
                noiseFloor = floor + 0.05 * (power - floor)
            }
            let onT = onThreshold(floor: noiseFloor ?? floor)
            let offT = offThreshold(floor: noiseFloor ?? floor)

            if power >= onT {
                onStreak += tickInterval
                voiceTime += tickInterval
                if onStreak >= 0.25 { voiceDetected = true }
                if onStreak >= 0.15 { silenceElapsed = 0 }
            } else if power <= offT {
                onStreak = 0
                if voiceDetected { silenceElapsed += tickInterval }
            } else {
                // Between thresholds: hold the silence timer.
                onStreak = 0
            }
        }

        if elapsed >= settings.maxSeconds {
            stop(reason: .cap)
        } else if voiceDetected,
                  elapsed >= settings.minRecordSeconds,
                  silenceElapsed >= settings.silenceSeconds {
            stop(reason: .silence)
        } else if !voiceDetected, noiseFloor != nil,
                  elapsed >= settings.noVoiceTimeoutSeconds {
            stop(reason: .noVoice)
        }
    }

    private enum StopReason { case manual, silence, cap, noVoice, routeChange }

    private func stop(reason: StopReason) {
        guard isRecording, let rec = recorder, let url = currentFileURL, let start = startedAt else { return }
        timer?.invalidate()
        timer = nil
        rec.stop()
        recorder = nil
        NotificationCenter.default.removeObserver(self, name: AVAudioSession.routeChangeNotification, object: nil)
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)

        let discard: String?
        switch reason {
        case .noVoice:
            discard = "声が検出できなかったため、送信せず破棄しました"
        case .silence, .cap, .routeChange:
            discard = voiceTime < settings.minVoiceSeconds
                ? "声が短すぎたため、送信せず破棄しました" : nil
        case .manual:
            discard = nil
        }
        if let discard {
            try? FileManager.default.removeItem(at: url)
            state = .discarded(discard)
            Uploader.shared.refreshPendingCount()
            return
        }

        if reason != .manual {
            UINotificationFeedbackGenerator().notificationOccurred(.success)
        }
        state = .sending
        Task {
            let ok = await Uploader.shared.upload(fileURL: url, recordedAt: start)
            await MainActor.run {
                if ok {
                    self.state = .done
                    UINotificationFeedbackGenerator().notificationOccurred(.success)
                } else {
                    self.state = .error(Uploader.shared.lastError ?? "送信に失敗しました（ファイルは保持されています）")
                }
                Uploader.shared.refreshPendingCount()
            }
        }
    }
}

extension RecorderEngine: AVAudioRecorderDelegate {
    func audioRecorderEncodeErrorDidOccur(_ recorder: AVAudioRecorder, error: Error?) {
        DispatchQueue.main.async { [weak self] in
            self?.state = .error("録音中にエラーが発生しました")
        }
    }
}
