// FineTuneTests/StereoSwapTests.swift
//
// Each output device can have its left and right channels swapped. The swap happens where a
// tap writes the device's buffer, before the device's correction, in every render path: a tap
// on one device, a tap fanned out to several, a per-DAC mixer. The engine remembers it per
// device and hands it to every tap.

import Testing
import Foundation
import AppKit
import AudioToolbox
import SwiftUI
@testable import FineTune

/// A list of interleaved buffers, freed by `release()`.
private struct Buffers {
    let list: UnsafeMutableAudioBufferListPointer
    let data: [UnsafeMutablePointer<Float>]
    let frames: Int
    let channels: Int

    init(count: Int, frames: Int, channels: Int = 2) {
        self.frames = frames
        self.channels = channels
        list = AudioBufferList.allocate(maximumBuffers: count)
        var data: [UnsafeMutablePointer<Float>] = []
        for i in 0..<count {
            let samples = UnsafeMutablePointer<Float>.allocate(capacity: frames * channels)
            samples.initialize(repeating: 0, count: frames * channels)
            data.append(samples)
            list[i] = AudioBuffer(
                mNumberChannels: UInt32(channels),
                mDataByteSize: UInt32(frames * channels * MemoryLayout<Float>.size),
                mData: UnsafeMutableRawPointer(samples))
        }
        self.data = data
    }

    /// Every frame of a stereo buffer set to (left, right).
    func fill(_ buffer: Int = 0, left: Float, right: Float) {
        for frame in 0..<frames {
            data[buffer][frame * channels] = left
            data[buffer][frame * channels + 1] = right
        }
    }

    func sample(_ buffer: Int = 0, frame: Int, channel: Int) -> Float {
        data[buffer][frame * channels + channel]
    }

    func release() {
        for samples in data { samples.deallocate() }
        free(list.unsafeMutablePointer)
    }
}

private let frames = 256

private func process(_ input: Buffers, _ output: Buffers, preferred: (Int, Int) = (0, 1), swap: Bool) {
    var volume: Float = 1
    ProcessTapController.processMappedBuffers(
        inputBuffers: input.list, outputBuffers: output.list, targetVol: 1,
        crossfadeMultiplier: 1, outputGateMultiplier: 1, rampCoefficient: 1,
        preferredStereoLeft: preferred.0, preferredStereoRight: preferred.1, swapStereo: swap,
        currentVol: &volume, eqProc: nil, autoEQProc: nil,
        loudnessEqualizerProc: nil, loudnessCompensatorProc: nil)
}

@Suite("Left/right swap — render paths")
struct StereoSwapRenderTests {

    @Test("The swap exchanges the two channels and leaves the others")
    func swapsTwoChannels() {
        var samples: [Float] = [1, 2, 3, 4, 5, 6, 7, 8]
        samples.withUnsafeMutableBufferPointer {
            StereoChannelSwap.apply($0.baseAddress!, frames: 2, channels: 4, left: 1, right: 2)
        }
        #expect(samples == [1, 3, 2, 4, 5, 7, 6, 8])
    }

    @Test("A mono device or a channel out of range is left alone")
    func ignoresMonoAndOutOfRange() {
        var samples: [Float] = [1, 2, 3, 4]
        samples.withUnsafeMutableBufferPointer {
            StereoChannelSwap.apply($0.baseAddress!, frames: 4, channels: 1, left: 0, right: 0)
            StereoChannelSwap.apply($0.baseAddress!, frames: 2, channels: 2, left: 0, right: 2)
        }
        #expect(samples == [1, 2, 3, 4])
    }

    @Test("A tap on one stereo device plays the left on the right when swapped")
    func singleDevice() {
        let input = Buffers(count: 1, frames: frames)
        let output = Buffers(count: 1, frames: frames)
        defer { input.release(); output.release() }
        input.fill(left: 0.5, right: -0.25)

        process(input, output, swap: true)
        #expect(output.sample(frame: 7, channel: 0) == -0.25)
        #expect(output.sample(frame: 7, channel: 1) == 0.5)

        process(input, output, swap: false)
        #expect(output.sample(frame: 7, channel: 0) == 0.5)
        #expect(output.sample(frame: 7, channel: 1) == -0.25)
    }

