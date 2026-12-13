import IrodoriTTSV5
import AVFoundation
import Security
import SwiftUI
import UserNotifications

struct SynthesisHistory {
    struct Summary {
        let count: Int
        let belowTarget: Int
        let median: Double
        let p95: Double

        init?(_ values: [Double]) {
            guard !values.isEmpty else { return nil }
            let sorted = values.sorted()
            count = sorted.count
            belowTarget = sorted.prefix { $0 < 0.05 }.count
            median = (sorted[(count - 1) / 2] + sorted[count / 2]) / 2
            p95 = sorted[(95 * count - 1) / 100] // nearest rank
        }
    }

    private var recent: [(rtf: Double, total: Double)] = []
    var synthesis: Summary? { Summary(recent.map(\.rtf)) }
    var includingLoad: Summary? { Summary(recent.map(\.total)) }

    mutating func record(rtf: Double, total: Double) {
        guard rtf.isFinite, total.isFinite else { return }
        if recent.count == 50 { recent.removeFirst() }
        recent.append((rtf, total))
    }
}

@MainActor
final class TrialViewModel: ObservableObject {
    struct Installation: Equatable {
        let url: URL
        let format: IrodoriV5ModelVariant
        let downloaded: Bool

        var label: String { format.label }

        static func manual(in directory: URL) -> [Installation] {
            IrodoriV5ModelVariant.allCases.compactMap { expected in
                let url = directory.appendingPathComponent(expected.localFolder, isDirectory: true)
                guard let format = try? IrodoriV5ModelBundle.variant(at: url),
                      expected == .fp16 || format == .int8 else { return nil }
                return Installation(url: url, format: format, downloaded: false)
            }
        }
    }

    struct Clip {
        let result: IrodoriV5Result
        let url: URL
        let style: String
    }

    struct Preview {
        let label: String
        let seed: UInt32
        let url: URL
    }

    struct AlertMessage: Identifiable {
        let id = UUID()
        let text: String
    }

    static let defaultText = "今日はいい天気なので、近くの公園まで散歩に行きましょう。"
    static let defaultReference = "窓を開けると、気持ちのいい風が吹いてきました。"
    @Published var text = TrialViewModel.defaultText
    @Published var style = ""
    @Published var seed = "11"
    @Published private(set) var references: [IrodoriV5Reference] = []
    @Published private(set) var selectedReference: IrodoriV5Reference?
    @Published private(set) var currentClip: Clip?
    @Published private(set) var previousClip: Preview?
    @Published private(set) var candidate: Clip?
    @Published private(set) var metrics: IrodoriV5Metrics?
    @Published private(set) var measuringPreload = false
    @Published private(set) var history = SynthesisHistory()
    @Published private(set) var ready = false
    @Published private(set) var installations = [Installation]()
    @Published private(set) var activeModel: Installation?
    @Published private(set) var warmed = false
    @Published private(set) var preloadStarted: Date?
    private var preloadTask: Task<Void, Never>?
    private var preloadID: UUID?
    private var stageStarted = ContinuousClock.now
    #if os(iOS)
    private var previousIdleSetting = false
    #endif
    @Published private(set) var activity: String?
    @Published private(set) var status: String?
    @Published private(set) var currentBytes = IrodoriV5Memory.current()
    @Published private(set) var modelBytes: UInt64?
    @Published private(set) var freeBytes: UInt64?
    @Published private(set) var downloaded = [IrodoriV5ModelVariant: IrodoriV5InstalledModel]()
    @Published private(set) var partial = [IrodoriV5ModelVariant: UInt64]()
    @Published private(set) var manualFormats = Set<IrodoriV5ModelVariant>()
    @Published private(set) var downloading: IrodoriV5ModelVariant?
    @Published private(set) var downloadProgress: IrodoriV5DownloadProgress?
    @Published private(set) var storageMessage: String?
    @Published private(set) var playing: URL?
    @Published var alert: AlertMessage?
    @Published var queueEnabled = false
    @Published var queueURLString = ""
    @Published var queueToken = ""
    /// Playback volume multipliers for queued lines (measure4e,
    /// Suzuki's proposal): two sliders on the auto-receive tab —
    /// one for when nothing else is playing, one for when another
    /// app's audio is running (isOtherAudioPlaying at play start).
    /// The second is what lets a line sit on top of a video
    /// without ducking the video: the line itself gets louder
    /// instead of the other app getting quieter. Persisted in
    /// UserDefaults; defaults 1.0 / 1.8 (see applyQueueUserGain).
    /// measure4f adds an output-volume linkage on top of the
    /// other-audio multiplier (see volumeLinkFactor) and logs
    /// every persisted change of these two values as [GAINSET]
    /// (see persistQueueGains).
    @Published var queueGainNormal = 1.0
    @Published var queueGainOtherAudio = 1.8
    /// The gain values last written to UserDefaults (measure4f).
    /// persistQueueGains compares against these so a slider move
    /// leaves a [GAINSET] trail — in the measure4e field session
    /// the other-audio gain went from 2.5 to 2.3 between two
    /// plays with no record of when or how it changed.
    private var persistedGainNormal: Double?
    private var persistedGainOtherAudio: Double?
    @Published private(set) var queueStatus: String?
    @Published private(set) var queueTransportLabel = "ポーリング"
    private var queueWSLive = false {
        didSet { queueTransportLabel = queueWSLive ? "WebSocket接続中" : "ポーリング" }
    }
    private var wsTask: URLSessionWebSocketTask?
    private var wsReceiveTask: Task<Void, Never>?
    private var wsPingTask: Task<Void, Never>?
    private var wsReconnectTask: Task<Void, Never>?
    private var wsReconnectDelaySeconds = 1.0
    /// Liveness bookkeeping for the WebSocket (measure4g).
    /// `queueWSLive` alone proved too optimistic in the field: it
    /// stays true while the app is suspended (nothing can clear it)
    /// and while the socket is half-open, so the status could read
    /// "WebSocket接続中" over a connection that would never deliver
    /// again. The timestamps below give the watchdog and the
    /// foreground resync something checkable instead: when the last
    /// application-level "pong" actually came back.
    private var wsConnectedAt: Date?
    private var wsLastPongAt: Date?
    private var lastWatchdogKARepairAt: Date?
    @Published private(set) var queueLastItemCreatedAt: Date?
    @Published private(set) var queueLastFetchAt: Date?
    @Published private(set) var queueLastSynthAt: Date?
    @Published private(set) var queueLastSynthSeconds: Double?
    @Published private(set) var queueLastPlayAt: Date?
    private var queueTask: Task<Void, Never>?
    private var queueForeground = true
    private var queueProcessing = false
    @Published private(set) var queueEventLogText = ""
    /// One ID per app launch. Every log line (text and JSONL) carries
    /// it, so a reader can tell from the log alone whether the app was
    /// restarted (new boot_id) or merely resumed (same boot_id).
    let bootID = UUID()
    private let bootPID = ProcessInfo.processInfo.processIdentifier
    private var heartbeatTask: Task<Void, Never>?
    #if os(iOS)
    private var keepAlivePlayer: AVAudioPlayer?
    /// True while the shared session carries .duckOthers for an
    /// audible line (see play(_:)); cleared when the plain category
    /// is restored after the line ends.
    private var audibleDuckApplied = false
    /// In-flight keep-alive recovery after an interruption ended
    /// (see recoverQueueKeepAliveWithRetry). Cancelled when a new
    /// interruption begins or auto-receive is turned off.
    private var keepAliveRecoveryTask: Task<Void, Never>?
    /// Background-task assertion taken when an interruption begins
    /// (measure4b), so the dense recovery retries after the
    /// interruption ends have execution time to run in. Ended on
    /// recovery success, on give-up, on foreground return, or by
    /// the expiration handler.
    private var recoveryBgTaskID: UIBackgroundTaskIdentifier = .invalid
    private var interruptionObserver: NSObjectProtocol?
    private var routeChangeObserver: NSObjectProtocol?
    private var mediaResetObserver: NSObjectProtocol?
    #endif

    private let documents: URL
    private let store: IrodoriV5ModelStore
    private let modelSource: IrodoriV5ModelSource
    private var downloadTask: Task<Void, Never>?
    private var downloadID: UUID?
    var models: URL { activeModel?.url ?? documents.appendingPathComponent("Models") }
    private let library: IrodoriV5ReferenceLibrary
    private var engine: IrodoriV5Engine
    private let clipDirectory: URL
    private var player: AVAudioPlayer?

