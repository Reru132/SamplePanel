import Foundation

/// User-controlled BPM adaptation configuration for pitch-preserving auditioning and time-stretched D&D.
public struct TempoAdaptationConfig: Equatable, Hashable, Sendable {
    public var isEnabled: Bool
    public var targetBPM: Double

    public static let minTargetBPM: Double = 40.0
    public static let maxTargetBPM: Double = 240.0
    public static let defaultTargetBPM: Double = 120.0

    /// Conservative pitch-preserving time-stretch bounds (0.50× to 2.00×) that avoid severe vocoder artifacts.
    public static let minSafeStretchRate: Double = 0.50
    public static let maxSafeStretchRate: Double = 2.00

    /// Minimum confidence required before stretching filename-derived or DSP-analyzed BPM values.
    public static let minFilenameBPMConfidence: Double = 0.75
    public static let minAnalyzedBPMConfidence: Double = 0.50

    /// Minimum sample durations for tempo adaptation (protects short one-shot hits from unintended stretching).
    public static let minLoopDuration: TimeInterval = 0.90
    public static let minGeneralDuration: TimeInterval = 1.20

    public init(isEnabled: Bool = false, targetBPM: Double = defaultTargetBPM) {
        self.isEnabled = isEnabled
        self.targetBPM = Self.clampTargetBPM(targetBPM)
    }

    public static func clampTargetBPM(_ bpm: Double) -> Double {
        guard bpm.isFinite else { return defaultTargetBPM }
        let rounded = (bpm * 10.0).rounded() / 10.0
        return min(maxTargetBPM, max(minTargetBPM, rounded))
    }

    public var formattedTargetBPM: String {
        Self.formatBPM(targetBPM)
    }

    public static func formatBPM(_ bpm: Double) -> String {
        abs(bpm - bpm.rounded()) < 0.05
            ? "\(Int(bpm.rounded()))"
            : String(format: "%.1f", bpm)
    }
}

public enum TempoIneligibilityReason: Equatable, Hashable, Sendable {
    case notAudio
    case missingBPM
    case lowConfidenceBPM
    case tooShort
    case oneShotSample
    case outOfSafeRateRange(rate: Double)

    public var displayLabel: String {
        switch self {
        case .notAudio:
            return "Non-audio file (original used)"
        case .missingBPM:
            return "No BPM detected (original used)"
        case .lowConfidenceBPM:
            return "Low BPM confidence (original used)"
        case .tooShort:
            return "Short sample (original used)"
        case .oneShotSample:
            return "One-shot sample (original used)"
        case .outOfSafeRateRange(let rate):
            return String(format: "Ratio %.2f× outside 0.5×–2.0× (original used)", rate)
        }
    }
}

public enum TempoAdaptationDecision: Equatable, Sendable {
    case disabled
    case bypassAlreadyAtTarget(sourceBPM: Double, targetBPM: Double)
    case ineligible(TempoIneligibilityReason)
    case stretch(sourceBPM: Double, targetBPM: Double, rate: Double)

    public var willStretch: Bool {
        if case .stretch = self { return true }
        return false
    }

    public var stretchParameters: (sourceBPM: Double, targetBPM: Double, rate: Double)? {
        if case .stretch(let src, let tgt, let rate) = self {
            return (src, tgt, rate)
        }
        return nil
    }

    public var previewTempoState: PreviewTempoState {
        switch self {
        case .disabled: return .inactive
        case .bypassAlreadyAtTarget(let src, let tgt): return .bypassed(sourceBPM: src, targetBPM: tgt)
        case .ineligible(let reason): return .ineligible(reason)
        case .stretch(let src, let tgt, let rate): return .adapted(sourceBPM: src, targetBPM: tgt, rate: rate)
        }
    }
}

/// Deterministic policy deciding whether an audio entry should be pitch-preserving time-stretched
/// for BPM-adaptive auditioning and D&D, bypassed at 1:1, or left strictly unstretched.
public enum TempoAdaptationPolicy {
    /// Single source of truth for whether an audio or MIDI entry would actually adapt under `config`
    /// (used by FileRowCellView, MetadataInspectorPopover, and preview display).
    public static func isAdapted(entry: FileEntry, metadata: FileMetadataRecord?, config: TempoAdaptationConfig) -> Bool {
        guard config.isEnabled else { return false }
        if entry.isPreviewableMIDI {
            let sourceBPM = metadata?.midiPreviewBPM ?? metadata?.bpm
            if case .adapted = midiPreviewState(sourceBPM: sourceBPM, config: config) { return true }
            return false
        }
        return evaluate(entry: entry, metadata: metadata, config: config).willStretch
    }

