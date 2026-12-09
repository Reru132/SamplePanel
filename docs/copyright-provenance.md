# License scope and provenance

SamplePanel's source, accompanying documentation and original assets are released under the [MIT License](../LICENSE). The license is included in the binary distribution as `SamplePanel.app/Contents/Resources/LICENSE`.

- **Icons.** The app and menu bar icons are original geometric drawings. The SVGs and Icon Composer data are in [`Resources/`](../Resources/), with no imported images or fonts.
- **Key estimation.** The current [pitch-class profiles](../Sources/GlintCore/Analysis/MusicalAnalyzer.swift) are derived from scale intervals, the tonic triad and added tonic weight. The minor profile blends natural and harmonic minor. Pitch-class profiling has [published precedents](https://doi.org/10.1037/0033-295X.89.4.334), but no external coefficient table is shipped. The profile was compared against short recordings for evaluation; those recordings and their annotations are not redistributed.
- **Trackpad gesture.** The [Swift bridge](../Sources/GlintCore/Gesture/MultitouchBridge.swift) is based on observations of the macOS arm64 ABI. It loads Apple's private `MultitouchSupport` framework at runtime. The framework and third-party headers or implementations consulted for comparison are not included.
- **System components.** The project declares no external Swift packages. Apple's frameworks, the system instrument bank, `AudioFeaturePrint` and SF Symbols are accessed through macOS, not bundled or licensed under SamplePanel's MIT license. Users' audio and MIDI files are not covered by that license either.