    init(documents: URL, support: URL, cache: URL, modelSource: IrodoriV5ModelSource = .preview) {
        self.documents = documents
        self.modelSource = modelSource
        store = IrodoriV5ModelStore(directory: support.appendingPathComponent("IrodoriVoiceLab/Downloads"))
        clipDirectory = cache.appendingPathComponent("IrodoriVoiceLab")
        library = IrodoriV5ReferenceLibrary(root: support.appendingPathComponent("IrodoriVoiceLab/References"))
        engine = IrodoriV5Engine(modelDirectory: documents.appendingPathComponent("Models"), referenceLibrary: library)
        refreshModels()
        reloadReferences()
        let selected = UserDefaults.standard.string(forKey: "trialReferenceID")
        selectedReference = references.first { $0.id.uuidString == selected }
        queueEnabled = UserDefaults.standard.bool(forKey: "voiceQueueEnabled")
        queueURLString = UserDefaults.standard.string(forKey: "voiceQueueURL") ?? VoiceQueueClient.defaultURL
        if let stored = UserDefaults.standard.object(forKey: "voiceQueueGainNormal") as? Double {
            queueGainNormal = min(3.0, max(0.5, stored))
        }
        if let stored = UserDefaults.standard.object(forKey: "voiceQueueGainOtherAudio") as? Double {
            queueGainOtherAudio = min(3.0, max(0.5, stored))
        }
        persistedGainNormal = queueGainNormal
        persistedGainOtherAudio = queueGainOtherAudio
        queueToken = VoiceQueueKeychain.load() ?? ""
        restoreQueueEventLog()
        logQueueEvent("LIFE", "アプリ起動 boot_id=\(bootID.uuidString) pid=\(bootPID) build=measure4g")
        #if os(iOS)
        NotificationCenter.default.addObserver(
            forName: UIApplication.willTerminateNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in self?.logQueueEvent("LIFE", "willTerminate通知") }
        }
        NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.logQueueEvent("LIFE", "メモリ警告 (footprint=\(Self.formatMB(IrodoriV5Memory.current())))")
            }
        }
        #endif
        updateQueuePolling()
    }

    var busy: Bool { activity != nil }

    func clearHistory() { history = SynthesisHistory() }

    private func resetEngine() {
        clearHistory()
        metrics = nil
        warmed = false
        // Release the previous session and its cached plans, keeping saved audio available.
        engine = IrodoriV5Engine(modelDirectory: models, referenceLibrary: library)
    }

    func chooseModel(_ format: IrodoriV5ModelVariant) {
        guard !busy, installations.contains(where: { $0.format == format }) else { return }
        UserDefaults.standard.set(format.rawValue, forKey: "trialWeightFormat")
        refreshModels()
    }

    func refreshModels() {
        guard !busy else { return }
        let variants = IrodoriV5ModelVariant.allCases
        let managed = variants.compactMap { store.installed($0) }
        downloaded = Dictionary(uniqueKeysWithValues: managed.map { ($0.variant, $0) })
        partial = Dictionary(uniqueKeysWithValues: variants.map { ($0, store.partialBytes(for: $0)) })
        let manual = Installation.manual(in: documents)
        manualFormats = Set(manual.map(\.format))
        let choices = variants.compactMap { variant in
            if let copy = downloaded[variant] {
                return Installation(url: copy.directory, format: variant, downloaded: true)
            }
            return manual.first { $0.format == variant }
        }
        if choices != installations { installations = choices }
        let preferred = UserDefaults.standard.string(forKey: "trialWeightFormat")
        let next = choices.first { $0.format.rawValue == preferred } ?? choices.first
        if next != activeModel {
            stopPlayback()
            clearCandidate()
            if let clip = currentClip, let label = activeModel?.label {
                if let previousClip { try? FileManager.default.removeItem(at: previousClip.url) }
                // The previous take only needs its WAV for playback, not an
                // in-memory copy of its samples or the model that made it.
                previousClip = Preview(label: label, seed: clip.result.seed, url: clip.url)
            }
            currentClip = nil
            status = nil
            activeModel = next
            resetEngine()
            #if os(iOS)
            for choice in choices {
                var folder = choice.url
                var values = URLResourceValues()
                values.isExcludedFromBackup = true
                try? folder.setResourceValues(values)
            }
            #endif
        }
        ready = next != nil
        modelBytes = ready ? IrodoriV5ModelBundle.installedBytes(at: models) : nil
        let key: Set<URLResourceKey> = [.volumeAvailableCapacityKey]
        let available = (try? store.directory.resourceValues(forKeys: key).volumeAvailableCapacity)
            ?? (try? documents.resourceValues(forKeys: key).volumeAvailableCapacity)
        freeBytes = available.map { UInt64(max(0, $0)) }
        refreshDisplay()
    }

    func downloadModel(_ variant: IrodoriV5ModelVariant) {
        guard !busy, downloaded[variant] == nil else { return }
        downloading = variant
        downloadProgress = nil
        storageMessage = nil
        let operation = UUID()
        downloadID = operation
        downloadTask = run("\(variant.label) をダウンロード中…") { [self] in
            defer {
                self.downloading = nil
                self.downloadID = nil
                self.downloadProgress = nil
                self.downloadTask = nil
            }
            do {
                let target = try await self.store.install(variant, from: self.modelSource) { [weak self] progress in
                    Task { @MainActor in
                        guard let self, self.downloadID == operation,
                              progress.receivedBytes >= (self.downloadProgress?.receivedBytes ?? 0) else { return }
                        self.downloadProgress = progress
                    }
                }
                UserDefaults.standard.set(target.variant.rawValue, forKey: "trialWeightFormat")
                self.storageMessage = "\(variant.label) を取得しました。合成に使えます。"
            } catch is CancellationError {
                self.storageMessage = "ダウンロードを中止しました。完了済みのファイルは再開時に再利用できます。"
            } catch let error as URLError where error.code == .cancelled {
                self.storageMessage = "ダウンロードを中止しました。"
            } catch {
                self.storageMessage = error.localizedDescription
            }
        }
    }

    func cancelDownload() { downloadTask?.cancel() }

    func removeDownloaded(_ variant: IrodoriV5ModelVariant) {
        guard let copy = downloaded[variant] else { return }
        _ = run("\(variant.label) を削除中…") {
            if self.activeModel?.url == copy.directory { await self.engine.unload() }
            try await self.store.remove(variant)
            self.storageMessage = "\(variant.label) のダウンロード版を削除しました。"
        }
    }

    func discardPartial(_ variant: IrodoriV5ModelVariant) {
        _ = run("一時ファイルを削除中…") {
            try await self.store.discardPartial(variant)
            self.storageMessage = "\(variant.label) の一時ファイルを削除しました。"
        }
    }

    func refreshDisplay() {
        if preloadID != nil, stageStarted.duration(to: .now) >= .seconds(60) {
            stopPreload(timedOut: true)
        }
        currentBytes = IrodoriV5Memory.current()
        if player?.isPlaying == false { playing = nil }
    }

    func preload() {
        guard ready, !busy else { return }
        let request: IrodoriV5Request
        do {
            request = try makeRequest(text: text.isEmpty ? Self.defaultText : text, style: style,
                                      seed: seed, reference: selectedReference)
        } catch {
            alert = AlertMessage(text: error.localizedDescription)
            return
        }
        stopPlayback()
        status = nil
        warmed = false
        let id = UUID()
        preloadID = id
        preloadStarted = Date()
        #if os(iOS)
        previousIdleSetting = UIApplication.shared.isIdleTimerDisabled
        UIApplication.shared.isIdleTimerDisabled = true
        #endif
        showPreloadStage(.preparing, id: id)
        let update: @Sendable (IrodoriV5PreloadStage) -> Void = { [weak self] stage in
            Task { @MainActor in self?.showPreloadStage(stage, id: id) }
        }
        preloadTask = Task(priority: .userInitiated) { [weak self, engine] in
            let result: Result<IrodoriV5Metrics, Error>
            do { result = .success(try await engine.preloadFirstSegment(request, progress: update)) }
            catch { result = .failure(error) }
            guard let self, self.preloadID == id else { return }
            self.finishPreload()
            switch result {
            case .success(let value):
                self.metrics = value
                self.measuringPreload = true
                self.warmed = true
                self.status = String(format: "事前ロード完了（%.1f秒）。別の文章もそのまま合成できます。", value.elapsedMS / 1000)
            case .failure(let error):
                self.alert = AlertMessage(text: error.localizedDescription)
            }
            self.refreshModels()
        }
    }

    private func showPreloadStage(_ stage: IrodoriV5PreloadStage, id: UUID) {
        guard id == preloadID else { return }
        stageStarted = .now
        switch stage {
        case .preparing: activity = "モデルを確認中"
        case .reference: activity = "参照音声を解析中"
        case .style: activity = "話し方を解析中"
        case .text: activity = "本文を解析中"
        case .generation: activity = "音声生成モデルを準備中"
        case .decoder(let index): activity = "波形復元を準備中（\(index + 1)/4）"
        }
    }

    private func finishPreload() {
        preloadID = nil
        preloadTask = nil
        preloadStarted = nil
        activity = nil
        #if os(iOS)
        UIApplication.shared.isIdleTimerDisabled = previousIdleSetting
        #endif
    }

    func stopPreload(timedOut: Bool = false) {
        guard preloadID != nil else { return }
        let stage = activity ?? "事前ロード"
        preloadTask?.cancel()
        finishPreload()
        // Keep the session on normal cancellation so an in-flight Core ML load
        // can be reused. Only abandon the actor when a stage stops responding.
        if timedOut {
            engine = IrodoriV5Engine(modelDirectory: models, referenceLibrary: library)
        }
        status = timedOut
            ? "「\(stage)」で60秒間進まなかったため事前ロードを中止しました。空き容量を確認して再試行してください。"
            : "事前ロードを中止しました。"
    }

    func synthesize() {
        run("音声を合成中…") {
            let request = try self.makeRequest(text: self.text, style: self.style, seed: self.seed, reference: self.selectedReference)
            let result = try await self.engine.synthesize(request)
            let clip = try await self.saveClip(result, style: request.style, previous: self.currentClip?.url)
            self.currentClip = clip
            self.measuringPreload = false
            self.metrics = result.metrics
            self.play(clip.url)
            self.history.record(rtf: result.metrics.rtf, total: result.metrics.totalRTF)
        }
    }

    func importReference(_ url: URL) {
        run("参照音声を登録中…") {
            let (item, clipped) = try await self.engine.importReference(from: url)
            self.reloadReferences()
            self.select(item)
            self.status = clipped ? "先頭30秒を参照音声として登録しました。" : "参照音声を登録しました。"
        }
    }

    func createCandidate(text: String, style: String, seed: String) {
        run("参照音声の候補を生成中…") {
            let request = try self.makeRequest(text: text, style: style, seed: seed, reference: nil)
            let result = try await self.engine.synthesize(request)
            self.candidate = try await self.saveClip(result, style: request.style, previous: self.candidate?.url)
        }
    }

    func saveAsReference(_ clip: Clip, title: String, onSaved: @escaping @MainActor () -> Void = {}) {
        run("参照音声を登録中…") {
            let limit = IrodoriV5Audio.referenceLimitSeconds * IrodoriV5Audio.sampleRate
            let samples = Array(clip.result.samples.prefix(limit))
            let item = try await self.engine.saveReference(samples: samples, title: title, origin: .generated,
                                                           seed: clip.result.seed, style: clip.style)
            self.reloadReferences()
            self.select(item)
            self.status = samples.count < clip.result.samples.count
                ? "生成した音声の先頭30秒を参照に設定しました。"
                : "生成した音声を参照に設定しました。"
            onSaved()
        }
    }

    func select(_ item: IrodoriV5Reference?) {
        selectedReference = item
        UserDefaults.standard.set(item?.id.uuidString, forKey: "trialReferenceID")
    }

    func delete(_ item: IrodoriV5Reference) {
        run("参照音声を削除中…") {
            try await self.engine.removeReference(item)
            if self.selectedReference?.id == item.id { self.select(nil) }
            self.reloadReferences()
        }
    }

    func previewReference(_ item: IrodoriV5Reference) { play(library.url(for: item)) }

    func play(_ url: URL) {
        if playing == url {
            stopPlayback()
            return
        }
        stopPlayback()
        if let failure = startPlaybackOnce(url, shape: .duck, attemptLabel: "(手動再生)") {
            alert = AlertMessage(text: failure.localizedDescription)
        }
    }

    /// The category shapes a playback start can take (measure4c):
    /// - duck: .playback / .spokenAudio / [.duckOthers] — the
    ///   other app keeps playing, turned down under the line.
    /// - priority: .playback / .spokenAudio / no options —
    ///   activating interrupts the other app for the duration of
    ///   the line only, then gives the audio back.
    /// - mix: .playback / .default / [.mixWithOthers] — the
    ///   waiting category; the line joins whatever is playing at
    ///   full volume.
    private enum PlaybackShape {
        case duck, priority, mix
        var logName: String {
            switch self {
            case .duck: return "duck"
            case .priority: return "priority"
            case .mix: return "mix"
            }
        }
    }

    /// One playback-start attempt under an explicit category
    /// shape. Returns nil when a player is playing afterwards, or
    /// the error that stopped the start.
    ///
    /// Every attempt is logged to [PLAY] with the shape name and
    /// the session summary (measure4c): measure4b's background
    /// playback failure — the audible setActive returning
    /// 560557684 (!int) at play_start — could not be read after
    /// the fact because the play lines carried no session state at
    /// all, above all whether other audio was playing at that
    /// moment. The attempt line now records the session summary
    /// (category / mode / options actually in force, route, and
    /// otherAudio — whether another app was playing at that
    /// instant) on both success and failure, so the log shows
    /// which shape (duck / priority / mix) finally got through.
    @discardableResult
    private func startPlaybackOnce(_ url: URL, shape: PlaybackShape, attemptLabel: String) -> Error? {
        player?.stop()
        player = nil
        playing = nil
        do {
            #if os(iOS)
            let session = AVAudioSession.sharedInstance()
            switch shape {
            case .duck:
                try applyAudibleCategory(to: session)
            case .priority:
                try applyPriorityCategory(to: session)
            case .mix:
                try applyWaitingCategory(to: session)
            }
            try session.setActive(true)
            audibleDuckApplied = shape == .duck
            #endif
            let audio = try AVAudioPlayer(contentsOf: url)
            guard audio.play() else { throw IrodoriV5Error.input("音声を再生できませんでした。") }
            player = audio
            playing = url
            #if os(iOS)
            logQueueEvent("PLAY", "再生開始 \(attemptLabel) shape=\(shape.logName) 成功 (\(Self.audioSessionSummary()))")
            #else
            logQueueEvent("PLAY", "再生開始 \(attemptLabel) shape=\(shape.logName) 成功")
            #endif
            return nil
        } catch {
            // measure4a: keep the full NSError in the event log, not
            // only the alert's localized text — the code of a failed
            // setActive decides which recovery can work at all.
            #if os(iOS)
            logQueueEvent("PLAY", "再生開始 \(attemptLabel) shape=\(shape.logName) 失敗 (\(Self.describeError(error))) (\(Self.audioSessionSummary()))")
            #else
            logQueueEvent("PLAY", "再生開始 \(attemptLabel) shape=\(shape.logName) 失敗 (\(Self.describeError(error)))")
            #endif
            return error
        }
    }

    /// Start a queued line's playback (measure4e; output-volume
    /// linkage added in measure4f). The clip is
    /// gain-normalized first (see normalizeQueueClipGain), then
    /// the user's volume multiplier for the moment is applied
    /// (see applyQueueUserGain).
    ///
    /// Attempt order depends on where the app is, because the
    /// measure4c field test settled what the background allows:
    /// all three background plays went through on mix only, while
    /// duck and priority failed every time with 560557684
    /// (!int) — even with otherAudio=false, so switching the
    /// session to a non-mix category from the background appears
    /// to be refused in itself, not just when another app is
    /// playing.
    ///
    /// - Background: mix first (試行1). If mix fails, the
    ///   remaining shapes are still tried as fallback —
    ///   priority ×2, duck ×2, then mix ×2 again, 0.4 s apart —
    ///   and a total failure returns false, which the caller
    ///   turns into play_failed_all + local notification (the
    ///   line is not acked).
    /// - Foreground: the measure4c order, unchanged — duck
    ///   first, then priority ×2, then mix ×3.
    /// Every attempt logs its shape via startPlaybackOnce.
    /// Returns true only when a player is actually playing.
    private func playQueueClip(_ url: URL) async -> Bool {
        normalizeQueueClipGain(url)
        applyQueueUserGain(url)
        let attempts: [(shape: PlaybackShape, label: String)] = queueForeground
            ? [(.duck, "試行1"),
               (.priority, "フォールバック試行1"), (.priority, "フォールバック試行2"),
               (.mix, "フォールバック試行3"), (.mix, "フォールバック試行4"), (.mix, "フォールバック試行5")]
            : [(.mix, "試行1"),
               (.priority, "フォールバック試行1"), (.priority, "フォールバック試行2"),
               (.duck, "フォールバック試行3"), (.duck, "フォールバック試行4"),
               (.mix, "フォールバック試行5"), (.mix, "フォールバック試行6")]
        for (index, attempt) in attempts.enumerated() {
            if index > 0 {
                try? await Task.sleep(for: .milliseconds(400))
            }
            if startPlaybackOnce(url, shape: attempt.shape, attemptLabel: attempt.label) == nil {
                return true
            }
        }
        return false
    }

    /// Peak-normalize a synthesized queue clip in place before
    /// playback (measure4d). The measure4c plays that went
    /// through on mix sounded quiet: mix is an equal blend (no
    /// ducking of the other app, no priority for this one) and
    /// the player already runs at its default volume of 1.0, so
    /// the only lever left is the level of the WAV itself.
    ///
    /// The synthesized WAV is 16-bit PCM mono with the canonical
    /// 44-byte header (IrodoriV5Audio.writeWAV). If its peak sits
    /// below the target of -1 dBFS (0.891), every sample is
    /// scaled by target/peak — a pure peak normalization, so the
    /// loudest sample lands exactly on the target and clipping
    /// is impossible by construction. Clips already at or above
    /// the target are left untouched (never attenuated). The
    /// reference audio is never passed through here. The applied
    /// treatment and the measured peaks are logged to [GAIN] so a
    /// measurement run can read what was done to each clip.
    private func normalizeQueueClipGain(_ url: URL) {
        do {
            var data = try Data(contentsOf: url)
            guard data.count > 44 else {
                logQueueEvent("GAIN", "正規化スキップ（ファイルが短い） bytes=\(data.count)")
                return
            }
            let sampleCount = (data.count - 44) / 2
            guard sampleCount > 0 else {
                logQueueEvent("GAIN", "正規化スキップ（サンプルなし）")
                return
            }
            func readSample(_ index: Int) -> Int32 {
                let offset = 44 + index * 2
                let lo = UInt32(data[offset])
                let hi = UInt32(data[offset + 1])
                return Int32(Int16(bitPattern: UInt16(lo | (hi << 8))))
            }
            var peak: Int32 = 0
            for index in 0..<sampleCount {
                let magnitude = abs(readSample(index))
                if magnitude > peak { peak = magnitude }
            }
            guard peak > 0 else {
                logQueueEvent("GAIN", "正規化スキップ（無音クリップ）")
                return
            }
            let peakDB = 20 * log10(Double(peak) / 32768.0)
            let targetPeak = 0.891 // -1 dBFS
            let gain = targetPeak / (Double(peak) / 32768.0)
            guard gain > 1.0 else {
                logQueueEvent("GAIN", "正規化なし peak=\(String(format: "%.1f", peakDB))dBFS（目標 -1dBFS 以上）")
                return
            }
            data.withUnsafeMutableBytes { raw in
                let samples = raw.bindMemory(to: Int16.self)
                for index in 0..<sampleCount {
                    let scaled = (Double(samples[44 / 2 + index]) * gain).rounded()
                    samples[44 / 2 + index] = Int16(max(-32767.0, min(32767.0, scaled)))
                }
            }
            try data.write(to: url, options: .atomic)
            let gainDB = 20 * log10(gain)
            logQueueEvent("GAIN", "ピーク正規化適用 peak \(String(format: "%.1f", peakDB))dBFS → -1.0dBFS gain=+\(String(format: "%.1f", gainDB))dB")
        } catch {
            logQueueEvent("GAIN", "正規化失敗 (\(Self.describeError(error)))")
        }
    }

    /// Apply the user's volume multiplier to a queue clip, after
    /// peak normalization (measure4e, Suzuki's proposal). Two
    /// sliders on the auto-receive tab set the multipliers, and
    /// the one that applies is chosen by whether another app is
    /// playing at the moment playback starts
    /// (AVAudioSession.isOtherAudioPlaying):
    ///
    /// - otherAudio=false → queueGainNormal (default 1.0: the
    ///   level verified in the measure4d field test — peak
    ///   normalization only, nothing competes with the line, so
    ///   no extra gain by default).
    /// - otherAudio=true → queueGainOtherAudio (default 1.8,
    ///   ≈ +5.1 dB: the measure4d mix plays still sat under a
    ///   video's audio, and mix cannot duck the other side, so
    ///   the line itself starts louder — the ducking-equivalent
    ///   effect Suzuki asked for, from the other direction).
    ///
    /// Both sliders span 0.5–3.0 and persist in UserDefaults.
    ///
    /// Before the multiplier, a light compressor works on the
    /// average level: the measure4d field test showed the peak
    /// lever is spent (the synthesized clip already peaked at
    /// -0.0 dBFS, so peak normalization applied 0 dB) while the
    /// line still sounded small under a video — what was missing
    /// is RMS, not peak. The compressor (threshold -18 dBFS,
    /// 3:1, attack 5 ms / release 150 ms, envelope-follower)
    /// pulls the peaks down, and makeup gain then restores the
    /// original peak (capped at +8 dB), which raises everything
    /// in between. After that the user multiplier applies, with
    /// the tanh soft limiter above the 0.8 knee when the
    /// multiplier is over 1 (peaks fold down instead of being
    /// chopped flat; no hard clipping); a multiplier under 1 is
    /// a plain linear attenuation on top of the compression.
    /// The applied multiplier, the otherAudio verdict, the
    /// makeup amount, the soft-limited sample count and the
    /// RMS before/after go to [GAIN], so a measurement run can
    /// tie the numbers to how the line actually sounded.
    ///
    /// measure4f (last patch, Suzuki's direction: look at both
    /// the voice multiplier and the iPhone's volume, and set
    /// the level so the line gets through): the session's
    /// outputVolume is read at play start and recorded on every
    /// [GAIN] line, and in the other-audio case the slider
    /// multiplier is scaled by a volume-linkage factor (see
    /// volumeLinkFactor): the louder the owner is listening,
    /// the thicker the line is made. Scope decisions, made
    /// deliberately:
    ///
    /// - Linkage applies only when otherAudio=true. With
    ///   nothing else playing, the device volume already scales
    ///   the line itself, so the verified measure4d baseline
    ///   (peak normalization only) is left untouched.
    /// - Linkage applies only when the slider asks for a boost
    ///   (> 1.0). A slider at or below 1.0 is an explicit
    ///   "keep it down" and is never overridden.
    /// - The effective gain is clamped to the sliders' own
    ///   range (0.5–3.0): 3.0 is where the measure4e field test
    ///   measured audible distortion (softLimited 14.3%), so
    ///   the linkage may approach that line but not cross it.
    ///
    /// Honest limit, recorded for the next judgment: the system
    /// volume scales the other app and this line by the same
    /// factor, so the linkage cannot change the true relative
    /// level — it is a scene heuristic ("a scene where the
    /// owner listens loudly gets a thicker line"), and the
    /// logged outputVolume is what lets a field run judge
    /// whether the heuristic actually helps.
    private func applyQueueUserGain(_ url: URL) {
        #if os(iOS)
        let session = AVAudioSession.sharedInstance()
        let otherAudio = session.isOtherAudioPlaying
        let outputVolume = Double(session.outputVolume)
        #else
        let otherAudio = false
        let outputVolume = 0.0
        #endif
        let sliderGain = min(3.0, max(0.5, otherAudio ? queueGainOtherAudio : queueGainNormal))
        let linkFactor = (otherAudio && sliderGain > 1.0) ? Self.volumeLinkFactor(outputVolume) : 1.0
        let gain = min(3.0, max(0.5, sliderGain * linkFactor))
        let gainText = String(format: "%.1f", sliderGain)
        let volText = String(format: "%.2f", outputVolume)
        let linkText = String(format: "x%.2f", linkFactor)
        let effText = String(format: "%.2f", gain)
        guard abs(gain - 1.0) > 0.001 else {
            logQueueEvent("GAIN", "user_gain=\(gainText) (otherAudio=\(otherAudio)) vol=\(volText) link=\(linkText) eff=\(effText) スキップ（等倍）")
            return
        }
        do {
            var data = try Data(contentsOf: url)
            guard data.count > 44 else {
                logQueueEvent("GAIN", "user_gain=\(gainText) (otherAudio=\(otherAudio)) vol=\(volText) link=\(linkText) eff=\(effText) スキップ（ファイルが短い） bytes=\(data.count)")
                return
            }
            let sampleCount = (data.count - 44) / 2
            guard sampleCount > 0 else {
                logQueueEvent("GAIN", "user_gain=\(gainText) (otherAudio=\(otherAudio)) vol=\(volText) link=\(linkText) eff=\(effText) スキップ（サンプルなし）")
                return
            }
            // Work on a Double copy: the stage is compressor →
            // user gain → soft limiter, with RMS measured at
            // both ends for the [GAIN] line.
            var samples = [Double](repeating: 0, count: sampleCount)
            var peakBefore = 0.0
            var sumSquares = 0.0
            for index in 0..<sampleCount {
                let offset = 44 + index * 2
                let rawSample = Int16(bitPattern: UInt16(data[offset]) | (UInt16(data[offset + 1]) << 8))
                let v = Double(rawSample) / 32768.0
                samples[index] = v
                peakBefore = max(peakBefore, abs(v))
                sumSquares += v * v
            }
            let rmsBefore = sqrt(sumSquares / Double(sampleCount))

            // Light compressor: envelope follower (attack 5 ms,
            // release 150 ms, sample rate read from the WAV
            // header), 3:1 above -18 dBFS, then makeup gain
            // restoring the original peak (capped at +8 dB).
            let parsedRate = UInt32(data[24]) | (UInt32(data[25]) << 8) | (UInt32(data[26]) << 16) | (UInt32(data[27]) << 24)
            let sampleRate = parsedRate > 0 ? Double(parsedRate) : 24000.0
            let attack = exp(-1.0 / (0.005 * sampleRate))
            let release = exp(-1.0 / (0.150 * sampleRate))
            let threshold = pow(10.0, -18.0 / 20.0)
            var envelope = 0.0
            var peakAfterComp = 0.0
            for index in 0..<sampleCount {
                let magnitude = abs(samples[index])
                let coefficient = magnitude > envelope ? attack : release
                envelope = coefficient * envelope + (1.0 - coefficient) * magnitude
                if envelope > threshold {
                    samples[index] *= (threshold + (envelope - threshold) / 3.0) / envelope
                }
                peakAfterComp = max(peakAfterComp, abs(samples[index]))
            }
            var makeupDB = 0.0
            if peakAfterComp > 0, peakBefore > peakAfterComp {
                let makeup = min(peakBefore / peakAfterComp, pow(10.0, 8.0 / 20.0))
                makeupDB = 20 * log10(makeup)
                for index in 0..<sampleCount { samples[index] *= makeup }
            }

            // User multiplier; above the 0.8 knee a tanh soft
            // limiter folds the peaks down (continuous with the
            // linear region at the knee — value and slope both
            // match — and asymptotic to full scale), so a
            // multiplier over 1 never hard-clips.
            let knee = 0.8
            var softLimited = 0
            var outSquares = 0.0
            for index in 0..<sampleCount {
                let v = samples[index] * gain
                let magnitude = abs(v)
                var out = v
                if gain > 1.0, magnitude > knee {
                    softLimited += 1
                    out = (v < 0 ? -1.0 : 1.0)
                        * (knee + (1.0 - knee) * tanh((magnitude - knee) / (1.0 - knee)))
                }
                samples[index] = out
                outSquares += out * out
            }
            let rmsAfter = sqrt(outSquares / Double(sampleCount))

            data.withUnsafeMutableBytes { raw in
                let intSamples = raw.bindMemory(to: Int16.self)
                for index in 0..<sampleCount {
                    let scaled = (samples[index] * 32767.0).rounded()
                    intSamples[44 / 2 + index] = Int16(max(-32767.0, min(32767.0, scaled)))
                }
            }
            try data.write(to: url, options: .atomic)
            let rmsBeforeDB = 20 * log10(max(rmsBefore, 1e-9))
            let rmsAfterDB = 20 * log10(max(rmsAfter, 1e-9))
            logQueueEvent("GAIN", "user_gain=\(gainText) (otherAudio=\(otherAudio)) vol=\(volText) link=\(linkText) eff=\(effText) applied comp makeup=+\(String(format: "%.1f", makeupDB))dB softLimited=\(softLimited)/\(sampleCount) rms=\(String(format: "%.1f", rmsBeforeDB))→\(String(format: "%.1f", rmsAfterDB))dBFS")
        } catch {
            logQueueEvent("GAIN", "user_gain=\(gainText) (otherAudio=\(otherAudio)) vol=\(volText) link=\(linkText) eff=\(effText) 適用失敗 (\(Self.describeError(error)))")
        }
    }

    /// Output-volume linkage curve (measure4f). Flat ×1.0 at
    /// outputVolume ≤ 0.5 — a quiet scene needs no help — then
    /// a linear ramp to ×1.3 (≈ +2.3 dB) at outputVolume 1.0.
    /// Deliberately gentle: the headroom measured in the field
    /// is thin (2.3× → softLimited 3.7%, 2.5× → 4.8%, 3.0× →
    /// 14.3% with audible distortion), so the linkage adds a
    /// nudge on top of the owner's slider, never a leap, and
    /// the caller clamps the product to the 3.0 ceiling.
    private static func volumeLinkFactor(_ outputVolume: Double) -> Double {
        let t = min(1.0, max(0.0, (outputVolume - 0.5) / 0.5))
        return 1.0 + 0.3 * t
    }

    func stopPlayback() {
        player?.stop()
        player = nil
        playing = nil
        restoreSessionAfterAudiblePlayback()
    }

    /// After an audible line ends, put the shared session back to
    /// the waiting category (.playback / .default /
    /// [.mixWithOthers], no .duckOthers). The keep-alive loop is
    /// still "playing" at that point, and leaving the ducking
    /// category in place would keep other apps' audio ducked for as
    /// long as auto-receive stays on. Only needed while the
    /// keep-alive holds the session; with no keep-alive there is
    /// nothing playing to sustain a duck.
    private func restoreSessionAfterAudiblePlayback() {
        #if os(iOS)
        guard audibleDuckApplied else { return }
        audibleDuckApplied = false
        guard keepAlivePlayer != nil else { return }
        do {
            let session = AVAudioSession.sharedInstance()
            try applyWaitingCategory(to: session)
            try session.setActive(true)
        } catch {
            // measure4a: this restore is a keep-alive reactivation
            // path too; log the full NSError instead of staying
            // silent, like every other setActive failure point.
            logQueueEvent("KA", "再生後のセッション復旧失敗 (\(Self.describeError(error)))")
            // Best effort: the next keep-alive restart reapplies the
            // plain category anyway.
        }
        #endif
    }

    func clearCandidate() {
        guard let candidate else { return }
        if playing == candidate.url { stopPlayback() }
        try? FileManager.default.removeItem(at: candidate.url)
        self.candidate = nil
    }

    private func reloadReferences() {
        do { references = try library.list() }
        catch { alert = AlertMessage(text: error.localizedDescription) }
    }

    private func makeRequest(text: String, style: String, seed: String, reference: IrodoriV5Reference?) throws -> IrodoriV5Request {
        guard let value = UInt32(seed.trimmingCharacters(in: .whitespacesAndNewlines)) else {
            throw IrodoriV5Error.input("seed は0〜4294967295の整数で指定してください。")
        }
        return IrodoriV5Request(text: text, style: style, seed: value, referenceURL: reference.map { library.url(for: $0) })
    }

    private func saveClip(_ result: IrodoriV5Result, style: String, previous: URL?) async throws -> Clip {
        let folder = clipDirectory
        let url = try await Task.detached(priority: .userInitiated) {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let new = folder.appendingPathComponent("Irodori-\(result.seed)-\(UUID().uuidString.prefix(6)).wav")
            try result.writeWAV(to: new)
            return new
        }.value
        if let previous {
            if playing == previous { stopPlayback() }
            try? FileManager.default.removeItem(at: previous)
        }
        return Clip(result: result, url: url, style: style)
    }

    @discardableResult
    private func run(_ activity: String, _ action: @escaping @MainActor () async throws -> Void) -> Task<Void, Never>? {
        guard !busy else { return nil }
        self.activity = activity
        status = nil
        stopPlayback()
        return Task {
            defer {
                self.activity = nil
                self.refreshModels()
            }
            do { try await action() }
            catch { self.alert = AlertMessage(text: error.localizedDescription) }
        }
    }

    // MARK: - Voice queue event log (on-device diagnostics)

    /// Timestamped event log for the auto-receive path, persisted on
    /// the device so it survives the app being killed: lifecycle
    /// transitions, keep-alive start/stop/interruption/recovery,
    /// WebSocket state, queue fetches, synthesis and playback. A
    /// suspended or killed app cannot log its own suspension, so the
    /// evidence is the gap: the last entry before a long silence, and
    /// whether the next entry is a resume or a fresh app launch.
    private static let queueEventLogKey = "voiceQueueEventLogV1"
    private static let queueEventLogLimit = 400

    private static let queueEventTimestamp: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "MM-dd HH:mm:ss.SSS"
        return formatter
    }()

    func logQueueEvent(_ category: String, _ message: String) {
        let now = Date()
        let bootShort = String(bootID.uuidString.prefix(8))
        let line = "\(Self.queueEventTimestamp.string(from: now)) [\(category)] [boot=\(bootShort)] \(message)"
        var lines = UserDefaults.standard.stringArray(forKey: Self.queueEventLogKey) ?? []
        lines.append(line)
        if lines.count > Self.queueEventLogLimit {
            lines.removeFirst(lines.count - Self.queueEventLogLimit)
        }
        UserDefaults.standard.set(lines, forKey: Self.queueEventLogKey)
        queueEventLogText = lines.joined(separator: "\n")
        appendDiagJSONL(category: category, message: message, at: now)
    }

    // MARK: JSONL diagnostic log (Documents, file-sharing enabled)
    //
    // The same events as the on-screen log, one JSON object per line,
    // appended and flushed line by line so the record survives right
    // up to a Jetsam kill. The file lives in Documents and the app has
    // UIFileSharingEnabled, so it can be pulled over USB after a
    // measurement run without opening the app first.
    private var diagLogURL: URL { documents.appendingPathComponent("irodori-diag-log.jsonl") }
    private static let diagLogLimitBytes: UInt64 = 5 * 1024 * 1024

    private func appendDiagJSONL(category: String, message: String, at date: Date) {
        let record: [String: Any] = [
            "ts": Self.diagLogTimestamp.string(from: date),
            "utc_ms": Int(date.timeIntervalSince1970 * 1000),
            "uptime_s": ProcessInfo.processInfo.systemUptime,
            "boot_id": bootID.uuidString,
            "pid": Int(bootPID),
            "cat": category,
            "msg": message,
        ]
        guard var lineData = try? JSONSerialization.data(withJSONObject: record, options: [.sortedKeys]) else { return }
        lineData.append(0x0A)
        let manager = FileManager.default
        // Rotate at 5 MB: keep one previous generation.
        if let size = (try? manager.attributesOfItem(atPath: diagLogURL.path))?[.size] as? UInt64,
           size > Self.diagLogLimitBytes {
            let rotated = documents.appendingPathComponent("irodori-diag-log.1.jsonl")
            try? manager.removeItem(at: rotated)
            try? manager.moveItem(at: diagLogURL, to: rotated)
        }
        if let handle = try? FileHandle(forWritingTo: diagLogURL) {
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: lineData)
            try? handle.synchronize()
        } else {
            try? lineData.write(to: diagLogURL, options: .atomic)
        }
    }

    private static let diagLogTimestamp: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()

    static func formatMB(_ bytes: UInt64?) -> String {
        guard let bytes else { return "?" }
        return String(format: "%.0fMB", Double(bytes) / 1_048_576)
    }

    /// Full NSError chain for a synthesis/playback failure: domain,
    /// code and description, plus underlying errors. In the
    /// background, CoreML/Metal failures surface as errors (e.g.
    /// MTLCommandBufferErrorNotPermitted), not as slow synthesis, so
    /// the localized description alone is not enough to identify them.
    static func describeError(_ error: Error) -> String {
        var parts: [String] = []
        var current: NSError? = error as NSError
        var depth = 0
        while let ns = current, depth < 4 {
            parts.append("[\(ns.domain) code=\(ns.code)] \(ns.localizedDescription)")
            current = ns.userInfo[NSUnderlyingErrorKey] as? NSError
            depth += 1
        }
        return parts.joined(separator: " <- ")
    }

    // MARK: Heartbeat (liveness proof while in the background)
    //
    // Every 20 seconds while auto-receive is on. A suspended app
    // cannot log its own suspension and a killed app cannot log its
    // death, so the heartbeat's last timestamp is how the moment the
    // app stopped gets bracketed after the fact.
    private func startHeartbeat() {
        heartbeatTask?.cancel()
        heartbeatTask = Task { [weak self] in
            while !Task.isCancelled {
                await self?.logHeartbeat()
                try? await Task.sleep(for: .seconds(20))
            }
        }
    }

    private func stopHeartbeat() {
        heartbeatTask?.cancel()
        heartbeatTask = nil
    }

    private func logHeartbeat() {
        #if os(iOS)
        let remaining = UIApplication.shared.backgroundTimeRemaining
        let remainingText = remaining > 1e8 ? "inf" : String(format: "%.0fs", remaining)
        let available = os_proc_available_memory()
        #else
        let remainingText = "n/a"
        let available = 0
        #endif
        let kaPlaying: Bool = {
            #if os(iOS)
            return keepAlivePlayer?.isPlaying ?? false
            #else
            return false
            #endif
        }()
        let wsState = queueWSLive ? "live" : (wsTask != nil ? "connecting" : "down")
        let pongText = wsPongAgeSeconds.map { " pongAge=\(Int($0))s" } ?? ""
        logQueueEvent("HB", "state=\(queueForeground ? "fg" : "bg") bgRemaining=\(remainingText) "
            + "footprint=\(Self.formatMB(IrodoriV5Memory.current())) avail=\(available > 0 ? Self.formatMB(UInt64(available)) : "?") "
            + "ka=\(kaPlaying) ws=\(wsState)\(pongText)")
        runQueueWatchdog()
    }

    func clearQueueEventLog() {
        UserDefaults.standard.removeObject(forKey: Self.queueEventLogKey)
        queueEventLogText = ""
        // Also restart the JSONL file so a measurement run starts clean.
        try? FileManager.default.removeItem(at: diagLogURL)
        try? FileManager.default.removeItem(at: documents.appendingPathComponent("irodori-diag-log.1.jsonl"))
        logQueueEvent("LOG", "ログをクリア")
    }

    private func restoreQueueEventLog() {
        let lines = UserDefaults.standard.stringArray(forKey: Self.queueEventLogKey) ?? []
        queueEventLogText = lines.joined(separator: "\n")
    }

    // MARK: - Voice queue (auto receive)

    func saveQueueSettings() {
        UserDefaults.standard.set(queueEnabled, forKey: "voiceQueueEnabled")
        UserDefaults.standard.set(queueURLString, forKey: "voiceQueueURL")
        persistQueueGains()
        VoiceQueueKeychain.save(queueToken)
        updateQueuePolling()
    }

    /// Persist only the two volume multipliers (measure4e). The
    /// sliders call this on every change; unlike saveQueueSettings
    /// it must not reach updateQueuePolling — restarting the
    /// receive machinery per slider tick would spam the event log
    /// and drop the WebSocket for nothing.
    func saveQueueGainSettings() {
        persistQueueGains()
    }

    /// The single write path for the two gain values
    /// (measure4f). Both save entry points funnel through here,
    /// and whenever a value actually changes against the last
    /// persisted one, the change is written to the diagnostic
    /// log as [GAINSET] (e.g. "[GAINSET] otherAudio 2.5->2.3")
    /// before the new value is stored — so a future field
    /// session can always answer when a slider moved and from
    /// what to what, instead of inferring it from the [GAIN]
    /// lines of later plays as the measure4e session forced.
    private func persistQueueGains() {
        let normal = min(3.0, max(0.5, queueGainNormal))
        let other = min(3.0, max(0.5, queueGainOtherAudio))
        if let old = persistedGainNormal, abs(old - normal) > 0.0001 {
            logQueueEvent("GAINSET", "normal \(String(format: "%.1f", old))->\(String(format: "%.1f", normal))")
        }
        if let old = persistedGainOtherAudio, abs(old - other) > 0.0001 {
            logQueueEvent("GAINSET", "otherAudio \(String(format: "%.1f", old))->\(String(format: "%.1f", other))")
        }
        persistedGainNormal = normal
        persistedGainOtherAudio = other
        UserDefaults.standard.set(normal, forKey: "voiceQueueGainNormal")
        UserDefaults.standard.set(other, forKey: "voiceQueueGainOtherAudio")
    }

    /// Ask for local-notification permission from the auto-receive
    /// tab (measure4b). The only notification the app sends is the
    /// keep-alive recovery fallback: when every reactivation retry
    /// after an interruption has failed, a local notification tells
    /// the owner that background reception stopped, instead of the
    /// app staying silently suspended until it is next opened.
    func requestQueueNotificationPermission() {
        #if os(iOS)
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { [weak self] granted, error in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if let error {
                    self.logQueueEvent("KA", "通知許可リクエスト失敗 (\(Self.describeError(error)))")
                    self.queueStatus = "通知の許可に失敗しました（\(error.localizedDescription)）"
                } else {
                    self.logQueueEvent("KA", "通知許可リクエスト結果 granted=\(granted)")
                    self.queueStatus = granted
                        ? "通知を許可しました。復帰に失敗したときは通知で知らせます。"
                        : "通知は許可されませんでした。復帰に失敗しても通知は出ません。"
                }
            }
        }
        #endif
    }

    func setQueueForeground(_ active: Bool) {
        if queueForeground != active {
            logQueueEvent("LIFE", active ? "フォアグラウンドへ" : "バックグラウンドへ")
        }
        queueForeground = active
        applyQueueIdleTimer()
        #if os(iOS)
        if active { endRecoveryBackgroundTask(reason: "前面復帰") }
        #endif
        // measure4g: a foreground return is the owner's "it stopped,
        // let me open it" moment, so make the recovery deterministic
        // instead of leaving it to the next poll tick — which is up
        // to 60 s away while the WS flag claims live, and the flag
        // itself may be a leftover from before the suspension.
        // Restart the keep-alive if it stopped, force the socket
        // healthy (reconnect at once when it is down or its pong
        // went silent across the suspension), and fetch immediately
        // so lines posted while the app was frozen are picked up
        // now rather than on the next cycle.
        if active, queueEnabled {
            #if os(iOS)
            ensureQueueKeepAlive()
            #endif
            if wsTask == nil || wsLooksStale {
                restartQueueWebSocketNow(reason: wsTask == nil ? "前面復帰 (WSなし)" : "前面復帰 (pong途絶)")
            } else {
                Task { [weak self] in _ = await self?.pollQueueOnce(route: "fg") }
            }
        }
    }

    /// While auto-receive is on and the app is in front, keep the screen
    /// awake: this app is used as a desk-side speaker, and an auto-locked
    /// screen would silently stop the polling.
    private func applyQueueIdleTimer() {
        #if os(iOS)
        UIApplication.shared.isIdleTimerDisabled = queueEnabled && queueForeground
        #endif
    }

    #if os(iOS)
    /// While auto-receive is on, a looping silent player keeps the audio
    /// session active (the app declares the `audio` background mode), so
    /// iOS does not suspend the app when the owner switches to another
    /// app and the queue polling below can keep running in the
    /// background. The keep-alive runs only while auto-receive is on and
    /// stops the moment it is turned off.
    /// Starts the keep-alive loop under the waiting category.
    /// Returns true when a player is playing afterwards; the
    /// interruption-recovery retry below depends on this to decide
    /// whether to keep trying.
    ///
    /// With `regeneratePlayer` (the recovery path, measure4b) any
    /// existing player is discarded and a fresh one is created
    /// even if the old one still claims to be playing: an
    /// interruption that ran the microphone can leave the player
    /// bound to a stale route/format, so a session that reactivates
    /// is not proof that sound would actually come out. Whether
    /// playback really started is verified (play() result and
    /// isPlaying) and logged either way.
    @discardableResult
    private func startQueueKeepAlive(regeneratePlayer: Bool = false) -> Bool {
        observeAudioInterruption()
        observeAudioRouteChange()
        observeMediaServicesReset()
        if let existing = keepAlivePlayer {
            if existing.isPlaying, !regeneratePlayer { return true }
            existing.stop()
            keepAlivePlayer = nil
        }
        do {
            let session = AVAudioSession.sharedInstance()
            try applyWaitingCategory(to: session)
            try session.setActive(true)
            let silent = try AVAudioPlayer(data: Self.silentWAVData)
            silent.numberOfLoops = -1
            guard silent.play(), silent.isPlaying else {
                logQueueEvent("KA", "キープアライブ開始失敗 (play() が false)")
                return false
            }
            keepAlivePlayer = silent
            logQueueEvent("KA", "キープアライブ開始\(regeneratePlayer ? " (プレイヤー再生成)" : "") (\(Self.audioSessionSummary()))")
            return true
        } catch {
            // measure4a: log the full NSError chain (domain / code /
            // description), not just the localized description — the
            // code of a failed setActive (e.g. cannotStartPlaying vs
            // insufficientPriority) decides which recovery strategy
            // can work at all, and "Session activation failed" alone
            // does not distinguish them.
            logQueueEvent("KA", "キープアライブ開始失敗 (\(Self.describeError(error))) (\(Self.sessionProbe()))")
            // Best effort: without the keep-alive the app still polls
            // whenever it is in the foreground.
            return false
        }
    }

    private func stopQueueKeepAlive() {
        keepAliveRecoveryTask?.cancel()
        keepAliveRecoveryTask = nil
        endRecoveryBackgroundTask(reason: "自動受信OFF")
        if keepAlivePlayer != nil { logQueueEvent("KA", "キープアライブ停止") }
        keepAlivePlayer?.stop()
        keepAlivePlayer = nil
    }

    /// Take the background-task assertion that keeps the process
    /// runnable while an interruption recovery is in flight
    /// (measure4b). It is taken when the interruption begins — by
    /// the time it ends it can already be too late to ask — and
    /// ended by endRecoveryBackgroundTask on success, give-up,
    /// foreground return or auto-receive off. The expiration
    /// handler ends the task immediately (endBackgroundTask is
    /// thread-safe and must not wait for the main actor) and
    /// clears the stored ID if it still refers to this task.
    private func beginRecoveryBackgroundTask() {
        guard recoveryBgTaskID == .invalid else { return }
        var taskID: UIBackgroundTaskIdentifier = .invalid
        taskID = UIApplication.shared.beginBackgroundTask(withName: "IrodoriKeepAliveRecovery") { [weak self] in
            UIApplication.shared.endBackgroundTask(taskID)
            Task { @MainActor [weak self] in
                guard let self, self.recoveryBgTaskID == taskID else { return }
                self.recoveryBgTaskID = .invalid
                self.logQueueEvent("KA", "復帰用バックグラウンドタスク期限切れ (expirationで終了)")
            }
        }
        recoveryBgTaskID = taskID
        if taskID == .invalid {
            logQueueEvent("KA", "復帰用バックグラウンドタスク取得失敗 (invalid) (\(Self.sessionProbe()))")
        } else {
            logQueueEvent("KA", "復帰用バックグラウンドタスク取得 (\(Self.sessionProbe()))")
        }
    }

    private func endRecoveryBackgroundTask(reason: String) {
        guard recoveryBgTaskID != .invalid else { return }
        let taskID = recoveryBgTaskID
        recoveryBgTaskID = .invalid
        UIApplication.shared.endBackgroundTask(taskID)
        logQueueEvent("KA", "復帰用バックグラウンドタスク終了 (\(reason))")
    }

    /// One recovery attempt through an explicit re-application of
    /// the waiting category followed by setActive (measure4b). Used
    /// exactly once per recovery, when the plain retries have not
    /// got through for several seconds: if the session's category
    /// state was left inconsistent by the interruption, this is
    /// the attempt that rewrites it. Returns true when the session
    /// activated; the caller then rebuilds the player through
    /// startQueueKeepAlive.
    private func reactivateSessionWithCategoryReset() -> Bool {
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
            logQueueEvent("SESS", "待機カテゴリ再設定 (\(Self.audioSessionSummary()))")
            try session.setActive(true)
            logQueueEvent("KA", "カテゴリ再設定後の setActive 成功 (\(Self.audioSessionSummary()))")
            return true
        } catch {
            logQueueEvent("KA", "カテゴリ再設定または setActive 失敗 (\(Self.describeError(error))) (\(Self.sessionProbe()))")
            return false
        }
    }

    /// Fallback when every recovery retry failed (measure4b): the
    /// app is about to be suspended with background reception
    /// stopped, so tell the owner with a local notification rather
    /// than leaving the stop silent until the app is next opened.
    /// Tapping the notification brings the app to the foreground,
    /// where the keep-alive restarts through the normal path.
    /// Permission is requested from the auto-receive tab
    /// (requestQueueNotificationPermission); without it this only
    /// logs.
    private func notifyKeepAliveRecoveryFailed() {
        let center = UNUserNotificationCenter.current()
        center.getNotificationSettings { [weak self] settings in
            guard settings.authorizationStatus == .authorized
                    || settings.authorizationStatus == .provisional else {
                Task { @MainActor [weak self] in
                    self?.logQueueEvent("KA", "復帰失敗の通知を出せなかった (許可状態=\(settings.authorizationStatus.rawValue))")
                }
                return
            }
            let content = UNMutableNotificationContent()
            content.title = "裏受信が停止しました"
            content.body = "タップで再開してください。音声の割り込みから復帰できませんでした。"
            content.sound = .default
            let request = UNNotificationRequest(
                identifier: "keepAliveRecoveryFailed-\(UUID().uuidString)",
                content: content, trigger: nil)
            center.add(request) { error in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    if let error {
                        self.logQueueEvent("KA", "復帰失敗の通知に失敗 (\(Self.describeError(error)))")
                    } else {
                        self.logQueueEvent("KA", "復帰失敗をローカル通知で知らせた")
                    }
                }
            }
        }
    }

    /// Restart the keep-alive after an interruption (measure4b
    /// shape, following the measure4a measurement).
    ///
    /// What measure4a established on device: after another app's
    /// audio interruption ended (shouldResume=true), every plain
    /// setActive retry failed with the same NSError,
    /// 560557684 = cannotInterruptOthers ("!int"), for as long as
    /// the retries ran on schedule; the app then suspended during
    /// the long final sleep of the old backoff ladder and stayed
    /// silent until a foreground return. So this version:
    ///
    /// - relies on the category split (waiting = .playback /
    ///   .default / [.mixWithOthers]) as the primary fix — the
    ///   !int branch of the consultation's decision table;
    /// - retries densely (every 0.4 s, timer-based, for up to
    ///   ~25 s) instead of the sparse 0/0.2/0.5/1/2/5 s ladder,
    ///   whose long sleeps gave the process time to be frozen
    ///   mid-recovery;
    /// - runs under the background-task assertion taken when the
    ///   interruption began (beginRecoveryBackgroundTask), so the
    ///   retries have execution time instead of depending on the
    ///   post-interruption grace period alone;
    /// - re-applies the waiting category explicitly once, after
    ///   ~5 s of plain failures (reactivateSessionWithCategoryReset);
    /// - rebuilds the keep-alive player on every attempt
    ///   (startQueueKeepAlive(regeneratePlayer: true)) and only
    ///   counts an attempt as success when playback is verified;
    /// - if all attempts fail, posts the local-notification
    ///   fallback (notifyKeepAliveRecoveryFailed) before giving up.
    ///
    /// Measurement from measure4a is kept: every attempt records
    /// its planned versus actual offset (a frozen attempt fires
    /// late, after a foreground return — the gap exposes the
    /// freeze), the session probe (backgroundTimeRemaining /
    /// isOtherAudioPlaying), and every setActive failure keeps its
    /// full NSError chain via startQueueKeepAlive.
    private func recoverQueueKeepAliveWithRetry(reason: String) {
        guard queueEnabled else { return }
        keepAliveRecoveryTask?.cancel()
        beginRecoveryBackgroundTask()
        keepAliveRecoveryTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let startedAt = Date()
            let intervalSeconds = 0.4
            let maxSeconds = 25.0
            let categoryResetAfterSeconds = 5.0
            var attempt = 0
            var categoryResetDone = false
            while true {
                if Task.isCancelled { return }
                attempt += 1
                let actualOffset = Date().timeIntervalSince(startedAt)
                let plannedOffset = Double(attempt - 1) * intervalSeconds
                let timing = "予定=+\(String(format: "%.1f", plannedOffset))s 実行=+\(String(format: "%.1f", actualOffset))s \(Self.sessionProbe())"
                guard self.queueEnabled else {
                    self.logQueueEvent("KA", "キープアライブ再開リトライ中止 (自動受信OFF, 試行\(attempt), \(reason), \(timing))")
                    self.endRecoveryBackgroundTask(reason: "自動受信OFF")
                    return
                }
                let succeeded: Bool
                if !categoryResetDone, actualOffset >= categoryResetAfterSeconds {
                    categoryResetDone = true
                    succeeded = self.reactivateSessionWithCategoryReset()
                        && self.startQueueKeepAlive(regeneratePlayer: true)
                } else {
                    succeeded = self.startQueueKeepAlive(regeneratePlayer: true)
                }
                if succeeded {
                    self.logQueueEvent("KA", "キープアライブ再開リトライ成功 (試行\(attempt), \(reason), \(timing))")
                    self.endRecoveryBackgroundTask(reason: "復帰成功")
                    return
                }
                self.logQueueEvent("KA", "キープアライブ再開リトライ失敗 (試行\(attempt), \(reason), \(timing))")
                if Date().timeIntervalSince(startedAt) >= maxSeconds { break }
                try? await Task.sleep(for: .milliseconds(400))
            }
            self.logQueueEvent("KA", "キープアライブ再開リトライ打ち切り (全\(attempt)回失敗, \(reason), \(Self.sessionProbe()))")
            self.notifyKeepAliveRecoveryFailed()
            self.endRecoveryBackgroundTask(reason: "リトライ全滅")
        }
    }

    /// Probe values recorded with every keep-alive recovery attempt
    /// (measure4a): how much background execution time the system
    /// currently grants, and whether another app is playing audio
    /// right now. Together with the NSError code of a failed
    /// setActive, these decide which recovery strategy can work.
    private static func sessionProbe() -> String {
        let session = AVAudioSession.sharedInstance()
        let remaining = UIApplication.shared.backgroundTimeRemaining
        let remainingText = remaining > 1e8 ? "inf" : String(format: "%.1fs", remaining)
        return "bgRemaining=\(remainingText) otherAudio=\(session.isOtherAudioPlaying)"
    }

    /// Full dump of an interruption notification's userInfo, keys
    /// sorted so two dumps can be diffed at a glance (measure4a).
    private static func interruptionInfoDump(_ userInfo: [AnyHashable: Any]?) -> String {
        guard let userInfo, !userInfo.isEmpty else { return "(empty)" }
        return userInfo
            .sorted { String(describing: $0.key) < String(describing: $1.key) }
            .map { "\(String(describing: $0.key))=\(String(describing: $0.value))" }
            .joined(separator: " ")
    }

    /// The iOS 14.5+ interruption reason, named. Raw values:
    /// 0 = default, 1 = appWasSuspended, 2 = builtInMicMuted.
    /// "absent" when the system did not send one (measure4a).
    private static func interruptionReasonText(_ userInfo: [AnyHashable: Any]?) -> String {
        guard let raw = (userInfo?[AVAudioSessionInterruptionReasonKey] as? NSNumber)?.uintValue else { return "absent" }
        let name: String
        switch raw {
        case 0: name = "default"
        case 1: name = "appWasSuspended"
        case 2: name = "builtInMicMuted"
        default: name = "unknown"
        }
        return "\(raw)(\(name))"
    }

    /// Category options by name, with the raw value, so a log line
    /// shows the option set that was actually in force (measure4b:
    /// the category options are the variable under test, and the
    /// measure4a logs could not show them at all).
    private static func categoryOptionsText(_ options: AVAudioSession.CategoryOptions) -> String {
        var names: [String] = []
        if options.contains(.mixWithOthers) { names.append("mixWithOthers") }
        if options.contains(.duckOthers) { names.append("duckOthers") }
        if options.contains(.allowBluetooth) { names.append("allowBluetooth") }
        if options.contains(.defaultToSpeaker) { names.append("defaultToSpeaker") }
        if options.contains(.interruptSpokenAudioAndMixWithOthers) { names.append("interruptSpokenAudioAndMix") }
        if options.contains(.allowBluetoothA2DP) { names.append("allowBluetoothA2DP") }
        if options.contains(.allowAirPlay) { names.append("allowAirPlay") }
        if options.contains(.overrideMutedMicrophoneInterruption) { names.append("overrideMutedMic") }
        return "opts=\(options.rawValue)[\(names.joined(separator: ","))]"
    }

    /// Compact snapshot of the shared audio session, recorded at the
    /// moments that matter (keep-alive start, interruptions, route
    /// changes) so a log reader can see what the session looked like.
    private static func audioSessionSummary() -> String {
        let session = AVAudioSession.sharedInstance()
        let outputs = session.currentRoute.outputs.map { $0.portType.rawValue }.joined(separator: ",")
        return "cat=\(session.category.rawValue) mode=\(session.mode.rawValue) \(Self.categoryOptionsText(session.categoryOptions)) out=\(outputs) other=\(session.isOtherAudioPlaying)"
    }

    /// The waiting category (measure4b category split): .playback /
    /// .default / [.mixWithOthers]. This is the category in force
    /// whenever no audible line is playing — above all while the
    /// keep-alive loop holds the session in the background.
    ///
    /// Why: the measured failure of measure4a was setActive
    /// returning 560557684 (cannotInterruptOthers, "!int") on every
    /// retry after another app's audio interruption ended, with
    /// shouldResume=true. The pre-measure4b waiting category was
    /// .playback / .spokenAudio with NO options, so reactivating
    /// demanded interrupting whatever the system still treated as
    /// the current session holder. .mixWithOthers declares that
    /// this app mixes instead of interrupting, which is exactly
    /// what the silent keep-alive does. .default mode replaces
    /// .spokenAudio, whose voice-chat-like prioritisation is only
    /// wanted for the audible line itself.
    ///
    /// The applied values are read back from the session and
    /// logged whenever they actually change, so the log shows the
    /// category/options in force after every change point.
    private func applyWaitingCategory(to session: AVAudioSession) throws {
        let changed = session.category != .playback
            || session.mode != .default
            || session.categoryOptions != [.mixWithOthers]
        try session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
        if changed {
            logQueueEvent("SESS", "待機カテゴリ適用 (\(Self.audioSessionSummary()))")
        }
    }

    /// The audible category: .playback / .spokenAudio /
    /// [.duckOthers], applied only for the duration of an audible
    /// line (see play(_:)) so other apps are ducked under the
    /// spoken line and come back up afterwards. Kept separate from
    /// the waiting category since measure4b: leaving .duckOthers
    /// in force while waiting both kept other apps ducked and was
    /// part of the category shape whose reactivation failed with
    /// cannotInterruptOthers.
    private func applyAudibleCategory(to session: AVAudioSession) throws {
        try session.setCategory(.playback, mode: .spokenAudio, options: [.duckOthers])
        logQueueEvent("SESS", "可聴カテゴリ適用 (\(Self.audioSessionSummary()))")
    }

    /// The priority category: .playback / .spokenAudio / no
    /// options (measure4c). With neither .duckOthers nor
    /// .mixWithOthers declared, activating this session
    /// interrupts other apps' audio for the duration of the line
    /// and hands it back when the line ends. The owner accepted —
    /// in fact preferred — this over always mixing: the line only
    /// has to outrank other audio while it plays, it does not have
    /// to blend with it. Used as the first fallback shape when a
    /// ducking start is refused (see playQueueClip).
    private func applyPriorityCategory(to session: AVAudioSession) throws {
        try session.setCategory(.playback, mode: .spokenAudio, options: [])
        logQueueEvent("SESS", "優先カテゴリ適用 (\(Self.audioSessionSummary()))")
    }

    private func observeAudioRouteChange() {
        guard routeChangeObserver == nil else { return }
        routeChangeObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.routeChangeNotification,
            object: AVAudioSession.sharedInstance(),
            queue: .main
        ) { [weak self] note in
            let reason = (note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? NSNumber)?.uintValue ?? 0
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.logQueueEvent("SESS", "経路変更 (reason=\(reason)) (\(Self.audioSessionSummary()))")
                // A route change can pause the keep-alive player
                // (e.g. headphones unplugged); revive it right away.
                self.ensureQueueKeepAlive()
            }
        }
    }

    private func observeMediaServicesReset() {
        guard mediaResetObserver == nil else { return }
        mediaResetObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.mediaServicesWereResetNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.logQueueEvent("SESS", "メディアサービスのリセット通知")
                self.ensureQueueKeepAlive()
            }
        }
    }

    /// The system can pause the keep-alive player in ways whose
    /// recovery never reaches a still-running app (a route change, a
    /// media-services reset, an interruption whose "ended" was
    /// delivered while the app was momentarily not running). Nothing
    /// else re-checks the player after start, so a silently stopped
    /// loop would leave the app to be suspended at the next
    /// opportunity. The polling loop calls this every cycle and
    /// restarts the loop whenever it is no longer playing.
    private func ensureQueueKeepAlive() {
        guard queueEnabled else { return }
        // If an audible line finished on its own (e.g. a manual
        // preview), undo its ducking category here at the latest.
        if audibleDuckApplied, player?.isPlaying != true {
            restoreSessionAfterAudiblePlayback()
        }
        if let keepAlivePlayer, keepAlivePlayer.isPlaying { return }
        logQueueEvent("KA", "キープアライブ停止を検出、再開する")
        keepAlivePlayer?.stop()
        keepAlivePlayer = nil
        startQueueKeepAlive()
    }

    /// Another app's audio (a call, navigation, another player) can
    /// interrupt the audio session and silently stop the keep-alive,
    /// which would leave the app to be suspended in the background.
    /// When the interruption ends, restart the silent player with
    /// retries (recoverQueueKeepAliveWithRetry): a single immediate
    /// attempt is not enough, because the session activation can
    /// fail once right after the interruption and, with nothing
    /// playing, the app is suspended before any later check runs.
    /// The polling task itself is never cancelled by an interruption,
    /// so it resumes fetching as soon as the app runs again.
    private func observeAudioInterruption() {
        guard interruptionObserver == nil else { return }
        interruptionObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: AVAudioSession.sharedInstance(),
            queue: .main
        ) { [weak self] note in
            guard let number = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? NSNumber,
                  let type = AVAudioSession.InterruptionType(rawValue: number.uintValue) else { return }
            let optionsRaw = (note.userInfo?[AVAudioSessionInterruptionOptionKey] as? NSNumber)?.uintValue ?? 0
            // measure4a: keep the full userInfo, not just the parsed
            // fields — the recovery strategy branches on what the
            // system actually sent (shouldResume, and on iOS 14.5+
            // the interruption reason), and parsed-only logging has
            // hidden surprises before.
            let infoDump = Self.interruptionInfoDump(note.userInfo)
            let reasonText = Self.interruptionReasonText(note.userInfo)
            Task { @MainActor [weak self] in
                guard let self else { return }
                switch type {
                case .began:
                    // A new interruption supersedes any recovery
                    // still retrying from the previous one.
                    self.keepAliveRecoveryTask?.cancel()
                    self.keepAliveRecoveryTask = nil
                    self.logQueueEvent("SESS", "割り込み開始 userInfo[\(infoDump)] (\(Self.audioSessionSummary()))")
                    // Take the background-task assertion now, while
                    // the interruption is beginning (measure4b): the
                    // recovery retries after it ends need execution
                    // time, and once the app is idle in the
                    // background the assertion may no longer be
                    // granted in full.
                    if self.queueEnabled { self.beginRecoveryBackgroundTask() }
                case .ended:
                    let shouldResume = AVAudioSession.InterruptionOptions(rawValue: optionsRaw).contains(.shouldResume)
                    self.logQueueEvent("SESS", "割り込み終了 (shouldResume=\(shouldResume)) reason=\(reasonText) userInfo[\(infoDump)]")
                    guard self.queueEnabled else { return }
                    self.recoverQueueKeepAliveWithRetry(reason: "割り込み終了")
                    if !self.queueProcessing, self.player?.isPlaying != true {
                        self.queueStatus = "自動受信：音声の割り込みから復帰しました。"
                    }
                @unknown default:
                    break
                }
            }
        }
    }

    /// One second of "silent" audio as WAV data, looped by the
    /// keep-alive player. The samples are deliberately NOT digital
    /// silence: with an all-zero loop the system can treat the app
    /// as producing no audio at all, and the app is then suspended a
    /// few minutes after the last audible line even though the
    /// player still reports itself as playing — which is exactly the
    /// failure seen on device. The signal is a 10 Hz sine wave
    /// (amplitude 0.2): digitally non-zero, but below the audible
    /// range (20 Hz is the lower edge of hearing and can be felt
    /// through earphones, so 10 Hz is used) and far below what the
    /// iPhone speaker can reproduce, so it is not heard. A previous
    /// version used low-level white noise (peaks around -48 dBFS);
    /// its high-frequency content was audible as a hiss in a quiet
    /// room, so noise must not be used here. One second at 44.1 kHz
    /// holds exactly 10 cycles of 10 Hz, so the loop wraps with no
    /// seam.
    private static let silentWAVData: Data = {
        let sampleRate: UInt32 = 44100
        let samples = Int(sampleRate) // 1 second, mono, 16-bit PCM
        var bytes = [UInt8]()
        func text(_ s: String) { bytes.append(contentsOf: s.utf8) }
        func u32(_ v: UInt32) {
            bytes += [UInt8(v & 0xff), UInt8((v >> 8) & 0xff),
                      UInt8((v >> 16) & 0xff), UInt8((v >> 24) & 0xff)]
        }
        func u16(_ v: UInt16) { bytes += [UInt8(v & 0xff), UInt8((v >> 8) & 0xff)] }
        text("RIFF"); u32(UInt32(36 + samples * 2)); text("WAVE")
        text("fmt "); u32(16); u16(1); u16(1)
        u32(sampleRate); u32(sampleRate * 2); u16(2); u16(16)
        text("data"); u32(UInt32(samples * 2))
        // 10 Hz sine wave, amplitude 0.2 (Int16 peak 6553).
        let frequency = 10.0
        let amplitude = 0.2 * 32767.0
        for i in 0..<samples {
            let phase = 2.0 * Double.pi * frequency * Double(i) / Double(sampleRate)
            let value = Int16(amplitude * sin(phase))
            u16(UInt16(bitPattern: value))
        }
        return Data(bytes)
    }()
    #endif

    // MARK: Voice queue WebSocket (push transport, polling is the fallback)

    private func startQueueWebSocket() {
        stopQueueWebSocket()
        guard queueEnabled else { return }
        connectQueueWebSocket()
    }

    private func connectQueueWebSocket() {
        let client = VoiceQueueClient(queueURLString: queueURLString, token: queueToken)
        guard client.isConfigured, let request = client.makeWebSocketRequest() else { return }
        let task = URLSession.shared.webSocketTask(with: request)
        wsTask = task
        wsConnectedAt = Date()
        wsLastPongAt = nil
        logQueueEvent("WS", "接続開始")
        task.resume()
        // The Worker answers an application-level "ping" with "pong";
        // the first reply also proves the handshake really completed.
        task.send(.string("ping")) { _ in }
        wsReceiveTask = Task { [weak self] in
            await self?.runQueueWebSocketReceive(task)
        }
        wsPingTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(25))
                if Task.isCancelled { break }
                await self?.pingQueueWebSocket(task)
            }
        }
    }

    private func runQueueWebSocketReceive(_ task: URLSessionWebSocketTask) async {
        while !Task.isCancelled, wsTask === task {
            do {
                let message = try await task.receive()
                // measure4g: the Worker's application-level "pong"
                // is the only end-to-end liveness proof. Protocol
                // pings are answered by the server runtime itself
                // (the Durable Object hibernates between events), so
                // a socket can look alive at the protocol level
                // while no application message would ever get
                // through. A pong therefore only refreshes the
                // liveness timestamp — it is not a push and must not
                // trigger a fetch.
                if case .string(let text) = message, text == "pong" {
                    wsLastPongAt = Date()
                    if !queueWSLive {
                        queueWSLive = true
                        wsReconnectDelaySeconds = 1
                        logQueueEvent("WS", "接続がライブになった")
                    }
                    continue
                }
                if !queueWSLive {
                    queueWSLive = true
                    wsReconnectDelaySeconds = 1
                    logQueueEvent("WS", "接続がライブになった")
                } else {
                    logQueueEvent("WS", "プッシュ受信")
                }
                // Any push means new items are waiting. Fetch and process
                // through the normal path, which also resynchronises the
                // queue after a reconnect.
                Task { [weak self] in _ = await self?.pollQueueOnce(route: "ws") }
            } catch {
                queueWebSocketDisconnected(task, reason: "受信エラー: \(error.localizedDescription)")
                return
            }
        }
    }

    private func pingQueueWebSocket(_ task: URLSessionWebSocketTask) {
        guard wsTask === task else { return }
        // measure4g: alongside the protocol ping, send the
        // application-level "ping" whose "pong" reply (handled in
        // the receive loop) proves the whole path to the Durable
        // Object still works. Send errors are ignored here: a dead
        // socket is caught by the pong watchdog and by the receive
        // loop's error path.
        task.send(.string("ping")) { _ in }
        task.sendPing { [weak self] error in
            guard let error else { return }
            Task { @MainActor [weak self] in
                self?.queueWebSocketDisconnected(task, reason: "ping失敗: \(error.localizedDescription)")
            }
        }
    }

    private func queueWebSocketDisconnected(_ task: URLSessionWebSocketTask, reason: String? = nil) {
        guard wsTask === task else { return }
        wsTask = nil
        queueWSLive = false
        wsReceiveTask?.cancel()
        wsReceiveTask = nil
        wsPingTask?.cancel()
        wsPingTask = nil
        task.cancel(with: .goingAway, reason: nil)
        // Reconnect with exponential backoff (1s doubling, capped at
        // 30s). Until the socket is back, the polling loop below runs
        // at its normal burst/backoff rate as the fallback transport.
        guard queueEnabled, wsReconnectTask == nil else { return }
        let delay = wsReconnectDelaySeconds
        logQueueEvent("WS", "切断\(reason.map { " (\($0))" } ?? "")、\(Int(delay))秒後に再接続")
        wsReconnectDelaySeconds = min(wsReconnectDelaySeconds * 2, 30)
        wsReconnectTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled else { return }
            await self?.finishQueueWebSocketReconnect()
        }
    }

    private func finishQueueWebSocketReconnect() async {
        wsReconnectTask = nil
        guard queueEnabled else { return }
        logQueueEvent("WS", "再接続を試行")
        connectQueueWebSocket()
        _ = await pollQueueOnce()
    }

    /// Seconds without an application-level pong before the socket
    /// is treated as stale (measure4g). Pings go out every 25 s, so
    /// 75 s means three consecutive pongs missing — beyond that the
    /// "WebSocket接続中" label would be a leftover, not a fact.
    private static let wsPongStaleSeconds: TimeInterval = 75

    private var wsPongAgeSeconds: TimeInterval? {
        guard let reference = wsLastPongAt ?? wsConnectedAt else { return nil }
        return Date().timeIntervalSince(reference)
    }

    private var wsLooksStale: Bool {
        guard wsTask != nil, let age = wsPongAgeSeconds else { return false }
        return age > Self.wsPongStaleSeconds
    }

    /// Drop the current socket (if any) and connect again right
    /// away, skipping the backoff ladder (measure4g). Used when the
    /// socket is provably stale and when the app returns to the
    /// foreground: in both cases, waiting out a backoff — or
    /// trusting a "live" flag set before a suspension — only delays
    /// the resync the owner is waiting for. The cancelled socket's
    /// receive loop exits through its guard (wsTask no longer
    /// matches), so the normal disconnect path does not schedule a
    /// second reconnect on top of this one.
    private func restartQueueWebSocketNow(reason: String) {
        wsReconnectTask?.cancel()
        wsReconnectTask = nil
        if let task = wsTask {
            wsTask = nil
            queueWSLive = false
            wsReceiveTask?.cancel()
            wsReceiveTask = nil
            wsPingTask?.cancel()
            wsPingTask = nil
            task.cancel(with: .goingAway, reason: nil)
        }
        wsReconnectDelaySeconds = 1
        logQueueEvent("WS", "即時再接続 (\(reason))")
        connectQueueWebSocket()
        Task { [weak self] in _ = await self?.pollQueueOnce() }
    }

    /// Self-repair pass run from the heartbeat (measure4g). The
    /// heartbeat used to be observe-only: it logged ka=/ws= every
    /// 20 s while a stopped keep-alive or a lost WebSocket sat
    /// unrepaired until the next poll cycle — or, when the
    /// reconnect task itself had been lost (a connect attempt that
    /// returned without a socket and without scheduling anything),
    /// indefinitely. Repairs are logged as [WD] so the field log
    /// shows when the watchdog, not a push, brought reception back.
    private func runQueueWatchdog() {
        guard queueEnabled else { return }
        #if os(iOS)
        if keepAlivePlayer?.isPlaying != true, player?.isPlaying != true,
           Date().timeIntervalSince(lastWatchdogKARepairAt ?? .distantPast) > 60 {
            lastWatchdogKARepairAt = Date()
            logQueueEvent("WD", "キープアライブ停止を検出、再開する")
            ensureQueueKeepAlive()
        }
        #endif
        if wsTask == nil {
            if wsReconnectTask == nil {
                logQueueEvent("WD", "WebSocket不在かつ再接続予定なし、接続する")
                connectQueueWebSocket()
            }
        } else if wsLooksStale {
            let age = Int(wsPongAgeSeconds ?? 0)
            logQueueEvent("WD", "pong途絶 \(age)秒、staleとして強制再接続")
            restartQueueWebSocketNow(reason: "pong途絶 \(age)秒")
        }
    }

    private func stopQueueWebSocket() {
        wsReconnectTask?.cancel()
        wsReconnectTask = nil
        wsReceiveTask?.cancel()
        wsReceiveTask = nil
        wsPingTask?.cancel()
        wsPingTask = nil
        wsTask?.cancel(with: .normalClosure, reason: nil)
        wsTask = nil
        wsConnectedAt = nil
        wsLastPongAt = nil
        queueWSLive = false
        wsReconnectDelaySeconds = 1
    }

    private func updateQueuePolling() {
        queueTask?.cancel()
        queueTask = nil
        applyQueueIdleTimer()
        guard queueEnabled else {
            stopHeartbeat()
            stopQueueWebSocket()
            #if os(iOS)
            stopQueueKeepAlive()
            #endif
            return
        }
        #if os(iOS)
        startQueueKeepAlive()
        #endif
        startHeartbeat()
        logQueueEvent("QUEUE", "自動受信ON（ポーリング開始）")
        startQueueWebSocket()
        queueTask = Task { [weak self] in
            var emptyStreak = 0
            var burstUntil = ContinuousClock.now
            while !Task.isCancelled {
                let took = await self?.pollQueueOnce() ?? false
                #if os(iOS)
                await self?.ensureQueueKeepAlive()
                #endif
                if took {
                    emptyStreak = 0
                    // Burst mode: right after a line arrives, the
                    // conversation is likely to continue, so poll fast
                    // for 45 seconds to cut the wait for the next line.
                    // Each new line extends the window.
                    burstUntil = ContinuousClock.now + .seconds(45)
                } else {
                    emptyStreak += 1
                }
                // While the WebSocket is live it is the transport and
                // this loop is only a slow safety net. Otherwise, back
                // off while the queue stays empty so an idle app does
                // not poll at full rate.
                let wsLive = await self?.queueWSLive ?? false
                let interval: Duration
                if wsLive {
                    interval = .seconds(60)
                } else if ContinuousClock.now < burstUntil {
                    interval = .seconds(1.5)
                } else {
                    interval = emptyStreak >= 10 ? .seconds(15) : .seconds(3)
                }
                try? await Task.sleep(for: interval)
            }
        }
    }

    func testQueueConnection() {
        let client = VoiceQueueClient(queueURLString: queueURLString, token: queueToken)
        guard client.isConfigured else {
            queueStatus = "接続テスト：キューURLとトークンを設定してください。"
            return
        }
        Task {
            do {
                let items = try await client.fetchPending()
                queueStatus = "接続テスト：成功（未処理 \(items.count) 件）"
            } catch {
                queueStatus = "接続テスト：失敗（\(error.localizedDescription)）"
            }
        }
    }

    // Processed IDs and per-item attempt counts survive restarts, so a line
    // that was already played is never read twice, and a line that keeps
    // crashing synthesis cannot loop forever.
    private var processedQueueIDs: [String] {
        get { UserDefaults.standard.stringArray(forKey: "voiceQueueProcessedIDs") ?? [] }
        set { UserDefaults.standard.set(newValue, forKey: "voiceQueueProcessedIDs") }
    }

    private func queueAttempts(for id: String) -> Int {
        (UserDefaults.standard.dictionary(forKey: "voiceQueueAttempts") as? [String: Int])?[id] ?? 0
    }

    private func setQueueAttempts(_ value: Int, for id: String) {
        var attempts = (UserDefaults.standard.dictionary(forKey: "voiceQueueAttempts") as? [String: Int]) ?? [:]
        if value <= 0 { attempts.removeValue(forKey: id) } else { attempts[id] = value }
        UserDefaults.standard.set(attempts, forKey: "voiceQueueAttempts")
    }

    private func markQueueProcessed(_ id: String) {
        var ids = processedQueueIDs
        if !ids.contains(id) { ids.append(id) }
        processedQueueIDs = Array(ids.suffix(50))
        setQueueAttempts(0, for: id)
    }

    @discardableResult
    private func pollQueueOnce(route: String = "poll") async -> Bool {
        // No foreground requirement: while auto-receive is on, the silent
        // keep-alive player holds the audio background mode, so polling
        // and playback also continue behind other apps.
        guard !queueProcessing, ready, activity == nil,
              player?.isPlaying != true, selectedReference != nil else { return false }
        let client = VoiceQueueClient(queueURLString: queueURLString, token: queueToken)
        guard client.isConfigured else {
            queueStatus = "自動受信：キューURLとトークンを設定してください。"
            return false
        }
        do {
            let items = try await client.fetchPending()
            queueLastFetchAt = Date()
            if !items.isEmpty { logQueueEvent("QUEUE", "取得: 未処理 \(items.count) 件") }
            // Items this device already consumed can still be listed when an
            // earlier ack did not reach the server; ack them again (the ack
            // is idempotent) and never play them twice.
            var next: VoiceQueueClient.Item?
            for item in items {
                if processedQueueIDs.contains(item.id) {
                    try? await client.ack(id: item.id)
                } else if next == nil {
                    next = item
                }
            }
            guard let item = next else { return false }
            queueProcessing = true
            defer { queueProcessing = false }
            await processQueueItem(item, client: client, route: route)
            return true
        } catch {
            queueStatus = "自動受信：取得に失敗しました（\(error.localizedDescription)）"
            logQueueEvent("QUEUE", "取得失敗 (\(error.localizedDescription))")
            return false
        }
    }

    /// The Worker stamps each item with an ISO 8601 `created_at`; that is
    /// the moment the line was posted, the first of the four latency
    /// timestamps shown in the auto-receive status.
    private static func parseQueueTimestamp(_ string: String?) -> Date? {
        guard let string else { return nil }
        let withFraction = ISO8601DateFormatter()
        withFraction.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = withFraction.date(from: string) { return date }
        let plain = ISO8601DateFormatter()
        plain.formatOptions = [.withInternetDateTime]
        return plain.date(from: string)
    }

    /// Fallback when a queued line could not be played at all
    /// (measure4c): every start attempt failed, so the line stays
    /// un-acked on the server and the owner is told with a local
    /// notification instead of the failure staying silent until
    /// the app is next opened — the same fallback shape as the
    /// keep-alive recovery failure (notifyKeepAliveRecoveryFailed),
    /// extended to playback failures, which measure4b left with no
    /// retry and no notification. Permission is requested from the
    /// auto-receive tab (requestQueueNotificationPermission);
    /// without it this only logs.
    private func notifyQueuePlaybackFailed(id: String) {
        #if os(iOS)
        let center = UNUserNotificationCenter.current()
        center.getNotificationSettings { [weak self] settings in
            guard settings.authorizationStatus == .authorized
                    || settings.authorizationStatus == .provisional else {
                Task { @MainActor [weak self] in
                    self?.logQueueEvent("PLAY", "再生失敗の通知を出せなかった id=\(id) (許可状態=\(settings.authorizationStatus.rawValue))")
                }
                return
            }
            let content = UNMutableNotificationContent()
            content.title = "裏受信が停止しました"
            content.body = "タップで再開してください。届いた音声を再生できませんでした。"
            content.sound = .default
            let request = UNNotificationRequest(
                identifier: "queuePlaybackFailed-\(UUID().uuidString)",
                content: content, trigger: nil)
            center.add(request) { error in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    if let error {
                        self.logQueueEvent("PLAY", "再生失敗の通知に失敗 id=\(id) (\(Self.describeError(error)))")
                    } else {
                        self.logQueueEvent("PLAY", "再生失敗をローカル通知で知らせた id=\(id)")
                    }
                }
            }
        }
        #endif
    }

    private func processQueueItem(_ item: VoiceQueueClient.Item, client: VoiceQueueClient, route: String = "poll") async {
        logQueueEvent("QUEUE", "msg_received id=\(item.id) route=\(route) chars=\(item.text.count) state=\(queueForeground ? "fg" : "bg")")
        queueLastItemCreatedAt = Self.parseQueueTimestamp(item.created_at)
        let attempts = queueAttempts(for: item.id) + 1
        setQueueAttempts(attempts, for: item.id)
        if attempts > 3 {
            // The same line failed repeatedly (or crashed the app mid-way);
            // consume it without synthesizing so the queue can move on.
            markQueueProcessed(item.id)
            try? await client.ack(id: item.id)
            queueStatus = "自動受信：繰り返し失敗した文を破棄しました。"
            return
        }
        activity = "自動受信を合成中…"
        status = nil
        logQueueEvent("SYNTH", "synth_start id=\(item.id) chars=\(item.text.count) state=\(queueForeground ? "fg" : "bg")")
        do {
            let request = try makeRequest(text: item.text, style: item.style ?? style,
                                          seed: seed, reference: selectedReference)
            // Synthesis time is recorded on its own: in the background
            // iOS may deny GPU work to CoreML, which shows up here as a
            // synthesis that takes far longer than in the foreground —
            // or, more often, as an outright error (see synth_error).
            let synthStartedAt = Date()
            let result = try await engine.synthesize(request)
            let synthFinishedAt = Date()
            queueLastSynthAt = synthFinishedAt
            queueLastSynthSeconds = synthFinishedAt.timeIntervalSince(synthStartedAt)
            logQueueEvent("SYNTH", "synth_end id=\(item.id) \(String(format: "%.1f", synthFinishedAt.timeIntervalSince(synthStartedAt)))秒 "
                + "units=\(result.metrics.ditComputeUnits ?? "unknown") peak=\(Self.formatMB(result.metrics.memory.peakBytes))")
            let clip = try await saveClip(result, style: request.style, previous: currentClip?.url)
            currentClip = clip
            metrics = result.metrics
            history.record(rtf: result.metrics.rtf, total: result.metrics.totalRTF)
            activity = nil
            logQueueEvent("PLAY", "play_start id=\(item.id)")
            // measure4c: the ack now means "playback actually
            // started". measure4b acked before play_start, so the
            // server recorded the line as consumed even when the
            // audible setActive then failed with !int and nothing
            // was heard — a delivered-but-silent line was invisible
            // from the server side. Playback therefore goes first
            // (with the duck → priority → mix fallback inside
            // playQueueClip), and only a confirmed start is acked
            // and marked processed. A line whose playback fails in
            // every attempt is NOT acked: it stays on the server,
            // the failure is logged explicitly, the local
            // notification fallback fires, and the attempt counter
            // above discards it after repeated failures so it
            // cannot block the queue forever.
            let playStarted = await playQueueClip(clip.url)
            queueLastPlayAt = Date()
            if playStarted {
                markQueueProcessed(item.id)
                try? await client.ack(id: item.id)
                logQueueEvent("PLAY", "play_started id=\(item.id) ack送信（再生開始を確認）")
                queueStatus = "自動受信：読み上げ中…"
                for _ in 0..<1200 {
                    if player?.isPlaying != true { break }
                    try? await Task.sleep(for: .milliseconds(500))
                }
                restoreSessionAfterAudiblePlayback()
                if player?.isPlaying == true {
                    logQueueEvent("PLAY", "play_long id=\(item.id) 再生が10分を超えて継続中")
                } else {
                    logQueueEvent("PLAY", "play_end id=\(item.id)")
                }
                if queueStatus == "自動受信：読み上げ中…" { queueStatus = "自動受信：待機中" }
            } else {
                logQueueEvent("PLAY", "play_failed_all id=\(item.id) 再生が全試行で失敗、ack未送信（サーバーに残す）")
                notifyQueuePlaybackFailed(id: item.id)
                queueStatus = "自動受信：再生に失敗しました（\(attempts)/3）"
            }
        } catch {
            activity = nil
            logQueueEvent("SYNTH", "synth_error id=\(item.id) (\(attempts)回目) \(Self.describeError(error))")
            if attempts >= 3 {
                markQueueProcessed(item.id)
                try? await client.ack(id: item.id)
                queueStatus = "自動受信：合成できない文を破棄しました（\(error.localizedDescription)）"
            } else {
                // Leave the item queued; the next poll cycles retry it.
                queueStatus = "自動受信：合成に失敗、再試行します（\(attempts)/3）"
            }
        }
        refreshModels()
    }
}