    /// MIDI scales the original tempo map from its exact beat-zero tempo, without audio stretch limits.
    public static func midiPreviewState(sourceBPM: Double?, config: TempoAdaptationConfig) -> PreviewTempoState {
        guard config.isEnabled, let sourceBPM, sourceBPM.isFinite, sourceBPM > 0 else { return .inactive }
        let target = TempoAdaptationConfig.clampTargetBPM(config.targetBPM)
        if sourceBPM == target { return .bypassed(sourceBPM: sourceBPM, targetBPM: target) }
        return .adapted(sourceBPM: sourceBPM, targetBPM: target, rate: target / sourceBPM)
    }
    public static func evaluate(
        entry: FileEntry,
        metadata: FileMetadataRecord? = nil,
        config: TempoAdaptationConfig,
        overrideDuration: TimeInterval? = nil
    ) -> TempoAdaptationDecision {
        guard config.isEnabled else {
            return .disabled
        }
        guard !entry.isDirectory, entry.category == .audio, entry.isPreviewableAudio else {
            return .ineligible(.notAudio)
        }

        let effectiveMeta = metadata ?? entry.metadata
        let duration = overrideDuration ?? effectiveMeta?.duration
        var cachedFilenameInfo: FilenameMetadataResult?
        func filenameInfo() -> FilenameMetadataResult {
            if let cachedFilenameInfo { return cachedFilenameInfo }
            let parsed = FilenameMetadataParser.parse(fileName: entry.name, duration: duration)
            cachedFilenameInfo = parsed
            return parsed
        }

        // Resolve source BPM and reliability from metadata (or on-the-fly filename fallback for unregistered files)
        let sourceBPM: Double
        let sourceKind: MetadataSource
        let sourceConf: Double

        if let metaBPM = effectiveMeta?.bpm, metaBPM.isFinite, metaBPM > 0 {
            sourceBPM = metaBPM
            sourceKind = effectiveMeta?.bpmSource ?? .none
            sourceConf = effectiveMeta?.bpmConfidence ?? (sourceKind == .embedded || sourceKind == .midi ? 1.0 : 0.0)
        } else {
            if effectiveMeta?.bpmSource == .user {
                return .ineligible(.missingBPM)
            }
            let fnInfo = filenameInfo()
            if let fnBPM = fnInfo.bpm, fnBPM.isFinite, fnBPM > 0 {
                sourceBPM = fnBPM
                sourceKind = .filename
                sourceConf = fnInfo.bpmConfidence
            } else {
                return .ineligible(.missingBPM)
            }
        }

        switch sourceKind {
        case .embedded, .midi, .user:
            break
        case .filename:
            guard sourceConf >= TempoAdaptationConfig.minFilenameBPMConfidence else {
                return .ineligible(.lowConfidenceBPM)
            }
        case .analyzed:
            guard sourceConf >= TempoAdaptationConfig.minAnalyzedBPMConfidence else {
                return .ineligible(.lowConfidenceBPM)
            }
        case .none:
            return .ineligible(.lowConfidenceBPM)
        }

        // Embedded and explicit user BPM assertions already establish tempo-bearing material
        // without requiring a filename loop marker. Users can choose Unknown for non-tempo material.
        let hasLoopMarker: Bool
        if effectiveMeta?.bpmSource == .embedded || effectiveMeta?.bpmSource == .user {
            hasLoopMarker = true
        } else {
            let fnInfo = filenameInfo()
            hasLoopMarker = fnInfo.isLikelyLoopName
            if fnInfo.isLikelyOneShotName && !hasLoopMarker {
                // "Hit" describes a sound, not necessarily a short transient. Require a known phrase-length
                // sample and a matching filename tempo. A bare number must also be corroborated by length.
                guard sourceKind == .filename, fnInfo.bpm == sourceBPM,
                      let duration, duration.isFinite, duration >= TempoAdaptationConfig.minGeneralDuration else {
                    return .ineligible(.oneShotSample)
                }
                let hasTempoStructure = fnInfo.bpmIsExplicit
                    ? duration * sourceBPM / 60 >= 4 * 0.985  // At least one 4-beat bar, with rounding tolerance.
                    : fnInfo.musicalKey != nil && FilenameMetadataParser.hasStandardPhraseLength(duration: duration, bpm: sourceBPM)
                guard hasTempoStructure else {
                    return .ineligible(.oneShotSample)
                }
            }
        }

        if let duration, duration > 0 {
            let minDur = hasLoopMarker ? TempoAdaptationConfig.minLoopDuration : TempoAdaptationConfig.minGeneralDuration
            if duration < minDur {
                return .ineligible(.tooShort)
            }
        }

        let targetBPM = TempoAdaptationConfig.clampTargetBPM(config.targetBPM)
        let rate = targetBPM / sourceBPM
        guard rate.isFinite, rate > 0 else {
            return .ineligible(.missingBPM)
        }

        // Bypass cleanly when source is already effectively at target BPM (zero unnecessary processing/artifacts!)
        if abs(targetBPM - sourceBPM) < 0.25 || abs(rate - 1.0) < 0.002 {
            return .bypassAlreadyAtTarget(sourceBPM: sourceBPM, targetBPM: targetBPM)
        }

        guard rate >= TempoAdaptationConfig.minSafeStretchRate && rate <= TempoAdaptationConfig.maxSafeStretchRate else {
            return .ineligible(.outOfSafeRateRange(rate: rate))
        }

        return .stretch(sourceBPM: sourceBPM, targetBPM: targetBPM, rate: rate)
    }
}
