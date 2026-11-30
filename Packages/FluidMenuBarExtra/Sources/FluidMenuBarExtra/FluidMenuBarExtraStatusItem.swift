//
//  FluidMenuBarExtraStatusItem.swift
//  FluidMenuBarExtra
//
//  Created by Lukas Romsicki on 2022-12-17.
//  Copyright © 2022 Lukas Romsicki.
//

import AppKit
import os
import SwiftUI

/// An individual element displayed in the system menu bar that displays a window
/// when triggered.
final class FluidMenuBarExtraStatusItem: NSObject, NSWindowDelegate {
    let window: NSWindow
    var menu: NSMenu?
    @objc private let statusItem: NSStatusItem
    private var statusItemVisibilityObservation: NSKeyValueObservation? = nil

    private var localEventMonitor: EventMonitor?
    private var globalEventMonitor: EventMonitor?

    /// Whether the status item was told the window is being presented from it
    private var isPresenting = false

    /// From the start of the fade out until the window is ordered out
    private var isClosing = false

    /// While the presentation restarts for a focus change, which moves the focus itself
    private var isRestarting = false

    var alignment: PopUpAlignment
    var screenClippingBehaviour: ScreenClippingBehaviour {
        didSet {
            setWindowFrame(animate: true)
        }
    }

    @Binding private var isInserted: Bool

    enum Image {
        case named(String)
        case systemNamed(String)
        case direct(NSImage)
        case none

        func asNSImage(accessibilityDescription: String) -> NSImage? {
            switch self {
            case .named(let name):
                return NSImage(named: name)
            case .systemNamed(let name):
                return NSImage(systemSymbolName: name,
                               accessibilityDescription: accessibilityDescription)
            case .direct(let image):
                return image
            case .none:
                return nil
            }
        }
    }

