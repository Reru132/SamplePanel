# SamplePanel

[日本語](README.ja.md)

SamplePanel is a macOS menu bar app for browsing and auditioning audio samples and MIDI files, then dragging the originals into a DAW.

## Install

SamplePanel targets current macOS on **Apple silicon** and requires **macOS 27.0 or later**. Intel Macs and earlier macOS releases are not supported.

Download `SamplePanel-v0.1.0-beta.2-macos-arm64.zip` from the [beta.2 release](https://github.com/Reru132/SamplePanel/releases/tag/v0.1.0-beta.2), unzip it, move `SamplePanel.app` to Applications, and try opening it in Finder. The release includes a SHA-256 checksum file. See the [changelog](CHANGELOG.md) for what's new.

The app is ad-hoc signed, not Developer ID signed or notarized. Gatekeeper may block the downloaded app on first launch. If macOS blocks it because it can't verify the developer or app, and you trust the download, go to **System Settings → Privacy & Security → Security → Open Anyway** after the failed launch. The option is available for about an hour. Authenticate and confirm if prompted. This makes an exception for this app, not a system-wide change. If the option is unavailable (for example, on a managed Mac), don't disable Gatekeeper. Don't bypass warnings that the app is damaged or contains malware. See [Apple's instructions](https://support.apple.com/en-us/102445).

## Use

1. Choose **Open SamplePanel** from the menu bar icon. Browse folders under **Locations**, or choose **Add Library Folder…** from the menu bar to index a folder for search.
2. Search by name or use filters such as `loop bpm:120-140`, `vocal key:Am -wet`, or `type:midi`. While the panel is open, `⌘F` focuses search, `⌘K` switches search scope, and `Esc` closes the panel when no edit or popover is active.
3. Choose **Hover** or **Select** to preview files. **Preview BPM Sync** adjusts audition tempo for MIDI and eligible audio only. Drag files from the list into your DAW; the original files are used regardless of the preview tempo.

To open the panel with a **four-finger tap**, add your DAW under **Settings… → General → Allowed Apps Only**, or choose **All Apps (Global)**. The default allowed-app list is empty. You can also set a system-wide keyboard shortcut under **Settings… → General → Keyboard Shortcut Activation**. It uses macOS Carbon HotKeys, is registered exclusively while SamplePanel is running, and does not require Accessibility permission. When registration succeeds, it takes precedence over the same key combination in other apps, so choose one that does not conflict with your DAW. The gesture uses a private macOS API and may stop working on some macOS versions or devices; the keyboard shortcut and menu bar work without it.

SamplePanel is in beta. BPM, key and root-note estimates can be wrong or unavailable. MIDI audition is not a full emulation of every MIDI device, and drag and drop has not been verified across all DAWs.

When the search cache format changes, SamplePanel rebuilds the index for available libraries. Search and similarity results can be incomplete until reindexing and analysis catch up. Registered libraries, preferences, Recently Used history, and source files are kept.

## Build from source

Use full Xcode 27.2 or later with Swift 6.4 or later. From the repository root:

```sh
./scripts/build-app.sh release   # build/SamplePanel.app
./scripts/test-isolated.sh      # Debug and Release tests
```

## Credits and license

Reru developed SamplePanel for their own music production setup, made the design decisions, and checked the app on real hardware. AI coding agents implemented it.

[MIT License](LICENSE) · [Asset and implementation provenance](docs/copyright-provenance.md)

[Music analysis v6: comparison with PR #1](docs/analysis-integration.md) (Japanese)

[Preview, runtime and cache decisions: comparison with PRs #2–#5](docs/preview-integration.md) (Japanese)