    @Test("On a multichannel device the swap follows the device's stereo pair")
    func multichannelDevice() {
        let input = Buffers(count: 1, frames: frames)
        let output = Buffers(count: 1, frames: frames, channels: 4)
        defer { input.release(); output.release() }
        input.fill(left: 0.5, right: -0.25)

        process(input, output, preferred: (2, 3), swap: true)

        #expect(output.sample(frame: 3, channel: 0) == 0)
        #expect(output.sample(frame: 3, channel: 1) == 0)
        #expect(output.sample(frame: 3, channel: 2) == -0.25)
        #expect(output.sample(frame: 3, channel: 3) == 0.5)
    }

    @Test("A fanned-out tap swaps only the devices that ask for it")
    func fanOutPerDevice() throws {
        var loudness = LoudnessEqualizerSettings()
        loudness.enabled = false
        let settings = OutputFanOut.Settings(
            eqSettings: nil, autoEQPreampEnabled: true, loudnessEqualizerSettings: loudness,
            loudnessCompensationEnabled: false, loudnessVolume: 1)
        let fanOut = try #require(OutputFanOut(
            deviceUIDs: ["a", "b"], sampleRate: 48_000, settings: settings,
            autoEQProfile: { _ in nil }, gain: { _ in 1 }, initialVolume: 1,
            preferredChannels: { _ in (0, 1) }, stereoSwapped: { $0 == "a" }))
        let input = Buffers(count: 1, frames: frames)
        let output = Buffers(count: 2, frames: frames)
        defer { input.release(); output.release() }
        input.fill(left: 0.5, right: -0.25)

        func render() -> Bool {
            fanOut.render(
                inputBuffers: input.list, outputBuffers: output.list, targetVolume: 1,
                crossfadeMultiplier: 1, outputGateMultiplier: 1, rampCoefficient: 1)
        }

        #expect(render())
        #expect(output.sample(0, frame: 5, channel: 0) == -0.25)
        #expect(output.sample(1, frame: 5, channel: 0) == 0.5)

        // Changed afterwards, while it plays
        fanOut.setStereoSwapped(false, for: "a")
        fanOut.setStereoSwapped(true, for: "b")
        #expect(render())
        #expect(output.sample(0, frame: 5, channel: 0) == 0.5)
        #expect(output.sample(1, frame: 5, channel: 0) == -0.25)
    }

    @Test("A per-DAC mixer swaps the sum of its apps")
    func mixer() {
        var neutral = DeviceMixSlot.Settings()
        neutral.loudnessEqualizerSettings.enabled = false
        let slot = DeviceMixSlot(index: 0, maxFrames: 4096)
        slot.activate(settings: neutral, sampleRate: 48_000)
        slot.gatePhase = 2
        let input = Buffers(count: 1, frames: frames)
        let output = Buffers(count: 1, frames: frames)
        let scratch = UnsafeMutablePointer<Float>.allocate(capacity: 4096 * 2)
        defer { input.release(); output.release(); scratch.deallocate() }
        input.fill(left: 0.5, right: -0.25)

        let mixed = DeviceMixRenderer.render(
            inputs: input.list, outputs: output.list, slots: [slot], mix: scratch, maxFrames: 4096,
            autoEQ: nil, forceSilence: false, preferredLeft: 0, preferredRight: 1, swapStereo: true,
            rampCoefficient: 1, gateRampSamples: 1920, fadeStep: 1.0 / 2400, resumed: false, hostTime: 1000)

        #expect(mixed == 1)
        #expect(output.sample(frame: 9, channel: 0) == -0.25)
        #expect(output.sample(frame: 9, channel: 1) == 0.5)
    }
}

// MARK: - Engine and settings

@MainActor
private final class TapLog {
    var all: [RecordingProcessTapController] = []

    func last(forPID pid: pid_t) -> RecordingProcessTapController? {
        all.last { $0.app.id == pid }
    }
}

@MainActor
private struct Fixture {
    let engine: AudioEngine
    let settings: SettingsManager
    let directory: URL
    let deviceA: AudioDevice
    let deviceB: AudioDevice
    let log: TapLog
}

@MainActor
private func makeApp(pid: pid_t) -> AudioApp {
    AudioApp(
        id: pid,
        processObjectIDs: [],
        name: "Player \(pid)",
        icon: NSImage(),
        bundleID: "com.test.stereo-swap.\(pid)"
    )
}