    init<Content: View>(title: String,
                        image: Image = .none,
                        isInserted foo: Binding<Bool> = .constant(true),
                        window: FluidMenuBarExtraWindow<Content>,
                        menu: NSMenu? = nil,
                        alignment: PopUpAlignment = .left,
                        screenClippingBehaviour: ScreenClippingBehaviour = .reverseAlignment) {
        self._isInserted = foo
        self.window = window
        self.menu = menu

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem.behavior = .removalAllowed
        statusItem.isVisible = foo.wrappedValue
        statusItem.button?.setAccessibilityTitle(title)

        if let image = image.asNSImage(accessibilityDescription: title) {
            statusItem.button?.image = image
        } else {
            statusItem.button?.title = title
        }

        self.alignment = alignment
        self.screenClippingBehaviour = screenClippingBehaviour
        
        super.init()

        assert(nil == window.statusItem)
        window.statusItem = self
        // The status item is created and driven on the main thread.
        MainActor.assumeIsolated {
            FluidMenuBarExtraBehavior.current = self
        }

        statusItemVisibilityObservation = observe(\.statusItem.isVisible, options: .new) {
            [weak self] _, change in
            guard let newValue = change.newValue else { return }
            self?.isInserted = newValue
        }

        localEventMonitor = LocalEventMonitor(mask: [.leftMouseDown, .rightMouseDown]) { [weak self] event in
            if let self,
               let button = self.statusItem.button,
               event.window == button.window
            {
                switch (event.type, self.menu, event.modifierFlags.contains(.control)) {
                case (.leftMouseDown, _, false):
                    fallthrough
                case (_, nil, _):
                    if !event.modifierFlags.contains(.command) {
                        self.didPressStatusBarButton(button)
                        return nil
                    }

                case (_, let menu?, true):
                    fallthrough
                case (.rightMouseDown, let menu?, _):
                    menu.popUp(positioning: nil, at: CGPoint(x: 0, y: button.bounds.maxY + 5), in: button)
                    return nil

                default:
                    break
                }
            }

            return event
        }

        globalEventMonitor = GlobalEventMonitor(mask: [.leftMouseDown, .rightMouseDown]) { [weak self] event in
            if let window = self?.window, window.isKeyWindow {
                // Resign key window status if a external non-activating event is triggered,
                // such as other system status bar menus.
                window.resignKey()
            }
        }

        window.delegate = self
        localEventMonitor?.start()

        // Another app's menu bar item takes the highlight without telling this one, and gives it
        // back to nobody when it closes. These are the moments the highlight is taken back,
        // whichever of the app's windows has the focus (all are posted on the main thread).
        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(anyWindowDidBecomeKey(_:)),
                           name: NSWindow.didBecomeKeyNotification, object: nil)
        center.addObserver(self, selector: #selector(appDidBecomeActive(_:)),
                           name: NSApplication.didBecomeActiveNotification, object: nil)
        // Posted by every menu, in any app, when it closes: a menu bar item's menu among them.
        // Delivered at once: AppKit otherwise holds distributed notifications while the app is
        // not active, which it rarely is with the panel kept open
        DistributedNotificationCenter.default().addObserver(self, selector: #selector(menuTrackingDidEnd(_:)),
                                                            name: .endMenuTracking, object: nil,
                                                            suspensionBehavior: .deliverImmediately)
    }

    deinit {
        DistributedNotificationCenter.default().removeObserver(self)
        statusItemVisibilityObservation?.invalidate()
        NSStatusBar.system.removeStatusItem(statusItem)
    }

    private func didPressStatusBarButton(_ sender: NSStatusBarButton) {
        let willOpen = !window.isVisible
        MainActor.assumeIsolated {
            FluidMenuBarExtraBehavior.onStatusItemPress?(willOpen)
        }

        if window.isVisible {
            dismissWindow()
            return
        }

        setWindowFrame()

        // Tells the system to persist the menu bar in full screen mode.
        DistributedNotificationCenter.default().post(name: .beginMenuTracking, object: nil)
        window.makeKeyAndOrderFront(nil)
        beginPresentation()
    }

    var isVisible: Bool {
        get {
            statusItem.isVisible
        }
        set {
            statusItem.isVisible = newValue
        }
    }

    func windowDidBecomeKey(_ notification: Notification) {
        globalEventMonitor?.start()
        setButtonHighlighted(to: true)
        // Back in a panel kept open: another menu bar item may have taken the highlight since,
        // without the status item saying so, so the presentation starts over
        if !isRestarting {
            beginPresentation(restart: true)
        }
    }

    func windowDidResignKey(_ notification: Notification) {
        globalEventMonitor?.stop()
        if FluidMenuBarExtraBehavior.dismissesOnFocusLoss {
            dismissWindow()
        }
    }

    func dismissWindowIfVisible() {
        if window.isVisible {
            dismissWindow()
        }
    }
    
    func showWindow() {
        guard !window.isVisible,
              let button = statusItem.button
        else { return }
        
        didPressStatusBarButton(button)
    }
    
    func dismissWindow() {
        isClosing = true
        // Tells the system to cancel persisting the menu bar in full screen mode.
        DistributedNotificationCenter.default().post(name: .endMenuTracking, object: nil)
        endPresentation()

        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.3
            context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)

            window.animator().alphaValue = 0

        } completionHandler: { [weak self] in
            self?.window.orderOut(nil)
            self?.window.alphaValue = 1
            self?.setButtonHighlighted(to: false)
            self?.isClosing = false
        }
    }

    private func setButtonHighlighted(to highlight: Bool) {
        statusItem.button?.highlight(highlight)
    }

    // MARK: - Presentation

    // Since macOS 26 the menu bar draws a status item's highlight itself, and only while the
    // item says it is presenting content; the button's own highlight no longer shows. NSPopover
    // tells it with these two private methods, the first when it shows and the second when it
    // closes, passing itself as the content. The window is passed here the same way. If they are
    // gone (older macOS, or a future one), nothing is called and the button's highlight above is
    // all there is.

    private static let willPresentSelector = NSSelectorFromString("_willPresentContent:cancellationHandler:")
    private static let didPresentSelector = NSSelectorFromString("_didPresentContent:")

    private static let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "FluidMenuBarExtra",
                                       category: "MenuBarPresentation")

    /// Any of the app's windows other than this one: the window itself restarts in
    /// windowDidBecomeKey
    @objc private func anyWindowDidBecomeKey(_ notification: Notification) {
        guard (notification.object as? NSWindow) !== window else { return }
        restartPresentationKeepingFocus(reason: "window became key")
    }

    @objc private func appDidBecomeActive(_ notification: Notification) {
        restartPresentationKeepingFocus(reason: "app became active")
    }

    /// Only while FineTune is the active app. Presenting makes the window key, which in front of
    /// another app would take that app's keyboard; the highlight then waits for FineTune's
    /// next focus instead.
    @objc private func menuTrackingDidEnd(_ notification: Notification) {
        guard NSApplication.shared.isActive else {
            Self.logger.debug("A menu closed; waiting for FineTune's next focus")
            return
        }
        restartPresentationKeepingFocus(reason: "a menu closed")
    }

    /// The menu bar makes the presented window key: the keyboard is given back to whichever of
    /// the app's windows had it, both right away and once the presentation has settled.
    private func restartPresentationKeepingFocus(reason: String) {
        guard window.isVisible, !isClosing, !isRestarting else { return }
        Self.logger.debug("Restarting the presentation: \(reason)")
        isRestarting = true
        let previousKeyWindow = NSApplication.shared.keyWindow

        beginPresentation(restart: true)
        restoreKeyWindow(previousKeyWindow)

        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.restoreKeyWindow(previousKeyWindow)
            self.isRestarting = false
        }
    }

    private func restoreKeyWindow(_ previousKeyWindow: NSWindow?) {
        guard window.isKeyWindow,
              let previousKeyWindow, previousKeyWindow !== window, previousKeyWindow.isVisible
        else { return }
        Self.logger.debug("Giving the keyboard back to \(previousKeyWindow.title)")
        previousKeyWindow.makeKey()
    }

    private func beginPresentation(restart: Bool = false) {
        // Another app's menu bar item takes the highlight without cancelling this presentation,
        // and the status item still says it presents (_isPresentingContent stays true)
        if isPresenting, restart {
            Self.logger.debug("Presenting again")
            endPresentation()
        }

        guard !isPresenting, window.isVisible, !isClosing,
              let method = class_getInstanceMethod(type(of: statusItem), Self.willPresentSelector),
              class_getInstanceMethod(type(of: statusItem), Self.didPresentSelector) != nil
        else { return }

        // The menu bar can cancel the presentation, for example when another menu bar item
        // opens. The window then closes as it would on focus loss, unless it is kept open.
        let cancellationHandler: @convention(block) () -> Void = { [weak self] in
            DispatchQueue.main.async {
                self?.presentationWasCancelled()
            }
        }

        typealias WillPresent = @convention(c) (NSStatusItem, Selector, AnyObject, AnyObject) -> Void
        let willPresent = unsafeBitCast(method_getImplementation(method), to: WillPresent.self)
        willPresent(statusItem, Self.willPresentSelector, window,
                    unsafeBitCast(cancellationHandler, to: AnyObject.self))
        isPresenting = true
        Self.logger.debug("Presenting")
    }

    private func endPresentation() {
        guard isPresenting,
              let method = class_getInstanceMethod(type(of: statusItem), Self.didPresentSelector)
        else { return }
        isPresenting = false

        typealias DidPresent = @convention(c) (NSStatusItem, Selector, AnyObject) -> Void
        let didPresent = unsafeBitCast(method_getImplementation(method), to: DidPresent.self)
        didPresent(statusItem, Self.didPresentSelector, window)
        Self.logger.debug("Ended presentation")
    }

    /// Ends the presentation as NSPopover does when it closes on cancellation. A window kept
    /// open stays, and presents again the next time it becomes key.
    private func presentationWasCancelled() {
        guard isPresenting else { return }
        Self.logger.debug("Presentation cancelled by the menu bar")
        endPresentation()
        // Called on the main queue
        let dismissesOnFocusLoss = MainActor.assumeIsolated {
            FluidMenuBarExtraBehavior.dismissesOnFocusLoss
        }
        if dismissesOnFocusLoss {
            dismissWindow()
        }
    }

    func setWindowFrame(size: CGSize? = nil,
                        animate: Bool = false) {
        guard let statusItemWindow = statusItem.button?.window else {
            // If we don't know where the status item is, just place the window in the center.
            if let size {
                window.setFrame(NSRect(origin: window.frame.origin, size: size), display: true, animate: false)
            }

            window.center()
            return
        }

        let statusItemFrame = statusItemWindow.frame
        var newFrame = CGRect(origin: statusItemFrame.origin, size: size ?? window.frame.size)

        newFrame.origin.y -= newFrame.height

        switch alignment {
        case .left:
            // Note: Offset by window border size to align with highlighted button.
            newFrame.origin.x -= Metrics.windowBorderSize
        case .centre:
            newFrame.origin.x += (statusItemFrame.width / 2) - (newFrame.width / 2)
        case .right:
            // Note: Offset by window border size to align with highlighted button.
            newFrame.origin.x += statusItemFrame.width - newFrame.width + Metrics.windowBorderSize
        }

        if let screen = statusItemWindow.screen {
            if newFrame.maxX > screen.visibleFrame.maxX {
                switch (alignment, screenClippingBehaviour) {
                case (.left, .reverseAlignment):
                    newFrame.origin.x = statusItemFrame.maxX - newFrame.width + Metrics.windowBorderSize
                default:
                    newFrame.origin.x = screen.visibleFrame.maxX - newFrame.width - Metrics.windowBorderSize
                }
            }

            if newFrame.minX < screen.visibleFrame.minX {
                switch (alignment, screenClippingBehaviour) {
                case (.right, .reverseAlignment):
                    newFrame.origin.x = statusItemFrame.minX - Metrics.windowBorderSize

                    if newFrame.maxX > screen.visibleFrame.maxX {
                        fallthrough
                    }
                default:
                    newFrame.origin.x = screen.visibleFrame.minX + Metrics.windowBorderSize
                }
            }
        }

        guard newFrame != window.frame else {
            return
        }

        window.setFrame(newFrame, display: true, animate: animate)
    }
}

private extension Notification.Name {
    static let beginMenuTracking = Notification.Name("com.apple.HIToolbox.beginMenuTrackingNotification")
    static let endMenuTracking = Notification.Name("com.apple.HIToolbox.endMenuTrackingNotification")
}

private enum Metrics {
    static let windowBorderSize: CGFloat = 2
}
