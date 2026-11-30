// FineTuneTests/DockQuitTests.swift
//
// The Dock's Quit closes FineTune's windows, like ⌘Q, while one is open. Everything else that
// asks FineTune to quit still quits.

import Testing
@testable import FineTune

@Suite("Dock Quit — closes the windows like ⌘Q")
struct DockQuitTests {

    @Test("The Dock's Quit with a window open closes the windows")
    func dockQuitClosesWindows() {
        #expect(ActivationPolicyController.closesWindowsInsteadOfQuitting(
            isQuitEvent: true, hasQuitReason: false, hasAppWindows: true))
    }

    @Test("A quit event with no window open quits (no Dock icon then)")
    func noWindowQuits() {
        #expect(!ActivationPolicyController.closesWindowsInsteadOfQuitting(
            isQuitEvent: true, hasQuitReason: false, hasAppWindows: false))
    }

    @Test("Logout, restart and shutdown quit")
    func systemQuitQuits() {
        #expect(!ActivationPolicyController.closesWindowsInsteadOfQuitting(
            isQuitEvent: true, hasQuitReason: true, hasAppWindows: true))
    }

    @Test("The panel's Quit button and an update's relaunch quit")
    func directTerminateQuits() {
        #expect(!ActivationPolicyController.closesWindowsInsteadOfQuitting(
            isQuitEvent: false, hasQuitReason: false, hasAppWindows: true))
    }
}