/// Minimal client for the MuseKnock voice queue. The token is the Worker's
/// HOOK_TOKEN, entered once by the owner in the app's settings and kept in
/// the Keychain; it never appears in source.
struct VoiceQueueClient {
    struct Item: Decodable {
        let id: String
        let text: String
        let style: String?
        let created_at: String?
    }

    private struct ListResponse: Decodable { let items: [Item] }

    static let defaultURL = "https://museknock.santailingmu1.workers.dev/v1/voice/queue"

    let queueURLString: String
    let token: String

    var isConfigured: Bool {
        !token.isEmpty && URL(string: queueURLString) != nil
    }

    private func makeRequest(url: URL, method: String) -> URLRequest {
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.timeoutInterval = 15
        return request
    }

    /// Handshake request for the push channel, derived from the queue
    /// URL the same way the ack URL is: the sibling path `ws`, with the
    /// scheme upgraded to wss. The token travels in the Authorization
    /// header of the handshake, which the Worker verifies before the
    /// upgrade reaches the Durable Object.
    func makeWebSocketRequest() -> URLRequest? {
        guard isConfigured, let queueURL = URL(string: queueURLString) else { return nil }
        let wsBase = queueURL.deletingLastPathComponent().appendingPathComponent("ws")
        guard var components = URLComponents(url: wsBase, resolvingAgainstBaseURL: false) else { return nil }
        components.scheme = components.scheme == "http" ? "ws" : "wss"
        guard let url = components.url else { return nil }
        return makeRequest(url: url, method: "GET")
    }

