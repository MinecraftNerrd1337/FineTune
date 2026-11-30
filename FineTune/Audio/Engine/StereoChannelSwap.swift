// FineTune/Audio/Engine/StereoChannelSwap.swift

/// Swaps an output device's left and right channels: what an app sends to the left plays on
/// the right, and the other way round. For headphones, speakers or cables wired the wrong way.
/// Each output device has its own setting (`SettingsManager.isStereoSwapped(for:)`).
///
/// **RT-safety:** pure arithmetic on the buffer, no allocation, no locks.
enum StereoChannelSwap {
    /// Swaps channels `left` and `right` of `frames` interleaved frames of `channels` channels.
    /// Does nothing when they are the same channel or one is out of range (a mono device).
    @inline(__always)
    static func apply(_ samples: UnsafeMutablePointer<Float>, frames: Int, channels: Int, left: Int, right: Int) {
        guard left != right, left >= 0, right >= 0, left < channels, right < channels else { return }
        for frame in 0..<frames {
            let base = frame * channels
            let sample = samples[base + left]
            samples[base + left] = samples[base + right]
            samples[base + right] = sample
        }
    }
}
