// FineTune/Audio/AutoEQ/Fitting/AutoEQFitProblem.swift
import Foundation

/// A band as the fitter sees it.
///
/// The fitter moves ln(frequency), the gain in dB and the bandwidth in octaves rather than the
/// frequency and Q: the error of the curve changes much more evenly with these, which keeps the
/// problem well conditioned. This parameterisation, and the fit of all bands together against
/// the error of the whole cascade, follow the AutoEQ optimiser of PEQdB (autoeq.c,
/// LGPL-3.0-or-later, © PEQdB Inc.).
nonisolated struct AutoEQFitBand: Equatable, Sendable {
    var type: AutoEQFilter.FilterType
    /// ln of the centre frequency in Hz.
    var logFrequency: Double
    var gainDB: Double
    /// Bandwidth in octaves (see `q(bandwidth:)`).
    var bandwidth: Double

    init(type: AutoEQFilter.FilterType, logFrequency: Double, gainDB: Double, bandwidth: Double) {
        self.type = type
        self.logFrequency = logFrequency
        self.gainDB = gainDB
        self.bandwidth = bandwidth
    }

    init(_ filter: AutoEQFilter) {
        self.init(
            type: filter.type, logFrequency: log(filter.frequency), gainDB: Double(filter.gainDB),
            bandwidth: Self.bandwidth(q: filter.q))
    }

    var filter: AutoEQFilter {
        AutoEQFilter(type: type, frequency: exp(logFrequency), gainDB: Float(gainDB), q: Self.q(bandwidth: bandwidth))
    }

    /// Q of a band `bandwidth` octaves wide (RBJ cookbook definition, as for AutoEQ).
    static func q(bandwidth: Double) -> Double {
        0.5 / sinh(0.5 * M_LN2 * bandwidth)
    }

    static func bandwidth(q: Double) -> Double {
        2 / M_LN2 * asinh(0.5 / q)
    }
}

/// Bands and overall level being fitted: the curve is `levelDB` plus the sum of the bands in dB.
nonisolated struct AutoEQFitState: Equatable, Sendable {
    var types: [AutoEQFilter.FilterType]
    /// Three per band: ln(frequency), gain in dB, bandwidth in octaves.
    var parameters: [Double]
    var levelDB: Double

    init(bands: [AutoEQFitBand] = [], levelDB: Double = 0) {
        types = bands.map(\.type)
        parameters = []
        parameters.reserveCapacity(bands.count * 3)
        for band in bands {
            parameters.append(band.logFrequency)
            parameters.append(band.gainDB)
            parameters.append(band.bandwidth)
        }
        self.levelDB = levelDB
    }

    var count: Int { types.count }

    var bands: [AutoEQFitBand] {
        types.indices.map { index in
            AutoEQFitBand(
                type: types[index], logFrequency: parameters[3 * index], gainDB: parameters[3 * index + 1],
                bandwidth: parameters[3 * index + 2])
        }
    }

    mutating func append(_ band: AutoEQFitBand) {
        types.append(band.type)
        parameters.append(band.logFrequency)
        parameters.append(band.gainDB)
        parameters.append(band.bandwidth)
    }

    mutating func remove(at index: Int) {
        types.remove(at: index)
        parameters.removeSubrange((3 * index)..<(3 * index + 3))
    }
}

/// How a fit may use low and high shelves.
///
/// A true shelf raises or lowers one end of the range: a low shelf in the bass, a high shelf in
/// the treble, with a gentle slope. The fitter could otherwise use shelves as tricks: a steep
/// shelf (high Q) overshoots into a bump next to its corner, two opposite shelves make a
/// bell, and a shelf in the middle of the range tilts half of it to follow one detail. With
/// `keepsTrueShelves`, the fit holds no such shelf.
nonisolated struct AutoEQShelfRules: Equatable, Sendable {
    enum Use: String, CaseIterable, Sendable {
        /// The fit may use a low shelf, a high shelf, both or neither, whichever follows the
        /// curve best.
        case allow
        /// The fit holds a low and a high shelf, as PEQdB's optimiser does (two bands at least).
        case force
        /// Peaking bands only.
        case forbid
    }

    var use: Use = .allow
    /// A low shelf in the bass and a high shelf in the treble, one of each at most, with no more
    /// than a slight bump (Q from `shelfQRange`). Off, shelves go anywhere, as many as the fit takes (force then
    /// still holds one of each).
    var keepsTrueShelves = true

    /// Highest corner frequency of a true low shelf.
    static let lowShelfMaxFrequency = 250.0
    /// Lowest corner frequency of a true high shelf.
    static let highShelfMinFrequency = 4_000.0
    /// Q of a true shelf, from PEQdB's lowest, whose slope still ends within a few octaves, to
    /// 1.5, as PEQdB's fits often reach. Up to 1/√2 a shelf has no bump; above, its slope gets
    /// steeper and it overshoots its gain next to the corner and dips on the other side, by
    /// about 7% of its gain at Q 1 and 27% at Q 1.5 (1.6 dB for a 6 dB shelf). Beyond that the
    /// bump becomes a bell of its own.
    static let shelfQRange: ClosedRange<Double> = 0.4...1.5

    /// True shelves where they help, as a conversion uses them by default.
    static let trueShelves = AutoEQShelfRules()
    /// Shelves of any shape, anywhere. Moving bands to another base rate keeps them as they are.
    static let unrestricted = AutoEQShelfRules(use: .allow, keepsTrueShelves: false)
    /// Peaking bands only.
    static let none = AutoEQShelfRules(use: .forbid)
}

