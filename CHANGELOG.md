# Changelog

## [v0.1.0-beta.2](https://github.com/Reru132/SamplePanel/releases/tag/v0.1.0-beta.2)

App version `0.1.0`, build `2`. Requires macOS 27.0 or later on Apple silicon, unchanged from beta.1.

- **MIDI audition:** Uses the macOS multi-channel DLS instrument for per-channel instruments, bank and program changes, percussion, and performance controls such as sustain and pitch bend. Seeking and looping restore relevant playback state. Some device-specific messages and the exact sound of a note already in progress cannot be reproduced.
- **Waveforms:** Scans the full decoded source, including all channels, so long files no longer miss peaks between sampled windows. The scan runs off the UI thread and can be cancelled when you move to another file. Very long compressed files take longer to scan on first preview.
- **Music analysis:** Revises BPM and key estimation and uses the energy-weighted root-note estimator. The acoustic similarity embedding remains the same. Ambiguous material can still produce an incorrect estimate or no result. See the [analysis comparison](docs/analysis-integration.md).
- **Search index:** Rebuilds the derived index and analysis cache once on upgrade. Search and similarity results fill in as libraries are rescanned and analyzed. Library registrations, settings, Recently Used history and source media are kept; unavailable libraries are rescanned when they become available.

日本語: チャンネル別音色やペダル・ピッチベンドを反映する MIDI 試聴、長尺・多チャンネル音声の波形、BPM・キー・ルート音推定を更新しました。初回更新時には検索・解析キャッシュを再構築しますが、登録ライブラリ、設定、利用履歴、元ファイルは保持します。動作要件は引き続き Apple シリコン搭載の Mac と macOS 27.0 以降です。

## [v0.1.0-beta.1](https://github.com/Reru132/SamplePanel/releases/tag/v0.1.0-beta.1)

App version `0.1.0`, build `1`. First public beta of the menu bar audio and MIDI browser for Apple silicon on macOS 27.0 or later.

[Compare beta.1 to beta.2](https://github.com/Reru132/SamplePanel/compare/v0.1.0-beta.1...v0.1.0-beta.2)
