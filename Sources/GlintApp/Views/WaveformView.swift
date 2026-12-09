import AppKit
import QuartzCore

/// Interactive GPU-composited audio waveform view with click & drag seeking.
/// Builds the bar `CGPath` once per peak/resize change and animates the 30 Hz playhead by
/// updating two complementary hardware-clipped `CALayer` bounds (exact glass alpha, zero CPU rasterization).
@MainActor
public final class WaveformView: TimelineScrubView {
    public var peaks: [Float] = [] {
        didSet {
            if peaks != oldValue {
                rebuildWaveformPath()
                updatePlayheadAndSelection()
            }
        }
    }

    private let axisLayer = CALayer()
    private let unplayedClipLayer = CALayer()
    private let unplayedBarsLayer = CAShapeLayer()
    private let playedClipLayer = CALayer()
    private let playedBarsLayer = CAShapeLayer()

    override var hasSeekableContent: Bool { !peaks.isEmpty }
    override var troughBackgroundAlpha: CGFloat { 0.05 }

    override func setupBaseLayers() {
        super.setupBaseLayers()
        guard let root = layer else { return }

        unplayedClipLayer.masksToBounds = true
        unplayedClipLayer.addSublayer(unplayedBarsLayer)
        playedClipLayer.masksToBounds = true
        playedClipLayer.addSublayer(playedBarsLayer)

        root.insertSublayer(axisLayer, below: hoverLineLayer)
        root.insertSublayer(unplayedClipLayer, below: hoverLineLayer)
        root.insertSublayer(playedClipLayer, below: hoverLineLayer)
    }

    override func layoutContentLayers() {
        rebuildWaveformPath()
    }

    override func updateContentColors() {
        axisLayer.backgroundColor = NSColor.separatorColor.cgColor
        unplayedBarsLayer.fillColor = NSColor.secondaryLabelColor.withAlphaComponent(0.45).cgColor
        playedBarsLayer.fillColor = NSColor.controlAccentColor.withAlphaComponent(isPlaying ? 0.95 : 0.72).cgColor
    }

    private func rebuildWaveformPath() {
        let rect = troughRect
        let drawRect = timelineRect
        let count = peaks.count

        CATransaction.begin()
        CATransaction.setDisableActions(true)

        guard count > 0, drawRect.width > 1, drawRect.height > 1, rect.width > 4, rect.height > 4 else {
            axisLayer.isHidden = true
            unplayedBarsLayer.path = nil
            playedBarsLayer.path = nil
            CATransaction.commit()
            return
        }

        axisLayer.isHidden = false
        axisLayer.frame = CGRect(x: rect.minX + 4, y: rect.midY - 0.25, width: rect.width - 8, height: 0.5)

        let midY = rect.midY
        let barStride = drawRect.width / CGFloat(count)
        let barWidth = max(1.2, barStride * 0.72)
        let maxHalfH = drawRect.height * 0.48
        let cornerR = barWidth * 0.45

        // Build all bars in coordinates relative to `drawRect.origin` so shifting clip frames needs zero path rebuilds.
        let path = CGMutablePath()
        let localMidY = midY - drawRect.minY
        for i in 0..<count {
            let amp = CGFloat(min(max(peaks[i], 0.025), 1.0))
            let halfH = max(1.2, amp * maxHalfH)
            let x = CGFloat(i) * barStride
            let barRect = CGRect(x: x, y: localMidY - halfH, width: barWidth, height: halfH * 2)
            let r = min(cornerR, halfH)
            path.addRoundedRect(in: barRect, cornerWidth: r, cornerHeight: r)
        }

        unplayedBarsLayer.path = path
        playedBarsLayer.path = path
        CATransaction.commit()
    }

    override func updatePlayheadContent(playheadX: CGFloat, drawRect: CGRect) {
        guard !peaks.isEmpty, drawRect.width > 1, drawRect.height > 1 else {
            playedClipLayer.isHidden = true
            unplayedClipLayer.isHidden = true
            return
        }

        // As in the original drawing, a bar changes colour when its centre
        // crosses the playhead, not one fractional pixel at a time.
        let stride = drawRect.width / CGFloat(peaks.count)
        let halfBar = max(1.2, stride * 0.72) * 0.5
        let playedCount = progress > 0.001 ? floor((playheadX - drawRect.minX - halfBar) / stride) + 1 : 0
        let playedW = min(drawRect.width, max(0, playedCount * stride))
        let splitX = drawRect.minX + playedW
        let unplayedW = max(0, drawRect.maxX - splitX)

        // Complementary non-overlapping clip rects preserve exact single-pass glass alpha!
        playedClipLayer.isHidden = playedW <= 0.1
        playedClipLayer.frame = CGRect(x: drawRect.minX, y: drawRect.minY, width: playedW, height: drawRect.height)
        playedBarsLayer.frame = CGRect(x: 0, y: 0, width: drawRect.width, height: drawRect.height)

        unplayedClipLayer.isHidden = unplayedW <= 0.1
        unplayedClipLayer.frame = CGRect(x: splitX, y: drawRect.minY, width: unplayedW, height: drawRect.height)
        unplayedBarsLayer.frame = CGRect(x: drawRect.minX - splitX, y: 0, width: drawRect.width, height: drawRect.height)
    }
}
