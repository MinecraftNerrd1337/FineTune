import AudioToolbox

/// Abstraction over process tap controllers for testability.
///
/// **Threading:** The protocol surface is `@MainActor` — AudioEngine and tests
/// interact with controllers from main. The concrete class straddles main and the
/// CoreAudio HAL I/O thread, but the audio callback never goes through this
/// protocol; it reads `nonisolated(unsafe)` atomic fields directly on the concrete
/// type via a `void *` userdata pointer.
@MainActor
protocol ProcessTapControlling: AnyObject, Sendable {
    var app: AudioApp { get }
    var volume: Float { get set }
    var isMuted: Bool { get set }
    var currentDeviceVolume: Float { get set }
    var isDeviceMuted: Bool { get set }
    var audioLevel: Float { get }
    var currentDeviceUID: String? { get }
    var currentDeviceUIDs: [String] { get }
    /// Process objects Core Audio currently routes into this tap, read back from the HAL.
    /// Can differ from `app.processObjectIDs`: macOS re-attaches a relaunched app's new
    /// processes to a tap that was built for its previous launch.
    var capturedProcessObjectIDs: Set<AudioObjectID> { get }
    /// Host time of the last buffer in which the tap captured audible input, 0 before the
    /// first. Once it is set the tap carries the app, and `StartGuard` lets the app go.
    var lastCapturedAudioHostTime: UInt64 { get }

    func activate(initial: TapInitialState) throws
    func invalidate()
    func invalidateAsync() async
    func updateEQSettings(_ settings: EQSettings)
    func updateAutoEQProfile(_ profile: AutoEQProfile?)
    /// AutoEQ of one output device, for a tap that renders each of its devices separately.
    func updateAutoEQProfile(_ profile: AutoEQProfile?, for deviceUID: String)
    /// Master volume × software gain of one output device, applied to that device's buffer
    /// when the tap plays on several devices.
    func setOutputGain(_ gain: Float, for deviceUID: String)
    /// Swaps the left and right channels of one output device, in what the tap plays there.
    func setStereoSwapped(_ swapped: Bool, for deviceUID: String)
    func setAutoEQPreampEnabled(_ enabled: Bool)
    func updateLoudnessCompensation(volume: Float, enabled: Bool)
    func updateLoudnessEqualization(_ settings: LoudnessEqualizerSettings)
    func switchDevice(to newDeviceUID: String, preferredTapSourceDeviceUID: String?, sourceDeviceDead: Bool) async throws
    func updateDevices(to newDeviceUIDs: [String], preferredTapSourceDeviceUID: String?, sourceDeviceDead: Bool) async throws
    func hasRecentAudioCallback(within seconds: Double) -> Bool
    func isHealthCheckEligible(minActiveSeconds: Double) -> Bool
    func hasOutputSampleRateMismatch() -> Bool
    func prepareForOutputFormatChange()
    func cancelOutputFormatChangePreparation()

    var tapSourceDeviceUID: String? { get }
    func refreshTapSource(_ preferredDeviceUID: String?) async throws
    func recreateForOutputRateChange() async throws
}

extension ProcessTapControlling {
    /// Default for conformers without a HAL tap (test doubles): nothing captured.
    var capturedProcessObjectIDs: Set<AudioObjectID> { [] }

    /// Default for test doubles: nothing captured yet.
    var lastCapturedAudioHostTime: UInt64 { 0 }

    /// Convenience activation with default state. Production callers must pass an
    /// `initial:` populated from persisted settings — defaults leave the first audio
    /// callbacks running with no EQ/AutoEQ/Loudness and unity volume ramp.
    func activate() throws {
        try activate(initial: TapInitialState())
    }

    /// Convenience: defaults sourceDeviceDead to false.
    func switchDevice(to newDeviceUID: String, preferredTapSourceDeviceUID: String?) async throws {
        try await switchDevice(to: newDeviceUID, preferredTapSourceDeviceUID: preferredTapSourceDeviceUID, sourceDeviceDead: false)
    }

    /// Convenience: defaults sourceDeviceDead to false.
    func updateDevices(to newDeviceUIDs: [String], preferredTapSourceDeviceUID: String?) async throws {
        try await updateDevices(to: newDeviceUIDs, preferredTapSourceDeviceUID: preferredTapSourceDeviceUID, sourceDeviceDead: false)
    }

    func invalidateAsync() async {
        invalidate()
    }

    func refreshTapSource(_ preferredDeviceUID: String?) async throws {
        // Default no-op for mocks that don't override
    }

    func recreateForOutputRateChange() async throws {
        // Default no-op for mocks that don't override
    }

    func hasOutputSampleRateMismatch() -> Bool { false }

    func updateAutoEQProfile(_ profile: AutoEQProfile?, for deviceUID: String) {}

    func setOutputGain(_ gain: Float, for deviceUID: String) {}

    func setStereoSwapped(_ swapped: Bool, for deviceUID: String) {}

    func prepareForOutputFormatChange() {}

    func cancelOutputFormatChangePreparation() {}
}
