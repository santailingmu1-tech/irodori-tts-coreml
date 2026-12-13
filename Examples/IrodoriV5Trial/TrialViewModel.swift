import IrodoriTTSV5
import AVFoundation
import Security
import SwiftUI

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
        queueToken = VoiceQueueKeychain.load() ?? ""
        restoreQueueEventLog()
        logQueueEvent("LIFE", "アプリ起動 boot_id=\(bootID.uuidString) pid=\(bootPID) build=measure4a")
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
        do {
            #if os(iOS)
            // Audible lines duck other apps' audio instead of
            // interrupting it: the other app (e.g. YouTube) keeps
            // playing at reduced volume under the spoken line and
            // comes back up when the line ends. Ducking applies to
            // audible playback only; the keep-alive further below
            // sets the plain category without options.
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playback, mode: .spokenAudio, options: [.duckOthers])
            try session.setActive(true)
            audibleDuckApplied = true
            #endif
            let audio = try AVAudioPlayer(contentsOf: url)
            guard audio.play() else { throw IrodoriV5Error.input("音声を再生できませんでした。") }
            player = audio
            playing = url
        } catch {
            // measure4a: the audible path's setCategory / setActive
            // failures land here; keep the full NSError in the event
            // log, not only the alert's localized text.
            logQueueEvent("PLAY", "再生開始失敗 (\(Self.describeError(error)))")
            alert = AlertMessage(text: error.localizedDescription)
        }
    }

    func stopPlayback() {
        player?.stop()
        player = nil
        playing = nil
        restoreSessionAfterAudiblePlayback()
    }

    /// After an audible line ends, put the shared session back to
    /// the plain category (no .duckOthers). The keep-alive loop is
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
            try session.setCategory(.playback, mode: .spokenAudio)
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
        logQueueEvent("HB", "state=\(queueForeground ? "fg" : "bg") bgRemaining=\(remainingText) "
            + "footprint=\(Self.formatMB(IrodoriV5Memory.current())) avail=\(available > 0 ? Self.formatMB(UInt64(available)) : "?") "
            + "ka=\(kaPlaying) ws=\(wsState)")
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
        VoiceQueueKeychain.save(queueToken)
        updateQueuePolling()
    }

    func setQueueForeground(_ active: Bool) {
        if queueForeground != active {
            logQueueEvent("LIFE", active ? "フォアグラウンドへ" : "バックグラウンドへ")
        }
        queueForeground = active
        applyQueueIdleTimer()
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
    /// Starts the keep-alive loop. Returns true when a player is
    /// playing afterwards; the interruption-recovery retry below
    /// depends on this to decide whether to keep trying.
    @discardableResult
    private func startQueueKeepAlive() -> Bool {
        observeAudioInterruption()
        observeAudioRouteChange()
        observeMediaServicesReset()
        if let existing = keepAlivePlayer {
            if existing.isPlaying { return true }
            existing.stop()
            keepAlivePlayer = nil
        }
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playback, mode: .spokenAudio)
            try session.setActive(true)
            let silent = try AVAudioPlayer(data: Self.silentWAVData)
            silent.numberOfLoops = -1
            guard silent.play() else {
                logQueueEvent("KA", "キープアライブ開始失敗 (play() が false)")
                return false
            }
            keepAlivePlayer = silent
            logQueueEvent("KA", "キープアライブ開始 (\(Self.audioSessionSummary()))")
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
        if keepAlivePlayer != nil { logQueueEvent("KA", "キープアライブ停止") }
        keepAlivePlayer?.stop()
        keepAlivePlayer = nil
    }

    /// Restart the keep-alive after an interruption, retrying with a
    /// short backoff until it is playing again.
    ///
    /// Measured on device (2026-12-13, twice): when another app's
    /// audio input ends its interruption, the first attempt to
    /// reactivate the session can fail ("Session activation
    /// failed") because the interrupting app still holds the
    /// session. The previous code tried exactly once, ~8 ms after
    /// the "ended" notification; with nothing playing, the app lost
    /// its audio background eligibility and iOS suspended it within
    /// seconds — and once suspended, no later check (the polling
    /// cycle's ensureQueueKeepAlive) ever runs to save it. So the
    /// retries have to finish inside this handler's own task, while
    /// the app still has its post-interruption grace period: try
    /// immediately, then after 0.2 / 0.5 / 1 / 2 / 5 s (about 9 s of
    /// persistence at most), stopping as soon as one attempt plays.
    /// Every attempt is logged under [KA] with its retry number so
    /// the next measurement run can verify the recovery from the
    /// log alone.
    ///
    /// measure4a adds measurement only (the retry shape is unchanged
    /// on purpose, to keep the reproduction comparable): every
    /// attempt records its planned offset versus its actual offset
    /// (a suspended app's attempts fire late, all at once, after a
    /// foreground return — the gap exposes the freeze) and the
    /// session probe (backgroundTimeRemaining / isOtherAudioPlaying).
    /// The "already playing" early return is logged for attempt 1
    /// too; measure3 could not tell it apart from "never ran".
    private func recoverQueueKeepAliveWithRetry(reason: String) {
        guard queueEnabled else { return }
        keepAliveRecoveryTask?.cancel()
        let delays: [Duration] = [.zero, .milliseconds(200), .milliseconds(500), .seconds(1), .seconds(2), .seconds(5)]
        let total = delays.count
        keepAliveRecoveryTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let startedAt = Date()
            var plannedOffset = 0.0
            for attempt in 1...total {
                let delay = delays[attempt - 1]
                if delay != .zero {
                    try? await Task.sleep(for: delay)
                }
                let delayComponents = delay.components
                plannedOffset += Double(delayComponents.seconds) + Double(delayComponents.attoseconds) / 1e18
                if Task.isCancelled { return }
                let actualOffset = Date().timeIntervalSince(startedAt)
                let timing = "予定=+\(String(format: "%.1f", plannedOffset))s 実行=+\(String(format: "%.1f", actualOffset))s \(Self.sessionProbe())"
                guard self.queueEnabled else {
                    self.logQueueEvent("KA", "キープアライブ再開リトライ中止 (自動受信OFF, 試行\(attempt)/\(total), \(reason), \(timing))")
                    return
                }
                if let player = self.keepAlivePlayer, player.isPlaying {
                    self.logQueueEvent("KA", "キープアライブ再開リトライ成功 (試行\(attempt)/\(total), \(reason), 再生中だったため再開不要, \(timing))")
                    return
                }
                self.keepAlivePlayer?.stop()
                self.keepAlivePlayer = nil
                if self.startQueueKeepAlive() {
                    self.logQueueEvent("KA", "キープアライブ再開リトライ成功 (試行\(attempt)/\(total), \(reason), \(timing))")
                    return
                }
                self.logQueueEvent("KA", "キープアライブ再開リトライ失敗 (試行\(attempt)/\(total), \(reason), \(timing))")
            }
            self.logQueueEvent("KA", "キープアライブ再開リトライ打ち切り (全\(total)回失敗, \(reason), \(Self.sessionProbe()))")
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

    /// Compact snapshot of the shared audio session, recorded at the
    /// moments that matter (keep-alive start, interruptions, route
    /// changes) so a log reader can see what the session looked like.
    private static func audioSessionSummary() -> String {
        let session = AVAudioSession.sharedInstance()
        let outputs = session.currentRoute.outputs.map { $0.portType.rawValue }.joined(separator: ",")
        return "cat=\(session.category.rawValue) mode=\(session.mode.rawValue) out=\(outputs) other=\(session.isOtherAudioPlaying)"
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
                _ = try await task.receive()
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

    private func stopQueueWebSocket() {
        wsReconnectTask?.cancel()
        wsReconnectTask = nil
        wsReceiveTask?.cancel()
        wsReceiveTask = nil
        wsPingTask?.cancel()
        wsPingTask = nil
        wsTask?.cancel(with: .normalClosure, reason: nil)
        wsTask = nil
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
            // Consume the line as playback starts (at-most-once): for spoken
            // chat replies, re-reading a stale line from the top after an
            // interruption is worse than skipping it — the text stays in the
            // chat. The processed-ID record above also blocks a re-read if
            // this ack does not reach the server.
            markQueueProcessed(item.id)
            try? await client.ack(id: item.id)
            logQueueEvent("PLAY", "play_start id=\(item.id)")
            play(clip.url)
            let playStarted = player?.isPlaying == true
            queueLastPlayAt = Date()
            queueStatus = "自動受信：読み上げ中…"
            for _ in 0..<1200 {
                if player?.isPlaying != true { break }
                try? await Task.sleep(for: .milliseconds(500))
            }
            restoreSessionAfterAudiblePlayback()
            if !playStarted {
                logQueueEvent("PLAY", "play_error id=\(item.id) 再生が開始されなかった (alert=\(alert?.text ?? "-"))")
            } else if player?.isPlaying == true {
                logQueueEvent("PLAY", "play_long id=\(item.id) 再生が10分を超えて継続中")
            } else {
                logQueueEvent("PLAY", "play_end id=\(item.id)")
            }
            if queueStatus == "自動受信：読み上げ中…" { queueStatus = "自動受信：待機中" }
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
