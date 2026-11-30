// FineTune/Audio/Engine/DeviceOutputStage.swift

/// What FineTune does to an output device's own signal, the same in every render path: a tap
/// on one device and each lane of a fanned-out tap (`ProcessTapController.processMappedBuffers`),
/// and the sum of a per-DAC mixer (`DeviceMixRenderer`). A per-device effect added here reaches
/// all three.
///
/// In order: the device's left/right swap, then its headphone correction, so that each of its
/// drivers keeps its own correction. Gains and the limiter stay with each path: they depend on
/// what the path did before.
///
/// **RT-safety:** called on the HAL I/O thread; no allocation, no locks.
enum DeviceOutputStage {
    /// Runs the stage in place on `frames` interleaved frames of `channels` channels.
    /// - Parameters:
    ///   - left: the device's left channel (its preferred stereo pair on a multichannel device).
    ///   - autoEQ: nil where the correction can't run (it takes stereo only).
    /// - Returns: whether the correction ran, which can take samples above unity.
    @inline(__always)
    @discardableResult
    static func process(
        _ samples: UnsafeMutablePointer<Float>,
        frames: Int,
        channels: Int,
        left: Int,
        right: Int,
        swapStereo: Bool,
        autoEQ: AutoEQProcessor?
    ) -> Bool {
        if swapStereo {
            StereoChannelSwap.apply(samples, frames: frames, channels: channels, left: left, right: right)
        }
        guard let autoEQ, autoEQ.isEnabled else { return false }
        autoEQ.process(input: samples, output: samples, frameCount: frames)
        return true
    }
}