/// What a fit aims for: a curve in dB on a frequency grid, and the limits of the bands.
nonisolated struct AutoEQFitProblem: Sendable {
    /// Grid frequencies in Hz, rising (a log-spaced grid works best).
    let frequencies: [Double]
    /// Curve to follow at each grid frequency, in dB.
    let target: [Double]
    /// Rate the bands are designed for (their cookbook biquads at that rate, see
    /// `BiquadMath.intendedMagnitudeSquared`), or nil for the analog prototypes.
    let baseRate: Double?
    let frequencyRange: ClosedRange<Double>
    let qRange: ClosedRange<Double>
    let maxGainDB: Double
    /// Whether the fit may use low and high shelves, and where.
    let shelfRules: AutoEQShelfRules

    init(
        frequencies: [Double], target: [Double], baseRate: Double?,
        frequencyRange: ClosedRange<Double> = 20...20_000, qRange: ClosedRange<Double> = 0.18...10,
        maxGainDB: Double = Double(AutoEQFilter.gainRange.upperBound), shelfRules: AutoEQShelfRules = .unrestricted
    ) {
        precondition(frequencies.count == target.count && frequencies.count >= 8, "A fit needs a curve on a grid")
        self.frequencies = frequencies
        self.target = target
        self.baseRate = baseRate.flatMap { $0 > 0 ? $0 : nil }
        self.frequencyRange = frequencyRange
        self.qRange = qRange
        self.maxGainDB = maxGainDB
        self.shelfRules = shelfRules
    }

    /// Whether the structure search may add shelves and turn bands into shelves as it likes:
    /// shelves allowed with no true-shelf rule.
    var allowsFreeShelves: Bool { shelfRules.use == .allow && !shelfRules.keepsTrueShelves }

    /// The sets of shelves a fit may hold, each fitted on its own with peaking bands for the
    /// rest (see `AutoEQCurveFitter.fit`): with true shelves allowed, none, a low shelf, a high
    /// shelf or both.
    var shelfStructures: [[AutoEQFilter.FilterType]] {
        switch shelfRules.use {
        case .forbid: [[]]
        case .force: [[.lowShelf, .highShelf]]
        case .allow: shelfRules.keepsTrueShelves ? [[], [.lowShelf], [.highShelf], [.lowShelf, .highShelf]] : [[]]
        }
    }

    /// Lowest and highest ln(frequency) of a band. A band must stay below the base rate's
    /// Nyquist frequency, where its cookbook biquad stops existing.
    var logFrequencyBounds: (low: Double, high: Double) {
        var high = frequencyRange.upperBound
        if let baseRate { high = min(high, 0.49 * baseRate) }
        let low = min(frequencyRange.lowerBound, high)
        return (log(low), log(high))
    }

    /// Lowest and highest ln(frequency) of a band of `type`: a true low shelf stays in the
    /// bass, a true high shelf in the treble.
    func logFrequencyBounds(for type: AutoEQFilter.FilterType) -> (low: Double, high: Double) {
        let bounds = logFrequencyBounds
        guard shelfRules.keepsTrueShelves else { return bounds }
        switch type {
        case .peaking:
            return bounds
        case .lowShelf:
            return (bounds.low, min(max(log(AutoEQShelfRules.lowShelfMaxFrequency), bounds.low), bounds.high))
        case .highShelf:
            return (min(max(log(AutoEQShelfRules.highShelfMinFrequency), bounds.low), bounds.high), bounds.high)
        }
    }

    /// Narrowest and widest bandwidth in octaves (from the highest and lowest Q).
    var bandwidthBounds: (low: Double, high: Double) {
        (AutoEQFitBand.bandwidth(q: qRange.upperBound), AutoEQFitBand.bandwidth(q: qRange.lowerBound))
    }

    /// Narrowest and widest bandwidth of a band of `type`: a true shelf keeps its bump slight.
    func bandwidthBounds(for type: AutoEQFilter.FilterType) -> (low: Double, high: Double) {
        guard type != .peaking, shelfRules.keepsTrueShelves else { return bandwidthBounds }
        let shelfQ = AutoEQShelfRules.shelfQRange
        let highestQ = max(min(qRange.upperBound, shelfQ.upperBound), qRange.lowerBound)
        let lowestQ = min(max(qRange.lowerBound, shelfQ.lowerBound), highestQ)
        return (AutoEQFitBand.bandwidth(q: highestQ), AutoEQFitBand.bandwidth(q: lowestQ))
    }

    /// The types the structure search may turn a band into.
    var allowedTypes: [AutoEQFilter.FilterType] {
        allowsFreeShelves ? [.peaking, .lowShelf, .highShelf] : [.peaking]
    }
}
