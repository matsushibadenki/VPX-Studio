# VPX Studio

Apple Silicon向けのリアルタイム・バーチャルプロダクション基盤です。

## スクリーンショット

![VPX Studioの日本語UI。Metalプレビュー、入力ソース、校正操作、診断Inspector](docs/images/studio-ja.jpg)

日本語UIでのデモシーン表示（実機入力なし）。

## 現在の実装

- MetalKitによる60fpsプレビュー土台
- デバイス／映像／Pose／レンズ／深度の共通データ契約
- 依存関係を検証するRealtime Frame Graph
- iPhone Capture Nodeを接続するためのアダプタ境界
- SwiftUIのスタジオ画面
- 日本語、English、简体中文を実行中に切り替えるローカライズカタログ
- システム設定、ライト、ダークを切り替える表示モード

## 起動

```sh
swift run VPXStudio
```

Xcodeで開発する場合は、`Package.swift`を開きます。ThreeXブリッジ込みのmacOSアプリを作成するには、[配布用ビルド手順](docs/PHASE1.md#threexのglb取り込み)を参照してください。

## 撮影からレビューまで

1. **BUILD** でローカルカメラまたはiPhoneを接続し、入力、シーン、品質、入力色を選びます。
2. **CALIBRATE** で選択したカメラの[校正プロファイル](docs/CHECKERBOARD-CALIBRATION.md)を読み込みます。追跡する場合はステージを固定します。
3. **REHEARSE** でキーとマットを調整します。画像素材の変更はPreviewで確認してからProgramへ送出します。
4. シールドで本番前チェックを確認し、**LIVE** または **RECORD** でProgramを監視します。モード選択だけでは配信・収録は始まりません。入力なしのデモ、ベンチマーク、推定校正は準備作業に使えます。
5. 収録メニューでカメラ単独または音声付き合成を選び、保存先を指定します。準備モードからの合成収録にはPreviewを使います。配信・収録中はモードが固定されます。各停止ボタンで終了してください。
6. 保存後は **REVIEW** から直近のTakeを開き、SHA-256の照合結果、映像、補助データを確認します。別のTakeも選択できます。

## 合成レイヤー

左の「画像素材」を開き、SVG／PNGテロップを最大4枚、JPEG／PNG背景を1枚登録します。背景はCGの背後に配置され、テロップはカメラとCGの合成結果に重なります。テロップの順序、位置、サイズ、各画像の表示・不透明度は右のパネルで調整できます。

Previewに調整結果が表示されたら「Programへ送出」を押します。LIVEでの配信にはProgramが使われ、Previewを編集中も送出は続きます。合成収録中は出力のレイヤーを固定し、使った画像と配置をTakeに保存します。

配布用ビルドはSVGヘルパーを同梱します。Xcodeまたは`swift run`でSVGを使う場合は、リポジトリのルートで一度ビルドしてください。PNGとJPEGは追加のビルドなしで使えます。

```sh
CARGO_TARGET_DIR="$PWD/.build/lumapaint-svg" cargo build --locked --release --manifest-path script/lumapaint-svg/Cargo.toml
```

## ライブ配信

MacにFFmpegをインストールしてください。Homebrewでは `brew install ffmpeg` で準備できます。

1. 上記の本番前チェックを済ませ、`LIVE` に切り替えます。
2. ツールバーのアンテナアイコンを開き、配信サービスのサーバーURL（例 `rtmps://host/application`）とストリームキーを別々に入力します。
3. 配信を開始し、初回はマイクへのアクセスを許可します。停止するときはツールバーの停止アイコンを押します。

Metalの合成結果をSDR 720p・30fpsのH.264と、Macの既定マイクから取得したAACモノラルで送ります。配信先が対応する場合はRTMPSを使ってください。`obs-studio` ディレクトリやOBS Studioのインストールは不要です。

## 表示言語の追加

`Sources/VPXStudio/Resources/LocalizationCatalog.json` の `languages` 配列に、
`id`、表示名、既存キーすべての翻訳を持つ言語オブジェクトを追加します。言語選択メニューはカタログを読み込むため、Swiftコードを変更せずに候補へ追加されます。

## 実装状況と操作

- 🟢 [Done] AVFoundationローカル入力とBGRA／8・10-bit YUVのMetal取込。
- 🟢 [Done] 限定glTFシーン、PBR・影、校正JSON、レンズ補正・breathing、独立マットとSDR合成、LIVE出力保護。
- 🟢 [Done] ボード対応点からの姿勢・残差計算、校正revision生成・保存、レンズ設定の適用範囲チェック。[入力形式と操作](docs/CHECKERBOARD-CALIBRATION.md)を参照。画像の自動検出は同梱のPythonツールで行います。実ボードでの精度認定はPendingです。
- 🟢 [Done] iPhone Capture NodeのAVCapture／ARKit排他取得、深度・confidence転送、認証付きUDP Pose／IMU、品質イベントと時刻の不確かさ管理。[Phase 2仕様・起動手順](docs/PHASE2.md)を参照。
- ⭕️ [Pending] 実iPhoneの署名・権限、LiDAR、Wi-Fi伝送・整列・長時間運用の受入検証。
- 🟢 [Done] ハッシュ付きTakeの収録、整合性検査、補助パス比較、再合成。
- 🔴 [Later] SDI/NDI、LED wall出力。

[Phase 1の操作・対応範囲](docs/PHASE1.md)と[詳細ロードマップ](docs/ROADMAP.md)を参照してください。`Examples/Phase1`にglTFと校正JSONのサンプルを用意しています。校正サンプルは推定値であり、実機測定値ではありません。
