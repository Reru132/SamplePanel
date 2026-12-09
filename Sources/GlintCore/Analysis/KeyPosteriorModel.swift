import Foundation

/// Compact offline-fitted 24-key posterior used by `MusicalAnalyzer`.
///
/// Provenance: fitted for SamplePanel in December 2026 with multinomial logistic regression on
/// tuning-corrected 36-bin harmonic pitch-class profiles extracted from license-compatible FSL10K
/// development rows (CC0 and CC-BY only). Training rows were circularly augmented across all 12
/// transpositions; the held-out uploader-disjoint FSL10K test split and GiantSteps were used only
/// for validation. Because augmentation makes the fitted model exactly transposition-covariant,
/// the 24 apparent model rows are rotations of one major and one minor row. Shipping those two
/// canonical rows is a mathematical equivalence transformation, not an approximation, and avoids
/// 864 redundant coefficients. No audio, external runtime, or copied model weights are included.
enum KeyPosteriorModel {
    /// Mean and scale repeat every three HPCP bins (one semitone) by transposition symmetry.
    static let meanBin: [Double] = [
        0.03916110689, 0.02201397064, 0.0221582558
    ]
    static let scaleBin: [Double] = [
        0.04981137444, 0.02359068564, 0.02298286992
    ]
    /// Intercepts collapse to the two mode values for the same reason.
    static let majorIntercept: Double = -0.4642560689
    static let minorIntercept: Double = 0.4642621868

    static let majorCoefficients: [Double] = [
        0.789052757, 0.3972105497, -0.2212512902, -0.5628210714, 0.3122430862, -0.009625117219,
        0.1129058779, -0.04765852056, -0.3432381059, -0.3946072747, -0.1411887403, 0.1883296644,
        0.5780457467, 0.1052036881, 0.1253203825, -0.1731897137, 0.05675313883, -0.3070156479,
        -0.2893338803, -0.3230772963, 0.01291034034, 0.7477850216, 0.2272728852, 0.0756611161,
        -0.6495515585, -0.04806558069, -0.05248432657, -0.1654575228, 0.125712922, -0.1746831666,
        -0.4482625406, -0.1180480115, 0.205425373, 0.2504483649, -0.003896867906, 0.3881144084
    ]
    static let minorCoefficients: [Double] = [
        1.039245503, 0.05222921312, 0.01406598704, -0.5936661427, -0.2669098556, 0.08306013302,
        0.06376153123, 0.1110691964, -0.3587305114, 0.4393427206, 0.07587126093, 0.1665722258,
        -0.2059208635, -0.5050468087, 0.2785449106, -0.1406241545, -0.1738125171, -0.2028172909,
        -0.1633531538, 0.09540916659, -0.02588180316, 0.7986004016, 0.05139817248, 0.2637162253,
        -0.1169094676, -0.1994149739, -0.3067927904, -0.9119055426, -0.1665892258, 0.004456784058,
        0.2037176783, 0.1169341366, 0.1093260779, -0.2072984814, 0.2663999506, 0.08700830281
    ]
}
