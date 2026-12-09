import Accelerate
import Foundation

/// Immutable, thread-safe read-only FFT setups and Hann windows created once on first DSP analysis.
final class CachedDSPResources: @unchecked Sendable {
    static let shared = CachedDSPResources()

    let fft1024: FFTSetup?
    let hann1024: [Float]
    let fft2048: FFTSetup?
    let hann2048: [Float]
    let fft4096: FFTSetup?
    let hann4096: [Float]
    let fft8192: FFTSetup?
    let hann8192: [Float]
    let fft16384: FFTSetup?
    let hann16384: [Float]
    let fft32768: FFTSetup?
    let hann32768: [Float]

    private init() {
        fft1024 = vDSP_create_fftsetup(vDSP_Length(10), FFTRadix(kFFTRadix2))
        var w1024 = [Float](repeating: 0, count: 1024)
        vDSP_hann_window(&w1024, vDSP_Length(1024), Int32(vDSP_HANN_NORM))
        hann1024 = w1024

        fft2048 = vDSP_create_fftsetup(vDSP_Length(11), FFTRadix(kFFTRadix2))
        var w2048 = [Float](repeating: 0, count: 2048)
        vDSP_hann_window(&w2048, vDSP_Length(2048), Int32(vDSP_HANN_NORM))
        hann2048 = w2048

        fft4096 = vDSP_create_fftsetup(vDSP_Length(12), FFTRadix(kFFTRadix2))
        var w4096 = [Float](repeating: 0, count: 4096)
        vDSP_hann_window(&w4096, vDSP_Length(4096), Int32(vDSP_HANN_NORM))
        hann4096 = w4096

        fft8192 = vDSP_create_fftsetup(vDSP_Length(13), FFTRadix(kFFTRadix2))
        var w8192 = [Float](repeating: 0, count: 8192)
        vDSP_hann_window(&w8192, vDSP_Length(8192), Int32(vDSP_HANN_NORM))
        hann8192 = w8192

        fft16384 = vDSP_create_fftsetup(vDSP_Length(14), FFTRadix(kFFTRadix2))
        var w16384 = [Float](repeating: 0, count: 16384)
        vDSP_hann_window(&w16384, vDSP_Length(16384), Int32(vDSP_HANN_NORM))
        hann16384 = w16384

        fft32768 = vDSP_create_fftsetup(vDSP_Length(15), FFTRadix(kFFTRadix2))
        var w32768 = [Float](repeating: 0, count: 32768)
        vDSP_hann_window(&w32768, vDSP_Length(32768), Int32(vDSP_HANN_NORM))
        hann32768 = w32768
    }

    deinit {
        if let fft1024 { vDSP_destroy_fftsetup(fft1024) }
        if let fft2048 { vDSP_destroy_fftsetup(fft2048) }
        if let fft4096 { vDSP_destroy_fftsetup(fft4096) }
        if let fft8192 { vDSP_destroy_fftsetup(fft8192) }
        if let fft16384 { vDSP_destroy_fftsetup(fft16384) }
        if let fft32768 { vDSP_destroy_fftsetup(fft32768) }
    }
}

/// Reusable real-to-power-spectrum STFT workspace backed by a single Swift `[Float]` slab
/// (preserves Swift Array heap placement/alignment for peak `vDSP`/`vForce` throughput with zero pointer pyramids).
struct RealMagnitudeFFT {
    let size: Int
    let half: Int
    let log2n: vDSP_Length
    let setup: FFTSetup
    let window: [Float]
    private var slab: [Float]

    private static let pad = 32

    init?(log2n: vDSP_Length, applyWindow: Bool = true) {
        let res = CachedDSPResources.shared
        let chosen: (FFTSetup?, [Float])
        switch log2n {
        case 10: chosen = (res.fft1024, res.hann1024)
        case 11: chosen = (res.fft2048, res.hann2048)
        case 12: chosen = (res.fft4096, res.hann4096)
        case 13: chosen = (res.fft8192, res.hann8192)
        case 14: chosen = (res.fft16384, res.hann16384)
        case 15: chosen = (res.fft32768, res.hann32768)
        default: return nil
        }
        guard let setup = chosen.0 else { return nil }
        let size = 1 << Int(log2n)
        let half = size >> 1
        let total = size + 3 * half + 3 * Self.pad
        self.size = size
        self.half = half
        self.log2n = log2n
        self.setup = setup
        self.window = applyWindow ? chosen.1 : [Float](repeating: 1, count: size)
        self.slab = [Float](unsafeUninitializedCapacity: total) { _, c in c = total }
    }

    struct Runner {
        let size: Int
        let half: Int
        let log2n: vDSP_Length
        let setup: FFTSetup
        let window: UnsafePointer<Float>
        let tmp: UnsafeMutablePointer<Float>
        let re: UnsafeMutablePointer<Float>
        let im: UnsafeMutablePointer<Float>
        let mags: UnsafeMutablePointer<Float>

        @inline(__always)
        func computePowerSpectrum(of frame: UnsafePointer<Float>) -> UnsafeMutablePointer<Float> {
            vDSP_vmul(frame, 1, window, 1, tmp, 1, vDSP_Length(size))
            var sc = DSPSplitComplex(realp: re, imagp: im)
            let tmpComplex = UnsafeRawPointer(tmp).assumingMemoryBound(to: DSPComplex.self)
            vDSP_ctoz(tmpComplex, 2, &sc, 1, vDSP_Length(half))
            vDSP_fft_zrip(setup, &sc, 1, log2n, FFTDirection(FFT_FORWARD))
            vDSP_zvmags(&sc, 1, mags, 1, vDSP_Length(half))
            return mags
        }
    }

    mutating func withRunner<R>(_ body: (Runner) -> R) -> R {
        let size = self.size, half = self.half, log2n = self.log2n, setup = self.setup
        let pad = Self.pad
        return window.withUnsafeBufferPointer { winBuf in
            slab.withUnsafeMutableBufferPointer { slabBuf in
                let p = slabBuf.baseAddress!
                let runner = Runner(
                    size: size, half: half, log2n: log2n, setup: setup,
                    window: winBuf.baseAddress!,
                    tmp: p,
                    re: p.advanced(by: size + pad),
                    im: p.advanced(by: size + half + 2 * pad),
                    mags: p.advanced(by: size + 2 * half + 3 * pad)
                )
                return body(runner)
            }
        }
    }
}
