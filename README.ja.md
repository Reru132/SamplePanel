# SamplePanel

[English](README.md)

SamplePanel は、音声サンプルや MIDI ファイルを探して試聴し、元のファイルを DAW にドラッグできる macOS のメニューバーアプリです。

## インストール

SamplePanel は **Apple シリコン Mac** の最新世代の macOS を対象とし、**macOS 27.0 以降**が必要です。Intel Mac とそれ以前の macOS には対応していません。

[ベータ2のリリース](https://github.com/Reru132/SamplePanel/releases/tag/v0.1.0-beta.2)から `SamplePanel-v0.1.0-beta.2-macos-arm64.zip` をダウンロードして展開し、`SamplePanel.app` を「アプリケーション」フォルダに移して Finder から開いてください。リリースには ZIP の SHA-256 チェックサムファイルも添付しています。変更点は [CHANGELOG](CHANGELOG.md) を参照してください。

アプリはアドホック署名済みですが、Developer ID 署名と Apple の公証はありません。初回起動時に Gatekeeper によってブロックされることがあります。開発元やアプリを確認できないためにブロックされ、配布元とファイルの完全性を信頼できる場合は、開こうとした後に **システム設定 → プライバシーとセキュリティ → セキュリティ → このまま開く** を選んでください。この項目は約1時間表示されます。求められたら認証し、開くことを確認してください。このアプリだけが例外になり、システム全体の設定は変わりません。管理対象の Mac などで項目が表示されない場合は、Gatekeeper を無効にしないでください。アプリの破損やマルウェアの警告は無視しないでください。詳しくは [Apple の案内](https://support.apple.com/ja-jp/102445)を参照してください。

## 使い方

1. メニューバーのアイコンから **Open SamplePanel** を選びます。**Locations** でフォルダを閲覧できます。フォルダを検索対象にするには、メニューバーから **Add Library Folder…** を選びます。
2. ファイル名で検索するか、`loop bpm:120-140`、`vocal key:Am -wet`、`type:midi` などのフィルタを使います。パネル表示中は `⌘F` で検索欄へ移動、`⌘K` で検索範囲を切り替え、編集中やポップオーバー表示中でなければ `Esc` でパネルを閉じます。
3. **Hover** または **Select** で試聴します。**Preview BPM Sync** は MIDI と条件を満たす音声の試聴テンポだけを変更します。ファイルを DAW にドラッグするときは、試聴テンポに関係なく元のファイルを渡します。

**4本指タップ**で開くには、**Settings… → General → Allowed Apps Only** で DAW を追加するか、**All Apps (Global)** を選びます。初期状態の許可リストは空です。**Settings… → General → Keyboard Shortcut Activation** ではシステム全体で使えるキーボードショートカットも設定できます。macOS の Carbon HotKeys を使い、SamplePanel 動作中は排他的に登録されます。アクセシビリティ権限は不要です。登録に成功した場合は同じキー組み合わせを使う他アプリより優先されるため、DAW と衝突しない組み合わせを選んでください。4本指タップは macOS の非公開 API を使用しているため、OS や機器によって動作しない場合があります。その場合もキーボードショートカットとメニューバーから開けます。

SamplePanel はベータ版です。BPM・キー・ルート音の推定が外れたり、結果が出なかったりすることがあります。MIDI 試聴はすべての機器の演奏を完全に再現するものではなく、ドラッグ＆ドロップもすべての DAW で検証したわけではありません。

検索キャッシュの形式が変わると、利用可能なライブラリから索引を再構築します。再索引・解析が終わるまでは検索や類似検索の結果が揃わないことがあります。ライブラリ登録、設定、Recently Used の履歴、元ファイルは保持します。

## ソースからのビルド

Xcode 27.2 以降のフルインストールと Swift 6.4 以降が必要です。リポジトリのルートで実行してください。

```sh
./scripts/build-app.sh release   # build/SamplePanel.app を作成
./scripts/test-isolated.sh      # Debug / Release のテスト
```

## 開発とライセンス

Reru が自身の音楽制作環境に合わせて個人で開発したツールです。Reru が設計方針の決定と実機での確認を担当し、実装は AI コーディングエージェントが行いました。

[MIT ライセンス](LICENSE) · [実装とアセットの来歴（英語）](docs/copyright-provenance.md)

[音楽解析 v6：PR #1 との比較・統合記録](docs/analysis-integration.md)

[試聴・実行環境・キャッシュ方針：PR #2–#5 の比較・統合記録](docs/preview-integration.md)
