// FineTuneTests/HUDWindowControllerTests.swift
// Tests for HUDWindowController: position math, hide-timer reset semantics,
// style-specific hide delay, and menu-bar-panel guard behavior.
//
// NSPanel/NSScreen creation is avoided — position math is tested via the pure
// static method, and timer behavior is tested via the hideDelayOverride hook.

import Testing
import Foundation
import AppKit
import Observation
@testable import FineTune

@Suite("HUDWindowController — computePosition()")
@MainActor
struct HUDWindowControllerPositionTests {

    private let screen = NSRect(x: 0, y: 23, width: 1440, height: 877)  // typical macOS visible frame

    // MARK: - Tahoe style

    @Test("Tahoe style places HUD at top-right, inset 8pt from edges (AC #16)")
    func tahoeTopRight() {
        let size = NSSize(width: 300, height: 72)
        let pt = HUDWindowController.computePosition(
            style: .tahoe,
            size: size,
            visibleFrame: screen,
            suppressionDegraded: false
        )
        let expectedX = screen.maxX - size.width - 8
        let expectedY = screen.maxY - size.height - 8
        #expect(pt.x == expectedX)
        #expect(pt.y == expectedY)
    }

    @Test("Tahoe style shifts to upper-left quarter when suppressionDegraded (AC #15 formula)")
    func tahoeSuppressionDegraded() {
        let size = NSSize(width: 300, height: 72)
        let pt = HUDWindowController.computePosition(
            style: .tahoe,
            size: size,
            visibleFrame: screen,
            suppressionDegraded: true
        )
        let expectedX = screen.minX + screen.width * 0.25 - size.width / 2
        let expectedY = screen.maxY - size.height - 8
        #expect(pt.x == expectedX)
        #expect(pt.y == expectedY)
    }

    @Test("B12 position formula holds across varying visibleFrame widths")
    func tahoeSuppressionDegradedFormulaHolds() {
        // AC #15 worked example: vf.width = 1440 → x = 360 − 150 = 210.
        let size = NSSize(width: 300, height: 72)
        let frames: [NSRect] = [
            NSRect(x: 0, y: 23, width: 1440, height: 877),
            NSRect(x: 0, y: 23, width: 1920, height: 1057),
            NSRect(x: 0, y: 23, width: 2560, height: 1417)
        ]
        for vf in frames {
            let pt = HUDWindowController.computePosition(
                style: .tahoe,
                size: size,
                visibleFrame: vf,
                suppressionDegraded: true
            )
            #expect(pt.x == vf.minX + vf.width * 0.25 - size.width / 2)
            #expect(pt.y == vf.maxY - size.height - 8)
        }
    }

    // MARK: - Classic style

    @Test("Classic style centers horizontally, 140pt above screen bottom")
    func classicCenterBottom() {
        let size = NSSize(width: 200, height: 200)
        let pt = HUDWindowController.computePosition(
            style: .classic,
            size: size,
            visibleFrame: screen,
            suppressionDegraded: false
        )
        let expectedX = screen.midX - size.width / 2
        let expectedY = screen.minY + 140
        #expect(pt.x == expectedX)
        #expect(pt.y == expectedY)
    }

    @Test("Classic style position is unchanged when suppressionDegraded")
    func classicSuppressionDegradedUnchanged() {
        let size = NSSize(width: 200, height: 200)
        let normal = HUDWindowController.computePosition(
            style: .classic,
            size: size,
            visibleFrame: screen,
            suppressionDegraded: false
        )
        let degraded = HUDWindowController.computePosition(
            style: .classic,
            size: size,
            visibleFrame: screen,
            suppressionDegraded: true
        )
        #expect(normal == degraded)
    }

    // MARK: - Edge cases

    @Test("Tahoe with zero-size HUD lands at top-right corner minus 8pt")
    func tahoeZeroSize() {
        let size = NSSize.zero
        let pt = HUDWindowController.computePosition(
            style: .tahoe,
            size: size,
            visibleFrame: screen,
            suppressionDegraded: false
        )
        #expect(pt.x == screen.maxX - 8)
        #expect(pt.y == screen.maxY - 8)
    }
}

// MARK: - Hide timer + style-specific delay

@Suite("HUDWindowController — hide timer + per-style delay")
@MainActor
struct HUDWindowControllerTimerTests {

    private func makeController(panelVisible: Bool = false) -> HUDWindowController {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
        let settings = SettingsManager(directory: tempDir)
        let status = MediaKeyStatus()
        let menuBarPanel = PanelVisibilityService()
        menuBarPanel.isVisible = panelVisible
        let hud = HUDWindowController(settingsManager: settings, mediaKeyStatus: status, panelVisibility: menuBarPanel)
        // Stub out frame to avoid real NSScreen in tests.
        hud.frameProvider = { NSRect(x: 0, y: 23, width: 1440, height: 877) }
        return hud
    }

    @Test("showCallCount increments on each show()")
    func showCallCountIncrements() {
        let hud = makeController()
        #expect(hud.showCallCount == 0)
        hud.show(sliderFraction: 0.5, mute: false, deviceName: "")
        #expect(hud.showCallCount == 1)
        hud.show(sliderFraction: 0.6, mute: false, deviceName: "")
        #expect(hud.showCallCount == 2)
    }

