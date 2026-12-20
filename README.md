# AI Studio Multiple Builder

Google AI Studio を **最大4画面同時に展開** し、同一プロンプト・参照画像の一斉投入と生成画像の精査比較を **Android / Windows の両方** で行える Flutter アプリケーションです。

**WebView モード（AI Studio Web UI 最大4面）** と **有料 Gemini API モード（4並列直接生成）** をアプリ上部からワンタップで切り替えられ、どちらで生成した画像も共通のローカル画像ライブラリへ自動保存されます。

## 主な機能

- **2つの動作モード切替**
  - **AI Studio (WebView) モード**: `flutter_inappwebview`（Android WebView / Windows Edge WebView2）で独立した最大4つの AI Studio 画面を展開。Windows では **1アカウント共有** と **2アカウント同時ログイン**（別々の WebView2 プロファイルでセッション・Cookie 分離）を切り替え可能。
  - **有料 Gemini API モード**: `gemini-nano-banana-3`（Nano Banana 3）、`gemini-nano-banana-2.1`（Nano Banana 2.1）、`gemini-3-pro-image`（Nano Banana Pro）、`gemini-3.1-flash-image` 等の最新画像生成モデルへ同じプロンプト・参照画像（最大14枚）を最大4並列で同時リクエスト。
- **レスポンシブなマルチ画面レイアウト**
  - **Windows / タブレット**: 1画面 / 2画面（左右） / 4画面（2×2 グリッド）をリアルタイム切替。
  - **Android スマホ**: 裏側で最大4つの WebView を常駐させたまま切り替えられる「タブ表示」と「2×2 グリッド表示」を切替可能。
- **マスター入力バー（4画面同時ブロードキャスト）**
  - 送信対象画面（画面1〜4）を個別選択してプロンプトと複数参照画像を一斉投入。
  - WebView モードでは Trusted Types に抵触しない DOM イベント（`InputEvent` / `DataTransfer`）で注入。AI Studio の UI 変更時も設定画面の **DOM セレクタ JSON エディタ** からアプリ再ビルドなしで修正可能。
  - **送信前プロンプト自動最適化**: 設定画面または入力バーのトグルを有効にすると、送信前に Gemini API（既定: `gemini-2.5-flash`）でプロンプトを具体化・最適化してから WebView / API へ送信します。`{a|b}` のバリエーション構文は保持されます。
- **画像ライブラリ（SQLite + ローカル保存）**
  - WebView 側の `MutationObserver` 自動キャプチャ（および手動回収ボタン）と、API モードのレスポンス画像を同一生成バッチとして自動保存。
  - **4枚同時比較ビュー（同期ズーム＆同期パン）**: 1枚を拡大・移動すると他3枚も同じ座標で連動し、指先や文字の破綻を即座に比較可能。
  - **A/B 2枚比較 / 単体表示**、採用・却下・お気に入り・精査メモ、プロンプト検索、採用画像＋メタデータ JSON の一括エクスポートに対応。
  - Windows キーボードショートカット: `[1]`〜`[4]` 採用切替 / `[Z]` ズームリセット / `[S]` 同期ズーム切替。

## セットアップ & ビルド手順

### 前提環境
- Flutter SDK 3.47 以降 (stable / Dart `^3.13.0`)
- **Windows ビルド**: Visual Studio 2022 以降（C++ デスクトップ開発ワークロード）＋ WebView2 Runtime
- **Android ビルド**: Android Studio / Android SDK（JDK 17）

### 実行方法

```bash
flutter pub get

# Windows でデバッグ起動（毎回ビルド＋ホットリロード有効）
flutter run -d windows

# Android 実機/エミュレータで起動
flutter run -d android
```

### Windows 用 `.exe` のビルドと起動のみの手順

1. **`.exe` をビルドする（Release ビルド）**

   ```powershell
   flutter build windows --release
   ```

   ビルド完了後、`build\windows\x64\runner\Release\ai_studio_multiple_builder.exe` が生成されます。

2. **起動**

   ```powershell
   # PowerShell の場合
   .\build\windows\x64\runner\Release\ai_studio_multiple_builder.exe
   ```

   ```cmd
   :: コマンドプロンプトの場合
   build\windows\x64\runner\Release\ai_studio_multiple_builder.exe
   ```

   ※ エクスプローラーから `build\windows\x64\runner\Release\ai_studio_multiple_builder.exe` をダブルクリックして起動することもできます。
   ※ 別フォルダや他の PC へコピーする場合は、`ai_studio_multiple_builder.exe` 単体ではなく `build\windows\x64\runner\Release\` フォルダ内のファイル一式（各種 `.dll` および `data\` フォルダ）をまとめて配置してください。

### Android APK のビルド

```bash
flutter build apk --release
```

生成先: `build/app/outputs/flutter-apk/app-release.apk`

### テストと静的解析

```bash
flutter analyze
flutter test
```

## 注意事項

- **Windows 版の多重起動**: WebView2 のプロファイルと SQLite ライブラリを共有するため、同時に起動できるのは1インスタンスのみです。既に起動している場合は、既存のウィンドウを前面に表示します。
- **WebView モードの Google ログイン**: Google のセキュリティポリシーにより、環境によっては埋め込み WebView で `403: disallowed_useragent` が発生する場合があります。設定画面の **User-Agent プリセット**（Desktop Chrome / Android Chrome / カスタム）から調整してください。
- **有料 Gemini API モード**: Gemini API の画像生成モデルは有料ティア（従量課金）が必要です。設定画面に AI Studio で発行した API キーを登録し、「API 接続テスト」で疎通確認してから利用してください。