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
                Stepper(value: $settings.silenceSeconds, in: 1.0...4.0, step: 0.5) {
                    Text("無音が \(settings.silenceSeconds, specifier: "%.1f") 秒続いたら停止")
                }
                Stepper(value: $settings.maxSeconds, in: 10...60, step: 5) {
                    Text("上限 \(Int(settings.maxSeconds)) 秒で必ず停止")
                }
                Stepper(value: $settings.noVoiceTimeoutSeconds, in: 0...20, step: 1) {
                    Text(settings.noVoiceTimeoutSeconds == 0
                         ? "声がない場合は上限まで録音"
                         : "声がなければ \(Int(settings.noVoiceTimeoutSeconds)) 秒で停止")
                }
            }
            Section(header: Text("無音判定の閾値（上級）")) {
                Stepper(value: $settings.thresholdDB, in: -55...-25, step: 1) {
                    Text("\(Int(settings.thresholdDB)) dB")
                }
                Text("これより大きい音を「声」とみなします。うるさい環境では上げる（-35など）、静かな環境では下げる（-45など）と誤判定が減ります。")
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
