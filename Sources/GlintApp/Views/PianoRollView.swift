import AppKit
import QuartzCore
import GlintCore

/// Compact, high-contrast MIDI Piano Roll preview view with click & drag seeking.
/// Pre-renders the octave grid and all velocity-tiered notes into a single Retina `CGImage`
/// once per MIDI/size/appearance change; 30 Hz playback updates only the playhead hairline
/// and a shape layer for currently sounding notes.
@MainActor
public final class PianoRollView: TimelineScrubView {
    public var midiData: MIDIFileData? {
        didSet {
            if midiData != oldValue {
                rebuildPitchAndPrefixIndex()
                invalidateStaticBitmap()
                updatePlayheadAndSelection()
            }
        }
    }

    private let staticNotesLayer = CALayer()
    private let soundingNotesLayer = CAShapeLayer()

    // The prefix maximum bounds the backward scan (a sustained note can span many shorter notes).
    private var loPitch: Int = 48
    private var pitchSpan: Int = 24
    private var prefixMaxEndTime: [TimeInterval] = []
    private var lastRenderedSize: CGSize = .zero
    private var lastRenderedScale: CGFloat = 0
    private var lastRenderedAppearanceName: NSAppearance.Name?
    private var lastSoundingIndices: [Int] = []

    override var hasSeekableContent: Bool {
        if let midi = midiData { return midi.duration > 0 }
        return false
    }
    override var troughBackgroundAlpha: CGFloat { 0.06 }

    override func setupBaseLayers() {
        super.setupBaseLayers()
        guard let root = layer else { return }
        staticNotesLayer.contentsGravity = .resize
        root.insertSublayer(staticNotesLayer, below: hoverLineLayer)
        root.insertSublayer(soundingNotesLayer, below: hoverLineLayer)
    }

