import Accelerate
import Foundation

struct PreviewLoudnessMeasurement: Equatable, Sendable {
    let integratedLoudness: Double?
    let samplePeak: Float
    let truePeak: Float
    let measuredFrames: Int

    var targetGain: Float {
        Self.targetGain(integratedLoudness: integratedLoudness, truePeak: truePeak)
    }

    static func targetGain(integratedLoudness: Double?, samplePeak: Float) -> Float {
        targetGain(integratedLoudness: integratedLoudness, truePeak: samplePeak)
    }

    static let targetLoudness = -18.0
    static let maximumBoostDB = 12.0
    static let maximumCutDB = 15.0
    static let truePeakCeilingDB = -1.0

    static func targetGain(integratedLoudness: Double?, truePeak: Float) -> Float {
        guard let integratedLoudness, integratedLoudness.isFinite, truePeak > 0 else { return 1 }
        let deltaDB = min(max(targetLoudness - integratedLoudness, -maximumCutDB), maximumBoostDB)
        var gain = Float(pow(10.0, deltaDB / 20.0))
        if gain > 1 {
            // EBU R128 production practice uses -1 dBTP as the maximum reconstructed level.
            // Measuring true peak (rather than only sample peak) keeps quiet-material boosts
            // from turning intersample overshoot into output clipping.
            let peakCeiling = Float(pow(10.0, truePeakCeilingDB / 20.0))
            let headroomGain = peakCeiling / max(truePeak, 1e-6)
            gain = headroomGain >= 1 ? min(gain, headroomGain) : 1
        }
        return min(max(gain, 0), 10)
    }
}

/// Streaming stereo K-weighted loudness meter following the BS.1770/EBU R128
/// 400 ms block structure with 75% overlap and absolute/relative gates.
/// Files shorter than one block use their full K-weighted mean square as a bounded fallback.
final class IntegratedLoudnessMeter: @unchecked Sendable {
    /// Four-times polyphase interpolation used only for peak measurement. The 192-tap
    /// windowed-sinc filter is much longer than the audible transient path requires, which
    /// makes full-bandwidth intersample overshoot visible without decoding a second time.
    private struct TruePeakMeter {
        private let phases: [[Float]]
        private var historyL: [Float]
        private var historyR: [Float]
        private var analysisL: [Float] = []
        private var analysisR: [Float] = []
        private var convolution: [Float] = []
        private var primed = false
        private(set) var peak: Float = 0

        init() {
            phases = Self.makePhases(length: 192)
            let depth = phases.map(\.count).max() ?? 1
            historyL = [Float](repeating: 0, count: max(1, depth - 1))
            historyR = [Float](repeating: 0, count: max(1, depth - 1))
        }

        private static func makePhases(length: Int) -> [[Float]] {
            let center = Double(length - 1) / 2
            let coefficients = (0..<length).map { index -> Double in
                let distance = Double(index) - center
                let sinc = distance == 0 ? 1 : sin(.pi * distance / 4) / (.pi * distance / 4)
                let blackman = 0.42
                    - 0.5 * cos(2 * .pi * Double(index) / Double(length - 1))
                    + 0.08 * cos(4 * .pi * Double(index) / Double(length - 1))
                return sinc * 0.25 * blackman * 4
            }
            return (0..<4).map { phase in
                let taps = stride(from: phase, to: length, by: 4).map { coefficients[$0] }
                let sum = taps.reduce(0, +)
                return taps.map { Float($0 / sum) }
            }
        }