    private func check(_ response: URLResponse) throws {
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            let code = (response as? HTTPURLResponse)?.statusCode ?? -1
            throw IrodoriV5Error.input("キューが HTTP \(code) を返しました。")
        }
    }

    func fetchPending() async throws -> [Item] {
        guard let url = URL(string: queueURLString) else {
            throw IrodoriV5Error.input("キューURLが不正です。")
        }
        let (data, response) = try await URLSession.shared.data(for: makeRequest(url: url, method: "GET"))
        try check(response)
        return try JSONDecoder().decode(ListResponse.self, from: data).items
    }

    func ack(id: String) async throws {
        guard let queueURL = URL(string: queueURLString) else {
            throw IrodoriV5Error.input("キューURLが不正です。")
        }
        let ackURL = queueURL.deletingLastPathComponent().appendingPathComponent("ack")
        var request = makeRequest(url: ackURL, method: "POST")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(["id": id])
        let (_, response) = try await URLSession.shared.data(for: request)
        try check(response)
    }
}

enum VoiceQueueKeychain {
    private static let service = "app.stackchan.pet.irodoriv5trial.voicequeue"
    private static let account = "hook-token"

    private static var baseQuery: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
    }

    static func load() -> String? {
        var query = baseQuery
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: AnyObject?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func save(_ value: String) {
        SecItemDelete(baseQuery as CFDictionary)
        guard !value.isEmpty, let data = value.data(using: .utf8) else { return }
        var query = baseQuery
        query[kSecValueData as String] = data
        query[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        SecItemAdd(query as CFDictionary, nil)
    }
}