    public override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        invalidateStaticBitmap()
        needsDisplay = true
    }

    override func layoutContentLayers() {
        let drawRect = timelineRect
        staticNotesLayer.frame = drawRect
        soundingNotesLayer.frame = drawRect
        invalidateSoundingNotes()
        renderStaticNotesIfNeeded()
    }

    override func updateContentColors() {
        soundingNotesLayer.fillColor = NSColor.white.withAlphaComponent(0.95).cgColor
        renderStaticNotesIfNeeded()
    }

    private func invalidateSoundingNotes() {
        lastSoundingIndices.removeAll(keepingCapacity: true)
        soundingNotesLayer.path = nil
    }

    private func rebuildPitchAndPrefixIndex() {
        invalidateSoundingNotes()
        guard let midi = midiData else {
            prefixMaxEndTime = []
            return
        }
        let rawMin = Int(midi.minPitch)
        let rawMax = Int(midi.maxPitch)
        let centerPitch = (rawMin + rawMax) / 2
        let span = max(16, (rawMax - rawMin) + 4)
        loPitch = max(0, min(rawMin - 2, centerPitch - span / 2))
        let hiPitch = min(127, max(rawMax + 2, loPitch + span))
        pitchSpan = max(1, hiPitch - loPitch)

        let notes = midi.notes
        var pref = [TimeInterval](repeating: 0, count: notes.count)
        var runningMax: TimeInterval = 0
        for i in notes.indices {
            if notes[i].endTime > runningMax { runningMax = notes[i].endTime }
            pref[i] = runningMax
        }
        prefixMaxEndTime = pref
    }

    private func invalidateStaticBitmap() {
        lastRenderedSize = .zero
        lastRenderedScale = 0
        lastRenderedAppearanceName = nil
        if midiData == nil {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            staticNotesLayer.contents = nil
            soundingNotesLayer.path = nil
            CATransaction.commit()
        } else {
            needsDisplay = true
        }
    }

    private func renderStaticNotesIfNeeded() {
        let drawRect = timelineRect
        guard let midi = midiData, midi.duration > 0, drawRect.width > 1, drawRect.height > 1 else {
            staticNotesLayer.contents = nil
            return
        }
        let scale = window?.backingScaleFactor ?? 2.0
        let appName = effectiveAppearance.name
        if lastRenderedSize == drawRect.size && lastRenderedScale == scale && lastRenderedAppearanceName == appName && staticNotesLayer.contents != nil {
            return
        }
        lastRenderedSize = drawRect.size
        lastRenderedScale = scale
        lastRenderedAppearanceName = appName

        let pxW = max(1, Int((drawRect.width * scale).rounded(.up)))
        let pxH = max(1, Int((drawRect.height * scale).rounded(.up)))
        guard let ctx = CGContext(
            data: nil,
            width: pxW,
            height: pxH,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        ) else {
            return
        }
        ctx.scaleBy(x: scale, y: scale)

        effectiveAppearance.performAsCurrentDrawingAppearance {
            let hiPitch = loPitch + pitchSpan
            ctx.setStrokeColor(NSColor.separatorColor.withAlphaComponent(0.25).cgColor)
            ctx.setLineWidth(0.5)
            for p in loPitch...hiPitch where p % 12 == 0 {
                let normY = CGFloat(p - loPitch) / CGFloat(pitchSpan)
                let y = normY * drawRect.height
                ctx.move(to: CGPoint(x: 0, y: y))
                ctx.addLine(to: CGPoint(x: drawRect.width, y: y))
            }
            ctx.strokePath()

            let accent = NSColor.controlAccentColor
            let drumColor = NSColor.systemOrange
            let geometry = NoteGeometry(size: drawRect.size, loPitch: loPitch, pitchSpan: pitchSpan, duration: midi.duration)

            let melodicPaths = [CGMutablePath(), CGMutablePath(), CGMutablePath(), CGMutablePath()]
            let drumPaths = [CGMutablePath(), CGMutablePath(), CGMutablePath(), CGMutablePath()]

            for note in midi.notes {
                let bucket = min(3, Int(note.velocity) >> 5)
                geometry.add(note, to: note.isPercussion ? drumPaths[bucket] : melodicPaths[bucket])
            }

            let bucketAlphas: [CGFloat] = [0.52, 0.68, 0.84, 0.98]
            for b in 0..<4 {
                if !melodicPaths[b].isEmpty {
                    ctx.setFillColor(accent.withAlphaComponent(bucketAlphas[b]).cgColor)
                    ctx.addPath(melodicPaths[b])
                    ctx.fillPath()
                }
                if !drumPaths[b].isEmpty {
                    ctx.setFillColor(drumColor.withAlphaComponent(bucketAlphas[b]).cgColor)
                    ctx.addPath(drumPaths[b])
                    ctx.fillPath()
                }
            }
        }

        staticNotesLayer.contentsScale = scale
        staticNotesLayer.contents = ctx.makeImage()
    }

    /// Both layers must agree on position and rounding after resize and seek.
    private struct NoteGeometry {
        let width, height, xScale, yScale: CGFloat
        let loPitch: Int

        init(size: CGSize, loPitch: Int, pitchSpan: Int, duration: Double) {
            self.loPitch = loPitch
            width = size.width
            height = max(2.2, min(5.5, size.height / CGFloat(pitchSpan + 1)))
            xScale = size.width / duration
            yScale = (size.height - height) / CGFloat(pitchSpan)
        }

        func add(_ note: MIDINoteEvent, to path: CGMutablePath) {
            let x = note.startTime * xScale
            let w = min(max(2, note.duration * xScale), width - x)
            guard w > 0 else { return }
            let y = CGFloat(Int(note.pitch) - loPitch) * yScale
            let radius = min(1.5, height * 0.4, w * 0.5)
            path.addRoundedRect(in: CGRect(x: x, y: y, width: w, height: height), cornerWidth: radius, cornerHeight: radius)
        }
    }

    override func updatePlayheadContent(playheadX: CGFloat, drawRect: CGRect) {
        guard isPlaying, let midi = midiData, midi.duration > 0, !midi.notes.isEmpty,
              drawRect.width > 1, drawRect.height > 1 else {
            if !lastSoundingIndices.isEmpty {
                lastSoundingIndices.removeAll(keepingCapacity: true)
                soundingNotesLayer.path = nil
            }
            return
        }

        let currentSeconds = midi.duration * min(max(progress, 0), 1)
        let notes = midi.notes

        // Binary search for the first note with startTime > currentSeconds (notes are sorted by startTime).
        var lo = 0, hi = notes.count
        while lo < hi {
            let mid = (lo + hi) >> 1
            if notes[mid].startTime <= currentSeconds {
                lo = mid + 1
            } else {
                hi = mid
            }
        }

        // No earlier note can be active once its prefix maximum is past.
        var active: [Int] = []
        active.reserveCapacity(16)
        var idx = lo - 1
        while idx >= 0 && prefixMaxEndTime[idx] > currentSeconds {
            if notes[idx].endTime > currentSeconds {
                active.append(idx)
            }
            idx -= 1
        }

        // Skip CGPath rebuild completely when the sounding chord hasn't changed (~85% of 30 Hz frames).
        guard active != lastSoundingIndices else { return }
        lastSoundingIndices = active

        if active.isEmpty {
            soundingNotesLayer.path = nil
            return
        }

        let geometry = NoteGeometry(size: drawRect.size, loPitch: loPitch, pitchSpan: pitchSpan, duration: midi.duration)
        let path = CGMutablePath()
        for i in active { geometry.add(notes[i], to: path) }
        soundingNotesLayer.path = path
    }
}
