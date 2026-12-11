# License scope and provenance

SamplePanel's source, accompanying documentation and original assets are released under the [MIT License](../LICENSE). The license is included in the binary distribution as `SamplePanel.app/Contents/Resources/LICENSE`.

- **Icons.** The app and menu bar icons are original geometric drawings. The SVGs and Icon Composer data are in [`Resources/`](../Resources/), with no imported images or fonts.
- **Key estimation.** The current [pitch-class profiles](../Sources/GlintCore/Analysis/MusicalAnalyzer.swift) are derived from scale intervals, the tonic triad and added tonic weight. The minor profile blends natural and harmonic minor. Pitch-class profiling has [published precedents](https://doi.org/10.1037/0033-295X.89.4.334), but no external coefficient table is shipped. The profile was compared against short recordings for evaluation; those recordings and their annotations are not redistributed.
- **Trackpad gesture.** The [Swift bridge](../Sources/GlintCore/Gesture/MultitouchBridge.swift) is based on observations of the macOS arm64 ABI. It loads Apple's private `MultitouchSupport` framework at runtime. The framework and third-party headers or implementations consulted for comparison are not included.
- **System components.** The project declares no external Swift packages. Apple's frameworks, the system instrument bank, `AudioFeaturePrint` and SF Symbols are accessed through macOS, not bundled or licensed under SamplePanel's MIT license. Users' audio and MIDI files are not covered by that license either.

## Music analysis v6

[Devin's PR #1](https://github.com/Reru132/SamplePanel/pull/1) at [`9924acb`](https://github.com/Reru132/SamplePanel/commit/9924acb6dfc8297f6966dd5f413b0303dcbdad8e) provided a comparison and demonstrated the usefulness of frequency-domain evidence for ranking beat periods. SamplePanel independently implemented that idea by scoring the existing lag candidates with a modulation spectrum of the existing onset signal, using Apple's Accelerate framework. The PR is credited for this insight, not as the source of the implementation.

No PR code, fitted key or tempo coefficients, descriptor scaling tables, or training data were incorporated. The existing interval-derived key profiles and 512-dimensional `AudioFeaturePrint` embedding remain in place, along with the independently developed v5 Root Note estimator. The PR's circular / free-tempo estimators, learned key classifier and expanded embedding were evaluated but not adopted. See the [comparison and adoption record](analysis-integration.md) for results and dataset citations; evaluation audio, annotations and private benchmark artifacts are not distributed. The scope of the MIT license and the terms of third-party works are unchanged.

## Independent evaluation of PRs #6–#18

The [evaluation record](independent-pr-evaluation.md) credits the PRs as sources of ideas and lists the independent comparisons. No PR implementations, learned parameters, scaling tables or training data were added. The [core performance probe](../scripts/pr-evaluation/Probe.swift) generates its inputs from a fixed seed. Groove MIDI Dataset excerpts were used only for comparison under CC BY 4.0; neither the excerpts nor the annotations are bundled.
