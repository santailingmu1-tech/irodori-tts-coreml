import SwiftUI

struct ContentView: View {
    @StateObject private var engine = RecorderEngine.shared
    @StateObject private var uploader = Uploader.shared
    @StateObject private var settings = AppSettings.shared
    @State private var tokenInput: String = ""
    @State private var tokenSaved = false

    var body: some View {
        TabView {
            recorderTab
                .tabItem { Label("録音", systemImage: "mic.fill") }
            settingsTab
                .tabItem { Label("設定", systemImage: "gearshape.fill") }
        }
        .onAppear {
            tokenSaved = KeychainStore.loadToken() != nil
            Task { await uploader.retryPending() }
        }
    }

    // MARK: - Recorder tab

    private var recorderTab: some View {
        VStack(spacing: 28) {
            Spacer()

            Text(statusText)
                .font(.title3)
                .multilineTextAlignment(.center)
                .padding(.horizontal)

            if engine.isRecording {
                Text(String(format: "%.1f 秒", engine.elapsed))
                    .font(.system(.largeTitle, design: .monospaced))
                levelMeter
                Text(engine.voiceDetected ? "声を検出しました" : "声を待っています…")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }

            Button(action: { engine.toggle() }) {
                ZStack {
                    Circle()
                        .fill(engine.isRecording ? Color.red : Color.accentColor)
                        .frame(width: 120, height: 120)
                    Image(systemName: engine.isRecording ? "stop.fill" : "mic.fill")
                        .font(.system(size: 48))
                        .foregroundStyle(.white)
                }
            }
            .disabled(engine.state == .sending)

            if uploader.pendingCount > 0 {
                Button("未送信の録音 \(uploader.pendingCount) 件を再送") {
                    Task { await uploader.retryPending() }
                }
                .font(.footnote)
            }

            Spacer()
        }
        .padding()
    }

    private var levelMeter: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                RoundedRectangle(cornerRadius: 4)
                    .fill(Color.secondary.opacity(0.25))
                RoundedRectangle(cornerRadius: 4)
                    .fill(Color.green)
                    .frame(width: geo.size.width * levelFraction)
            }
        }
        .frame(height: 10)
        .padding(.horizontal, 32)
    }

    /// Map -60…0 dB onto 0…1 for display.
    private var levelFraction: CGFloat {
        let clamped = min(max(engine.levelDB, -60), 0)
        return CGFloat((clamped + 60) / 60)
    }

    private var statusText: String {
        switch engine.state {
        case .idle: return "ボタンを押すと録音開始。話し終わると自動で止まって送信します"
        case .recording: return "録音中…"
        case .sending: return "送信中…"
        case .done: return "送信しました"
        case .discarded(let message): return message
        case .error(let message): return message
        }
    }

    // MARK: - Settings tab

    private var settingsTab: some View {
        Form {
            Section(header: Text("送信トークン")) {
                SecureField("トークン（既存ショートカットと同じ値）", text: $tokenInput)
                Button(tokenSaved ? "保存済み（入力すると上書き）" : "保存") {
                    KeychainStore.saveToken(tokenInput)
                    tokenSaved = KeychainStore.loadToken() != nil
                    tokenInput = ""
                }
                if tokenSaved {
                    Text("トークンはこの端末のKeychainに保存されています")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
            Section(header: Text("自動停止")) {
                Stepper(value: $settings.silenceSeconds, in: 1.0...3.0, step: 0.25) {
                    Text("無音が \(settings.silenceSeconds, specifier: "%.2f") 秒続いたら停止")
                }
                Stepper(value: $settings.maxSeconds, in: 10...60, step: 5) {
                    Text("上限 \(Int(settings.maxSeconds)) 秒で必ず停止")
                }
                Text("声が5秒間検出できない場合は、送信せずに破棄します（誤って録音が始まった場合の対策）。")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            Section(header: Text("声の感度（上級）")) {
                Stepper(value: $settings.sensitivityDB, in: 7...15, step: 1) {
                    Text("環境音 +\(Int(settings.sensitivityDB)) dB")
                }
                Text("無音判定は、録音開始直後に測った環境音の大きさを基準に自動調整されます。この値は「環境音よりどれだけ大きい音を声とみなすか」です。うるさい環境で誤判定が多いときは上げる、静かな環境で小声を拾わないときは下げてください。")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            if let error = uploader.lastError {
                Section(header: Text("直近の送信状態")) {
                    Text(error).font(.footnote)
                }
            }
        }
    }
}