@MainActor
private func makeFixture(apps: [AudioApp]) -> Fixture {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let settings = SettingsManager(directory: directory)

    let deviceMonitor = MockAudioDeviceMonitor()
    let deviceA = AudioDevice(id: AudioDeviceID(86), uid: "uid-swap-a", name: "DAC A", icon: nil, supportsAutoEQ: false)
    let deviceB = AudioDevice(id: AudioDeviceID(87), uid: "uid-swap-b", name: "DAC B", icon: nil, supportsAutoEQ: false)
    deviceMonitor.addOutputDevice(deviceA)
    deviceMonitor.addOutputDevice(deviceB)

    let processMonitor = StubProcessMonitor()
    processMonitor.activeApps = apps

    let log = TapLog()
    let permission = AudioRecordingPermission()
    permission.status = .authorized

    let engine = AudioEngine(
        permission: permission,
        settingsManager: settings,
        autoEQProfileManager: AutoEQProfileManager(),
        deviceProvider: deviceMonitor,
        processMonitor: processMonitor,
        deviceVolumeMonitor: MockDeviceVolumeProviding(deviceMonitor: deviceMonitor),
        tapFactory: { app, uids, _ in
            let tap = RecordingProcessTapController(app: app, deviceUIDs: uids)
            log.all.append(tap)
            return tap
        },
        startMonitorsAutomatically: false
    )

    return Fixture(engine: engine, settings: settings, directory: directory,
                   deviceA: deviceA, deviceB: deviceB, log: log)
}

@Suite("Left/right swap — per device, in every tap")
@MainActor
struct StereoSwapEngineTests {

    @Test("Swapping a device reaches the taps playing on it, and back")
    func reachesTap() throws {
        let app = makeApp(pid: 1000)
        let fix = makeFixture(apps: [app])
        fix.engine.setDevice(for: app, deviceUID: fix.deviceA.uid)
        let tap = try #require(fix.log.last(forPID: 1000))
        #expect(tap.stereoSwappedByDevice[fix.deviceA.uid] == false)

        fix.engine.setStereoSwapped(true, for: fix.deviceA.uid)
        #expect(tap.stereoSwappedByDevice[fix.deviceA.uid] == true)
        #expect(fix.engine.isStereoSwapped(for: fix.deviceA.uid))
        #expect(!fix.engine.isStereoSwapped(for: fix.deviceB.uid))

        fix.engine.setStereoSwapped(false, for: fix.deviceA.uid)
        #expect(tap.stereoSwappedByDevice[fix.deviceA.uid] == false)
    }

    @Test("A tap created on a swapped device starts swapped")
    func newTapStartsSwapped() throws {
        let app = makeApp(pid: 1000)
        let fix = makeFixture(apps: [app])
        fix.engine.setStereoSwapped(true, for: fix.deviceB.uid)

        fix.engine.setDevice(for: app, deviceUID: fix.deviceB.uid)
        let tap = try #require(fix.log.last(forPID: 1000))

        #expect(tap.stereoSwappedByDevice[fix.deviceB.uid] == true)
    }

    @Test("The swap is remembered per device across launches")
    func persisted() {
        let fix = makeFixture(apps: [])
        fix.engine.setStereoSwapped(true, for: fix.deviceA.uid)
        fix.settings.flushSync()

        let reloaded = SettingsManager(directory: fix.directory)
        #expect(reloaded.isStereoSwapped(for: fix.deviceA.uid))
        #expect(!reloaded.isStereoSwapped(for: fix.deviceB.uid))
    }

    @Test("Settings saved before the swap existed load with nothing swapped")
    func olderSettings() throws {
        let json = Data(#"{"version": 12}"#.utf8)
        let decoded = try JSONDecoder().decode(SettingsManager.Settings.self, from: json)
        #expect(decoded.stereoSwappedDeviceUIDs.isEmpty)
    }

    @Test("The device sheet's switch reports the new state")
    func sheetBinding() {
        var reported: [Bool] = []
        let binding = DeviceDetailSheet.stereoSwapBinding(isOn: false) { reported.append($0) }
        #expect(binding.wrappedValue == false)
        binding.wrappedValue = true
        #expect(reported == [true])
    }
}
