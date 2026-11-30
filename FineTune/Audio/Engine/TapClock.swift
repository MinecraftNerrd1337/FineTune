// FineTune/Audio/Engine/TapClock.swift
import AudioToolbox

/// Which clock one of FineTune's aggregates runs on, and whether its taps must be resampled to it.
///
/// A process tap delivers an app's audio at the pace of the device the app really plays on
/// (usually the default output), whatever devices the aggregate itself plays on. When that
/// device is not on the aggregate's clock, the two drift apart by a few tens of ppm and the
/// tap's buffer slips now and then, a click every few minutes, unless the aggregate resamples
/// the tap to its clock (drift compensation). On the same clock, resampling only adds error:
/// with Bluetooth, whose clock is estimated, it crackles rhythmically.
///
/// So the aggregate takes as its clock the device the app plays on whenever it is one of its
/// outputs (the tap then needs no resampling at all), and resamples the tap only when the two
/// clocks differ.
nonisolated enum TapClock {

    /// The device a tap's audio comes from, as far as its clock goes.
    struct Source: Equatable {
        let uid: String
        /// `kAudioDevicePropertyClockDomain`; nil or 0 when the device doesn't say.
        let clockDomain: UInt32?
        let isVirtual: Bool
        /// A device macOS hides carries the audio of a visible device it belongs to, on that
        /// device's hardware: AirPods Max on a cable play through a hidden USB device while the
        /// visible device stays the Bluetooth one.
        var isHidden = false
        /// `kAudioDevicePropertyRelatedDevices`: the devices of the same hardware.
        var relatedUIDs: [String] = []
    }

    // MARK: - Decisions

    /// The aggregate's clock among its sub-devices: the device the app plays on when it is one
    /// of them, else the main device of a user aggregate being played on (a Multi-Output
    /// Device's choice in Audio MIDI Setup), else the first device that isn't Bluetooth (the
    /// steadiest clock), else the first.
    static func clockDevice(
        subDeviceUIDs: [String],
        sourceUID: String?,
        preferredUIDs: [String],
        isBluetooth: (String) -> Bool
    ) -> String {
        precondition(!subDeviceUIDs.isEmpty, "Must have at least one sub-device")
        if let sourceUID, subDeviceUIDs.contains(sourceUID) { return sourceUID }
        if let preferred = preferredUIDs.first(where: { subDeviceUIDs.contains($0) }) { return preferred }
        return subDeviceUIDs.first { !isBluetooth($0) } ?? subDeviceUIDs[0]
    }

    /// Whether the aggregate must resample a tap from `source` to its clock device.
    /// - Parameters:
    ///   - source: nil when the device the app plays on is unknown: compensated unless the clock
    ///     is Bluetooth, the rule FineTune followed before it knew the source.
    ///   - clockDomain: the clock device's `kAudioDevicePropertyClockDomain`.
    static func needsDriftCompensation(
        source: Source?,
        clockUID: String,
        clockDomain: UInt32?,
        clockIsBluetooth: Bool
    ) -> Bool {
        guard let source else { return !clockIsBluetooth }
        // A virtual device delivers in bursts, which compensation would take for drift
        if source.isVirtual { return false }
        if source.uid == clockUID { return false }
        // The same hardware under another device: one clock, whatever the domains say
        if source.isHidden || source.relatedUIDs.contains(clockUID) { return false }
        if let sourceDomain = source.clockDomain, sourceDomain != 0, sourceDomain == clockDomain { return false }
        return true
    }

    // MARK: - Reading the HAL

    /// The output device Core Audio lists for the first of `processes` that plays somewhere.
    static func outputDevice(ofProcesses processes: [AudioObjectID]) -> AudioDeviceID? {
        for process in processes {
            let devices = (try? process.readArray(
                kAudioProcessPropertyDevices, scope: .output, defaultValue: AudioDeviceID.unknown
            )) ?? []
            if let device = devices.first(where: { $0.isValid }) { return device }
        }
        return nil
    }

    static func defaultOutputDevice() -> AudioDeviceID? {
        guard let device = try? AudioDeviceID.readDefaultOutputDevice(), device.isValid else { return nil }
        return device
    }

    /// The clock source of a device. A user aggregate runs on its main sub-device's clock.
    static func source(of device: AudioDeviceID) -> Source? {
        guard device.isValid else { return nil }
        if let mainUID = device.aggregateMainSubDeviceUID(), let main = deviceID(forUID: mainUID) {
            return describe(main, uid: mainUID)
        }
        guard let uid = try? device.readDeviceUID() else { return nil }
        return describe(device, uid: uid)
    }

    private static func describe(_ device: AudioDeviceID, uid: String) -> Source {
        let related = (try? device.readArray(
            kAudioDevicePropertyRelatedDevices, defaultValue: AudioDeviceID.unknown
        )) ?? []
        return Source(
            uid: uid,
            clockDomain: device.clockDomain(),
            isVirtual: device.isVirtualDevice(),
            isHidden: device.isHidden(),
            relatedUIDs: related.filter { $0 != device }.compactMap { try? $0.readDeviceUID() }
        )
    }

    /// Any device by UID, hidden ones included (a hidden device can carry an app's audio, as the
    /// USB device of AirPods Max on a cable does).
    static func deviceID(forUID uid: String) -> AudioDeviceID? {
        guard let devices = try? AudioObjectID.readDeviceList() else { return nil }
        return devices.first { (try? $0.readDeviceUID()) == uid }
    }
}