        mutating func append(left: UnsafeBufferPointer<Float>, right: UnsafeBufferPointer<Float>) {
            let count = min(left.count, right.count)
            guard count > 0, let lBase = left.baseAddress, let rBase = right.baseAddress else { return }
            if !primed {
                // Prime with the first sample so the measurement does not invent sinc ringing
                // from a zero-valued pre-roll. Playback fades handle real file-edge transients.
                historyL = [Float](repeating: left[0], count: historyL.count)
                historyR = [Float](repeating: right[0], count: historyR.count)
                primed = true
            }

            let overlap = historyL.count
            if analysisL.count < overlap + count {
                analysisL = [Float](repeating: 0, count: overlap + count)
                analysisR = [Float](repeating: 0, count: overlap + count)
            }
            if convolution.count < count {
                convolution = [Float](repeating: 0, count: count)
            }
            for index in 0..<overlap {
                analysisL[index] = historyL[index]
                analysisR[index] = historyR[index]
            }
            analysisL.withUnsafeMutableBufferPointer { destination in
                destination.baseAddress!.advanced(by: overlap).update(from: lBase, count: count)
            }
            analysisR.withUnsafeMutableBufferPointer { destination in
                destination.baseAddress!.advanced(by: overlap).update(from: rBase, count: count)
            }

            for taps in phases {
                var channelPeak: Float = 0
                analysisL.withUnsafeBufferPointer { source in
                    convolution.withUnsafeMutableBufferPointer { destination in
                        taps.withUnsafeBufferPointer { kernel in
                            vDSP_conv(source.baseAddress!, 1,
                                      kernel.baseAddress!.advanced(by: kernel.count - 1), -1,
                                      destination.baseAddress!, 1,
                                      vDSP_Length(count), vDSP_Length(kernel.count))
                        }
                        vDSP_maxmgv(destination.baseAddress!, 1, &channelPeak, vDSP_Length(count))
                    }
                }
                peak = max(peak, channelPeak)
                analysisR.withUnsafeBufferPointer { source in
                    convolution.withUnsafeMutableBufferPointer { destination in
                        taps.withUnsafeBufferPointer { kernel in
                            vDSP_conv(source.baseAddress!, 1,
                                      kernel.baseAddress!.advanced(by: kernel.count - 1), -1,
                                      destination.baseAddress!, 1,
                                      vDSP_Length(count), vDSP_Length(kernel.count))
                        }
                        vDSP_maxmgv(destination.baseAddress!, 1, &channelPeak, vDSP_Length(count))
                    }
                }
                peak = max(peak, channelPeak)
            }

            Self.updateHistory(&historyL, input: left, count: count)
            Self.updateHistory(&historyR, input: right, count: count)
        }

        private static func updateHistory(_ history: inout [Float], input: UnsafeBufferPointer<Float>, count: Int) {
            let overlap = history.count
            if count >= overlap {
                history.withUnsafeMutableBufferPointer { destination in
                    destination.baseAddress!.update(from: input.baseAddress!.advanced(by: count - overlap), count: overlap)
                }
            } else {
                let remaining = overlap - count
                for index in 0..<remaining { history[index] = history[index + count] }
                for index in 0..<count { history[remaining + index] = input[index] }
            }
        }
    }

    private struct Biquad {
        let b0: Double
        let b1: Double
        let b2: Double
        let a1: Double
        let a2: Double
        private(set) var x1 = 0.0
        private(set) var x2 = 0.0
        private(set) var y1 = 0.0
        private(set) var y2 = 0.0

        init(b0: Double, b1: Double, b2: Double, a1: Double, a2: Double) {
            self.b0 = b0
            self.b1 = b1
            self.b2 = b2
            self.a1 = a1
            self.a2 = a2
        }

        @inline(__always)
        mutating func process(_ x0: Double) -> Double {
            let y0 = b0 * x0 + b1 * x1 + b2 * x2 - a1 * y1 - a2 * y2
            x2 = x1
            x1 = x0
            y2 = y1
            y1 = y0
            return y0
        }
    }

    private var shelfL: Biquad
    private var shelfR: Biquad
    private var highPassL: Biquad
    private var highPassR: Biquad

    private let blockFrames: Int
    private let stepFrames: Int
    private var ringL: [Double]
    private var ringR: [Double]
    private var writeIndex = 0
    private var frameCount = 0
    private var blockSumL = 0.0
    private var blockSumR = 0.0
    private var totalEnergyL = 0.0
    private var totalEnergyR = 0.0
    private var blockPowers: [Double] = []
    private var peak: Float = 0
    private var truePeakMeter = TruePeakMeter()

    init(sampleRate: Double) {
        let shelf = Self.highShelfCoefficients(sampleRate: sampleRate)
        let highPass = Self.highPassCoefficients(sampleRate: sampleRate)
        shelfL = shelf
        shelfR = shelf
        highPassL = highPass
        highPassR = highPass
        blockFrames = max(1, Int((sampleRate * 0.4).rounded()))
        stepFrames = max(1, Int((sampleRate * 0.1).rounded()))
        ringL = [Double](repeating: 0, count: blockFrames)
        ringR = [Double](repeating: 0, count: blockFrames)
    }

