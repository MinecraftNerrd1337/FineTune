// FineTuneTests/DeviceOutputStageTests.swift
//
// The device's own stage, shared by every render path: its left/right swap, then its correction.

import Testing
@testable import FineTune

private let boost = AutoEQProfile(
    id: "boost", name: "Boost", source: .imported, preampDB: -6,
    filters: [AutoEQFilter(type: .peaking, frequency: 1000, gainDB: 6, q: 1)])

@Suite("DeviceOutputStage — swap, then correction")
struct DeviceOutputStageTests {

    @Test("Without a correction it only swaps, and says so")
    func swapOnly() {
        var samples: [Float] = [0.5, -0.25, 0.1, 0.2]
        let corrected = samples.withUnsafeMutableBufferPointer {
            DeviceOutputStage.process(
                $0.baseAddress!, frames: 2, channels: 2, left: 0, right: 1, swapStereo: true, autoEQ: nil)
        }
        #expect(!corrected)
        #expect(samples == [-0.25, 0.5, 0.2, 0.1])
    }

    @Test("The swap comes before the correction")
    func swapBeforeCorrection() {
        let frames = 512
        var staged = [Float](repeating: 0, count: frames * 2)
        staged[0] = 0.3  // an impulse on the left only
        let stage = AutoEQProcessor(sampleRate: 48_000)
        stage.updateProfile(boost)
        let corrected = staged.withUnsafeMutableBufferPointer {
            DeviceOutputStage.process(
                $0.baseAddress!, frames: frames, channels: 2, left: 0, right: 1, swapStereo: true, autoEQ: stage)
        }

        // The same impulse on the right, corrected by a processor of its own
        var expected = [Float](repeating: 0, count: frames * 2)
        expected[1] = 0.3
        let reference = AutoEQProcessor(sampleRate: 48_000)
        reference.updateProfile(boost)
        expected.withUnsafeMutableBufferPointer {
            reference.process(input: UnsafePointer($0.baseAddress!), output: $0.baseAddress!, frameCount: frames)
        }

        #expect(corrected)
        #expect(zip(staged, expected).allSatisfy { abs($0 - $1) < 1e-6 })
    }
}