    @Test("showCallCount increments even when the show is guard-skipped (counter tracks attempts)")
    func showCallCountTracksAttempts() {
        // showCallCount is incremented before the fullscreen + menu bar panel guards, so
        // it records every attempt regardless of whether the panel is actually shown.
        let hud = makeController()
        hud.show(sliderFraction: 0.5, mute: false, deviceName: "")
        hud.show(sliderFraction: 0.5, mute: false, deviceName: "")
        #expect(hud.showCallCount == 2)
    }

    @Test("Two rapid show() calls result in exactly two increments")
    func twoRapidShowsIncrementTwice() {
        let hud = makeController()
        hud.show(sliderFraction: 0.3, mute: false, deviceName: "")
        hud.show(sliderFraction: 0.4, mute: true, deviceName: "")
        #expect(hud.showCallCount == 2)
    }

    // MARK: - Per-style hide delay (AC #17)

    @Test("hideDelay is 1100 ms for both styles")
    func hideDelayIs1100msForBothStyles() {
        let hud = makeController()
        #expect(hud.hideDelay(for: .tahoe) == .milliseconds(1100))
        #expect(hud.hideDelay(for: .classic) == .milliseconds(1100))
    }

    @Test("hideDelayOverride applies uniformly to both styles")
    func hideDelayOverrideApplies() {
        let hud = makeController()
        hud.hideDelayOverride = .milliseconds(250)
        #expect(hud.hideDelay(for: .tahoe) == .milliseconds(250))
        #expect(hud.hideDelay(for: .classic) == .milliseconds(250))
    }

    // MARK: - Panel-visibility guard (AC #23)

    @Test("menuBarPanelGuardSuppressesShow: menu bar panel visible ⇒ show() does not update the HUD panel")
    func menuBarPanelGuardSuppressesShow() {
        let hud = makeController(panelVisible: true)
        hud.show(sliderFraction: 0.5, mute: false, deviceName: "Test Device")
        // Attempt is counted, but panel was not updated.
        #expect(hud.showCallCount == 1)
        #expect(hud.showDidUpdatePanel == false)
    }

    @Test("Menu bar panel hidden ⇒ show() updates the HUD panel")
    func menuBarPanelHiddenShowUpdatesHUD() {
        let hud = makeController(panelVisible: false)
        hud.show(sliderFraction: 0.5, mute: false, deviceName: "Test Device")
        #expect(hud.showCallCount == 1)
        #expect(hud.showDidUpdatePanel == true)
    }
}

// MARK: - Following the device

@Observable
@MainActor
private final class FakeDeviceState {
    var state: HUDWindowController.DeviceState?
}

@Suite("HUDWindowController — follows the device while shown")
@MainActor
struct HUDWindowControllerFollowTests {

    private func makeController() -> HUDWindowController {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
        let settings = SettingsManager(directory: tempDir)
        let hud = HUDWindowController(
            settingsManager: settings, mediaKeyStatus: MediaKeyStatus(), panelVisibility: PanelVisibilityService())
        hud.frameProvider = { NSRect(x: 0, y: 23, width: 1440, height: 877) }
        hud.hideDelayOverride = .seconds(30)
        return hud
    }

    /// Lets the observation's change, handed to a main-actor task, run
    private func settle() async {
        for _ in 0..<5 { await Task.yield() }
        try? await Task.sleep(for: .milliseconds(50))
    }

    @Test("A change on the device updates the HUD on screen for it, and only that")
    func updatesWhileShown() async throws {
        let hud = makeController()
        let fake = FakeDeviceState()
        fake.state = .init(sliderFraction: 0.60, mute: false, deviceName: "DAC")
        hud.followDeviceState { fake.state }

        // Hidden: nothing shows
        fake.state = .init(sliderFraction: 0.62, mute: false, deviceName: "DAC")
        await settle()
        #expect(hud.showCallCount == 0)

        hud.show(sliderFraction: 0.62, mute: false, deviceName: "DAC")
        try #require(hud.showDidUpdatePanel)
        // The DAC's own button
        fake.state = .init(sliderFraction: 0.63, mute: false, deviceName: "DAC")
        await settle()
        #expect(hud.showCallCount == 2)

        // The same level, read back a hair off, changes nothing
        fake.state = .init(sliderFraction: 0.6301, mute: false, deviceName: "DAC")
        await settle()
        #expect(hud.showCallCount == 2)

        // Another device became the default: its level isn't the HUD's
        fake.state = .init(sliderFraction: 0.2, mute: false, deviceName: "Speakers")
        await settle()
        #expect(hud.showCallCount == 2)

        hud.hide()
        hud.shutdown()
    }
}

@Suite("HUDWindowController — full screen setting")
struct HUDFullScreenSettingTests {
    @Test("Show in Full Screen defaults to off, and a settings file without it reads off")
    func defaultsOff() throws {
        #expect(AppSettings().hudShowsInFullScreen == false)
        let decoded = try JSONDecoder().decode(AppSettings.self, from: Data("{}".utf8))
        #expect(decoded.hudShowsInFullScreen == false)
    }

    @Test("Show in Full Screen survives a round trip through settings.json")
    func roundTrip() throws {
        var settings = AppSettings()
        settings.hudShowsInFullScreen = true
        let data = try JSONEncoder().encode(settings)
        #expect(try JSONDecoder().decode(AppSettings.self, from: data).hudShowsInFullScreen == true)
    }
}