    private static func highShelfCoefficients(sampleRate: Double) -> Biquad {
        let f0 = 1681.974450955533
        let gainDB = 3.999843853973347
        let q = 0.7071752369554196
        let k = tan(Double.pi * f0 / sampleRate)
        let vh = pow(10.0, gainDB / 20.0)
        let vb = pow(vh, 0.499666774155)
        let a0 = 1 + k / q + k * k
        return Biquad(
            b0: (vh + vb * k / q + k * k) / a0,
            b1: 2 * (k * k - vh) / a0,
            b2: (vh - vb * k / q + k * k) / a0,
            a1: 2 * (k * k - 1) / a0,
            a2: (1 - k / q + k * k) / a0
        )
    }

    private static func highPassCoefficients(sampleRate: Double) -> Biquad {
        let f0 = 38.13547087602444
        let q = 0.5003270373238773
        let k = tan(Double.pi * f0 / sampleRate)
        let a0 = 1 + k / q + k * k
        return Biquad(
            b0: 1 / a0,
            b1: -2 / a0,
            b2: 1 / a0,
            a1: 2 * (k * k - 1) / a0,
            a2: (1 - k / q + k * k) / a0
        )
    }

    func append(left: [Float], right: [Float]) {
        left.withUnsafeBufferPointer { lBuf in
            right.withUnsafeBufferPointer { rBuf in
                append(left: lBuf, right: rBuf)
            }
        }
    }

    func append(left: UnsafeBufferPointer<Float>, right: UnsafeBufferPointer<Float>) {
        let count = min(left.count, right.count)
        guard count > 0, let lBase = left.baseAddress, let rBase = right.baseAddress else { return }
        truePeakMeter.append(left: left, right: right)
        for i in 0..<count {
            let inputL = Double(lBase[i])
            let inputR = Double(rBase[i])
            peak = max(peak, abs(lBase[i]), abs(rBase[i]))
            let filteredL = highPassL.process(shelfL.process(inputL))
            let filteredR = highPassR.process(shelfR.process(inputR))
            let squareL = filteredL * filteredL
            let squareR = filteredR * filteredR
            totalEnergyL += squareL
            totalEnergyR += squareR

            blockSumL += squareL - ringL[writeIndex]
            blockSumR += squareR - ringR[writeIndex]
            ringL[writeIndex] = squareL
            ringR[writeIndex] = squareR
            writeIndex = (writeIndex + 1) % blockFrames
            frameCount += 1

            if frameCount >= blockFrames && (frameCount - blockFrames) % stepFrames == 0 {
                blockPowers.append((blockSumL + blockSumR) / Double(blockFrames))
            }
        }
    }

    func measurement() -> PreviewLoudnessMeasurement {
        let loudness: Double?
        if !blockPowers.isEmpty {
            let absolutePower = pow(10.0, (-70.0 + 0.691) / 10.0)
            let absolutePassed = blockPowers.filter { $0 > absolutePower }
            if let ungatedMean = mean(absolutePassed) {
                let ungatedLoudness = -0.691 + 10 * log10(ungatedMean)
                let relativePower = pow(10.0, (ungatedLoudness - 10.0 + 0.691) / 10.0)
                let threshold = max(absolutePower, relativePower)
                if let gatedMean = mean(blockPowers.filter { $0 > threshold }) {
                    loudness = -0.691 + 10 * log10(gatedMean)
                } else {
                    loudness = nil
                }
            } else {
                loudness = nil
            }
        } else if frameCount > 0 {
            let power = (totalEnergyL + totalEnergyR) / Double(frameCount)
            loudness = power > 0 ? -0.691 + 10 * log10(power) : nil
        } else {
            loudness = nil
        }
        return PreviewLoudnessMeasurement(
            integratedLoudness: loudness,
            samplePeak: peak,
            truePeak: max(peak, truePeakMeter.peak),
            measuredFrames: frameCount
        )
    }

    @inline(__always)
    private func mean(_ values: [Double]) -> Double? {
        guard !values.isEmpty else { return nil }
        return values.reduce(0, +) / Double(values.count)
    }
}
