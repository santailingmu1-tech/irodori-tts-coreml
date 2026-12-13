# TeteTalkRecorder（ててトーク録音）

AIアシスタントへの音声指示専用の録音アプリ。iPhoneショートカットでは実現できなかった
「無音で自動停止」「上限で自動停止」を持つ。

- 録音開始 → 話し声を検出した後、無音が約1.5秒（設定可）続くと自動停止
  （無音判定は開始直後に測る環境音基準の適応型＋ヒステリシス。声が5秒検出できない場合は送信せず破棄）
- 録音開始から20秒（設定可）で必ず自動停止
- 停止したら既存の「ててトーク」と同じ契約で自動送信
  （POST https://museknock.santailingmu1.workers.dev/v1/audio、
  Authorization: Bearer トークン、X-Audio-Recorded-At、本文=録音ファイル）
- トークンはアプリの設定タブで入力し、この端末のKeychainにだけ保存
- 送信失敗時はファイルを端末内に保持し、次回起動時に自動再送
- App Intents「録音開始」を提供（ショートカット／Siri／アクションボタンから開始可能）

配布は署名なしIPA＋SideStore／iloader（彩りと同じ方式）。
ビルドは GitHub Actions（.github/workflows/build-recorder-ipa.yml）、
成果物は Release `recorder-ipa-latest` に付く。
