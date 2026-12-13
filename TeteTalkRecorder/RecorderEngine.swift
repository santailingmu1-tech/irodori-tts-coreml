import AVFoundation
import Foundation
import UIKit

enum RecorderState: Equatable {
    case idle
    case recording
    case sending
    case done
    case error(String)
}

/// Records with AVAudioRecorder + metering. Auto-stop rules:
///  - hard cap: maxSeconds after start (always)
///  - silence: once voice has been detected, if average power stays at or
///    below thresholdDB for silenceSeconds, stop
///  - min guard: never auto-stop before minRecordSeconds
///  - no-voice timeout: if no voice was ever detected and
///    noVoiceTimeoutSeconds > 0, stop at that point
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
    private var silenceElapsed: TimeInterval = 0

    private let settings = AppSettings.shared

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
                AVSampleRateKey: 44_100,
                AVNumberOfChannelsKey: 1,
                AVEncoderAudioQualityKey: AVAudioQuality.medium.rawValue,
                AVEncoderBitRateKey: 64_000,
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
            silenceElapsed = 0
            state = .recording
            UINotificationFeedbackGenerator().prepare()
            timer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
                self?.tick()
            }
        } catch {
            state = .error("録音の準備に失敗しました")
        }
    }

    private func tick() {
        guard let rec = recorder, rec.isRecording else { return }
        rec.updateMeters()
        let power = rec.averagePower(forChannel: 0)
        levelDB = power
        elapsed = rec.currentTime

        let threshold = Float(settings.thresholdDB)
        if power > threshold {
            voiceDetected = true
            silenceElapsed = 0
        } else if voiceDetected {
            silenceElapsed += 0.1
        }

        if elapsed >= settings.maxSeconds {
            stop(reason: .cap)
        } else if elapsed >= settings.minRecordSeconds,
                  voiceDetected,
                  silenceElapsed >= settings.silenceSeconds {
            stop(reason: .silence)
        } else if settings.noVoiceTimeoutSeconds > 0,
                  !voiceDetected,
                  elapsed >= settings.noVoiceTimeoutSeconds {
            stop(reason: .noVoice)
        }
    }

    private enum StopReason { case manual, silence, cap, noVoice }

    private func stop(reason: StopReason) {
        guard isRecording, let rec = recorder, let url = currentFileURL, let start = startedAt else { return }
        timer?.invalidate()
        timer = nil
        rec.stop()
        recorder = nil
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)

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
