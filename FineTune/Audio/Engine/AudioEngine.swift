// FineTune/Audio/Engine/AudioEngine.swift
import AudioToolbox
import Foundation
import os
import UserNotifications

@Observable
@MainActor
final class AudioEngine {
    let processMonitor: any AudioProcessMonitoring
    let deviceMonitor: any AudioDeviceProviding
    let bluetoothDeviceMonitor: BluetoothDeviceMonitor
    let deviceVolumeMonitor: any DeviceVolumeProviding
    let volumeState: VolumeState
    let settingsManager: SettingsManager
    let autoEQProfileManager: AutoEQProfileManager
    let permission: AudioRecordingPermission
    let appListCoordinator: AppListCoordinator
    /// Keeps the output devices the user chose streaming silence, so they never stop or sleep.
    let deviceKeepAlive: DeviceKeepAliveService

    #if !APP_STORE
    let ddcController: DDCController
    /// Hardware volume for DACs macOS can't set, through plugins the user adds
    let volumePlugins: VolumePluginController
    #endif

    /// A device's level or mute changed on the device itself, such as with a DAC's own buttons
    /// that a volume plugin reports
    @ObservationIgnored var onLevelChangedOnDevice: ((AudioDeviceID) -> Void)?

    private var taps: [pid_t: any ProcessTapControlling] = [:]

    /// The per-DAC mixers of the per-DAC routing mode (`AppSettings.perDeviceMixingEnabled`).
    private let mixerRegistry: DeviceMixerRegistry
    /// Mutes apps from their first sample until their tap carries them. Nil in tests.
    private let startGuard: StartGuard?
    /// Keeps the output of tapped apps at full level while a call app ducks the Mac.
    let callDuckingGuard: CallDuckingGuard
    private var startGuardState = StartGuardPolicy.State()
    private var startGuardPending = false
    private var startGuardTask: Task<Void, Never>?
    /// Set by `startGuardIfNeeded`, cleared by `stopStartGuard`: nothing else starts the guard.
    private var startGuardActive = false
    private var routingRebuildTask: Task<Void, Never>?
    /// deviceUID → what the device plays during a preview (nil: no correction).
    private var autoEQPreviews: [String: AutoEQProfile?] = [:]

    /// Factory for creating tap controllers. Overridable for testing.
    private let tapFactory: @MainActor (AudioApp, [String], String?) throws -> any ProcessTapControlling

    /// Closure to check if a device is alive. Overridable for testing.
    private let isAliveCheck: (AudioDeviceID) -> Bool

    /// One-shot HAL listeners for devices that were present but not alive during priority resolution.
    /// Keyed by AudioDeviceID. Each entry holds the device UID, listener block, and a timeout task.
    private var aliveWatchers: [AudioDeviceID: (uid: String, block: AudioObjectPropertyListenerBlock, timeout: Task<Void, Never>)] = [:]

    /// Number of pending alive watchers (exposed for testing).
    var pendingAliveWatcherCount: Int { aliveWatchers.count }

    private var appliedPIDs: Set<pid_t> = []
    private var appDeviceRouting: [pid_t: String] = [:]  // pid → deviceUID (always explicit)
    private var followsDefault: Set<pid_t> = []  // Apps that follow system default
    /// A default-output event can arrive before the device-list event.
    /// Preserve that system choice until its device becomes available.
    private var pendingExternalOutputUID: String?
    private var pendingCleanup: [pid_t: Task<Void, Never>] = [:]  // Grace period for stale tap cleanup
    private var staleCleanupTask: Task<Void, Never>?  // Debounced cleanup scheduling
    private var healthMonitorTask: Task<Void, Never>?  // Periodic tap health monitor
    private var tapRecoveryCooldownUntil: [pid_t: Date] = [:]  // Prevents tap recreation thrashing
    /// UIDs currently undergoing format-change recreation; suppresses false-alarm un-silence and health-monitor re-entry.
    private var outputFormatChangeInFlight: Set<String> = []
    private let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "FineTune", category: "AudioEngine")

    // MARK: - Priority State Machine

    /// Tracks whether we're waiting for macOS to potentially auto-switch after a device connect.
    private enum PriorityState {
        case stable
        case pendingAutoSwitch(connectedDeviceUID: String, timeoutTask: Task<Void, Never>)
    }

    private var inputPriorityState: PriorityState = .stable

    /// Grace period for auto-switch detection (wired devices)
    private let autoSwitchGracePeriod: TimeInterval = 2.0

    /// Extended grace period for Bluetooth devices (firmware handshake takes longer)
    private let btAutoSwitchGracePeriod: TimeInterval = 5.0

    // MARK: - Echo Suppression

    private let outputEchoTracker = EchoTracker(label: "Output")
    private let inputEchoTracker = EchoTracker(label: "Input")

    var outputDevices: [AudioDevice] {
        deviceMonitor.outputDevices
    }

    func outputVolumeBackend(for deviceID: AudioDeviceID) -> VolumeControlTier {
        deviceVolumeMonitor.outputVolumeBackend(for: deviceID)
    }

    var inputDevices: [AudioDevice] {
        deviceMonitor.inputDevices
    }

    /// Output devices sorted by user-defined priority order.
    /// Devices in the priority list appear in that order; new/unknown devices are appended alphabetically.
    var prioritySortedOutputDevices: [AudioDevice] {
        let devices = outputDevices
        let priorityOrder = settingsManager.devicePriorityOrder
        let devicesByUID = Dictionary(devices.map { ($0.uid, $0) }, uniquingKeysWith: { _, latest in latest })

        // Collect devices in priority order (skip stale UIDs)
        var sorted: [AudioDevice] = []
        var seen = Set<String>()
        for uid in priorityOrder {
            if let device = devicesByUID[uid] {
                sorted.append(device)
                seen.insert(uid)
            }
        }

        // Append new devices alphabetically
        let remaining = devices
            .filter { !seen.contains($0.uid) }
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        sorted.append(contentsOf: remaining)

        return sorted
    }

    /// Whether the menu bar panel leaves an output device out: hidden in its device list, unless
    /// it is the default output.
    func isOutputDeviceHiddenFromPanel(_ device: AudioDevice) -> Bool {
        device.uid != deviceVolumeMonitor.defaultDeviceUID && settingsManager.isOutputDeviceHidden(device.uid)
    }

    /// Input devices sorted by user-defined priority order.
    var prioritySortedInputDevices: [AudioDevice] {
        let devices = inputDevices
        let priorityOrder = settingsManager.inputDevicePriorityOrder
        let devicesByUID = Dictionary(devices.map { ($0.uid, $0) }, uniquingKeysWith: { _, latest in latest })

        var sorted: [AudioDevice] = []
        var seen = Set<String>()
        for uid in priorityOrder {
            if let device = devicesByUID[uid] {
                sorted.append(device)
                seen.insert(uid)
            }
        }

        let remaining = devices
            .filter { !seen.contains($0.uid) }
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        sorted.append(contentsOf: remaining)

        return sorted
    }

    /// Registers any output devices not yet in the priority list.
    /// Call this when devices change (not from computed properties).
    func registerNewDevicesInPriority() {
        for device in outputDevices {
            settingsManager.ensureDeviceInPriority(device.uid)
        }
        for device in inputDevices {
            settingsManager.ensureInputDeviceInPriority(device.uid)
        }
    }

    /// Returns the highest-priority device that is both connected and alive.
    /// `isDeviceAlive()` is checked internally — callers never need to check separately.
    static func resolveHighestPriority(
        priorityOrder: [String],
        connectedDevices: [AudioDevice],
        excluding: String? = nil,
        isAlive: ((AudioDeviceID) -> Bool)? = nil
    ) -> AudioDevice? {
        let aliveCheck = isAlive ?? { $0.isDeviceAlive() }
        let connected = Dictionary(
            connectedDevices.map { ($0.uid, $0) },
            uniquingKeysWith: { _, latest in latest }
        )
        for uid in priorityOrder {
            guard uid != excluding,
                  let device = connected[uid],
                  aliveCheck(device.id) else { continue }
            return device
        }
        // Fallback: any alive connected device not excluded
        return connectedDevices.first {
            $0.uid != excluding && aliveCheck($0.id)
        }
    }


    init(
        permission: AudioRecordingPermission,
        settingsManager: SettingsManager,
        autoEQProfileManager: AutoEQProfileManager,
        deviceProvider: (any AudioDeviceProviding)? = nil,
        processMonitor: (any AudioProcessMonitoring)? = nil,
        deviceVolumeMonitor: (any DeviceVolumeProviding)? = nil,
        tapFactory: (@MainActor (AudioApp, [String], String?) throws -> any ProcessTapControlling)? = nil,
        isAlive: ((AudioDeviceID) -> Bool)? = nil,
        startMonitorsAutomatically: Bool = true
    ) {
        self.permission = permission
        let manager = settingsManager
        self.settingsManager = manager
        self.appListCoordinator = AppListCoordinator(settingsManager: manager)
        self.autoEQProfileManager = autoEQProfileManager
        self.volumeState = VolumeState(settingsManager: manager)
        self.isAliveCheck = isAlive ?? { $0.isDeviceAlive() }

        // If a custom deviceProvider is given, use it directly.
        // Otherwise create a real AudioDeviceMonitor (needed by DeviceVolumeMonitor and default tap factory).
        let realDeviceMonitor: AudioDeviceMonitor?
        let resolvedDeviceProvider: any AudioDeviceProviding
        if let provider = deviceProvider {
            realDeviceMonitor = provider as? AudioDeviceMonitor
            resolvedDeviceProvider = provider
        } else {
            let monitor = AudioDeviceMonitor()
            realDeviceMonitor = monitor
            resolvedDeviceProvider = monitor
        }
        self.deviceMonitor = resolvedDeviceProvider
        self.processMonitor = processMonitor ?? AudioProcessMonitor()
        self.bluetoothDeviceMonitor = BluetoothDeviceMonitor()

        #if !APP_STORE
        let ddc = DDCController(settingsManager: manager)
        self.ddcController = ddc
        let plugins = VolumePluginController(settingsManager: manager, deviceProvider: resolvedDeviceProvider)
        self.volumePlugins = plugins
        if let dvMonitor = deviceVolumeMonitor {
            self.deviceVolumeMonitor = dvMonitor
        } else {
            guard let realDeviceMonitor else {
                preconditionFailure("AudioEngine: must provide deviceVolumeMonitor when deviceProvider is not AudioDeviceMonitor")
            }
            self.deviceVolumeMonitor = DeviceVolumeMonitor(
                deviceMonitor: realDeviceMonitor,
                settingsManager: manager,
                ddcController: ddc,
                pluginController: plugins
            )
        }
        #else
        if let dvMonitor = deviceVolumeMonitor {
            self.deviceVolumeMonitor = dvMonitor
        } else {
            guard let realDeviceMonitor else {
                preconditionFailure("AudioEngine: must provide deviceVolumeMonitor when deviceProvider is not AudioDeviceMonitor")
            }
            self.deviceVolumeMonitor = DeviceVolumeMonitor(deviceMonitor: realDeviceMonitor, settingsManager: manager)
        }
        #endif

        self.deviceKeepAlive = DeviceKeepAliveService(settingsManager: manager, deviceProvider: resolvedDeviceProvider)

        let registry = DeviceMixerRegistry(deviceMonitor: realDeviceMonitor)
        self.mixerRegistry = registry
        // Real taps only, in the running app: tests never mute the Mac they run on
        self.startGuard = tapFactory == nil && startMonitorsAutomatically
            ? StartGuard() : nil
        // Same rule: tests never send duck requests to the Mac's devices
        self.callDuckingGuard = CallDuckingGuard(
            isEnabled: manager.appSettings.keepVolumeDuringCalls,
            duck: tapFactory == nil && startMonitorsAutomatically ? CallDuckingGuard.systemDuckFunction() : nil
        )

        // Tap factory: use provided factory or default to ProcessTapController
        if let factory = tapFactory {
            self.tapFactory = factory
        } else {
            self.tapFactory = { app, deviceUIDs, preferredSource in
                // Per-DAC routing: the app shares its device's aggregate (AutoEQ once per DAC)
                // where it can, and keeps its own elsewhere
                if manager.appSettings.perDeviceMixingEnabled {
                    return MixedTapController(
                        app: app,
                        targetDeviceUIDs: deviceUIDs,
                        registry: registry,
                        deviceMonitor: realDeviceMonitor,
                        preferredTapSourceDeviceUID: preferredSource
                    )
                }
                if deviceUIDs.count == 1 {
                    return ProcessTapController(
                        app: app,
                        targetDeviceUID: deviceUIDs[0],
                        deviceMonitor: realDeviceMonitor,
                        preferredTapSourceDeviceUID: preferredSource
                    )
                } else {
                    return ProcessTapController(
                        app: app,
                        targetDeviceUIDs: deviceUIDs,
                        deviceMonitor: realDeviceMonitor,
                        preferredTapSourceDeviceUID: preferredSource
                    )
                }
            }
        }

        outputEchoTracker.onTimeout = { [weak self] _ in
            // HAL can coalesce our acknowledgements. Reconcile the current
            // system output; a missed echo must never undo a newer selection.
            self?.reconcileDefaultOutput()
        }
        inputEchoTracker.onTimeout = { [weak self] _ in
            guard let self, self.settingsManager.appSettings.lockInputDevice else { return }
            self.restoreLockedInputDevice()
        }

        // Wire callbacks — needed for both test and production mode
        wireCallbacks()

        #if !APP_STORE
        // Set here rather than in the start-up task below, which holds self strongly
        ddc.onProbeCompleted = { [weak self] in
            self?.deviceVolumeMonitor.refreshAfterDDCProbe()
            self?.refreshAllTapOutputStates()
        }
        // A device that became plugin-backed drops its software gain to unity, and back
        plugins.onBindingsChanged = { [weak self] in
            self?.deviceVolumeMonitor.refreshOutputDeviceStates()
            self?.refreshAllTapOutputStates()
        }
        plugins.onDeviceStateChanged = { [weak self] deviceID, showsHUD in
            self?.deviceVolumeMonitor.refreshOutputDeviceState(for: deviceID)
            if showsHUD {
                self?.onLevelChangedOnDevice?(deviceID)
            }
        }
        #endif

        if startMonitorsAutomatically {
            Task { @MainActor in
                if self.permission.status == .authorized {
                    self.processMonitor.start()
                }
                self.deviceMonitor.start()
                self.bluetoothDeviceMonitor.start()
                // Right after the device list is populated, so kept-alive devices start at launch
                self.deviceKeepAlive.start()

                #if !APP_STORE
                ddc.start()
                // A plugin only touches a device it was chosen for; none takes new DACs by default
                plugins.start()
                #endif

                // Start device volume monitor AFTER deviceMonitor.start() populates devices
                self.deviceVolumeMonitor.start()

                self.startGuardIfNeeded()
                self.applyPersistedSettings()
                self.registerNewDevicesInPriority()
                if manager.appSettings.lockInputDevice {
                    self.restoreLockedInputDevice()
                }
            }
        }

        // Start process monitor when permission is granted
        if startMonitorsAutomatically && permission.status != .authorized {
            observePermissionGranted()
        }
    }

    private func observePermissionGranted() {
        withObservationTracking {
            _ = self.permission.status
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if self.permission.status == .authorized {
                    self.processMonitor.start()
                    self.startGuardIfNeeded()
                    self.applyPersistedSettings()
                    self.startHealthMonitor()
                    self.logger.info("Audio capture authorized — process monitor started")
                } else {
                    self.observePermissionGranted()
                }
            }
        }
    }

    /// Wire all event callbacks from monitors to AudioEngine handlers.
    private func wireCallbacks() {
        // Sync device volume changes to taps for VU meter accuracy
        deviceVolumeMonitor.onVolumeChanged = { [weak self] deviceID, newVolume in
            guard let self else { return }
            guard let deviceUID = self.deviceMonitor.outputDevices.first(where: { $0.id == deviceID })?.uid else { return }
            let loudnessEnabled = self.settingsManager.appSettings.loudnessCompensationEnabled
            if self.outputVolumeBackend(for: deviceID) == .software {
                self.refreshOutputGain(for: deviceUID)
            }
            for (_, tap) in self.taps {
                if tap.currentDeviceUID == deviceUID {
                    tap.currentDeviceVolume = newVolume
                    if tap.currentDeviceUIDs.count == 1,
                       self.outputVolumeBackend(for: deviceID) == .software {
                        tap.volume = self.effectiveVolume(for: tap.app.id, deviceUIDs: tap.currentDeviceUIDs)
                    }
                    tap.updateLoudnessCompensation(
                        volume: self.effectiveLoudnessVolume(for: tap),
                        enabled: loudnessEnabled
                    )
                }
            }
        }

        deviceVolumeMonitor.onMuteChanged = { [weak self] deviceID, isMuted in
            guard let self else { return }
            guard let deviceUID = self.deviceMonitor.outputDevices.first(where: { $0.id == deviceID })?.uid else { return }
            if self.outputVolumeBackend(for: deviceID) == .software {
                self.refreshOutputGain(for: deviceUID)
            }
            for (_, tap) in self.taps {
                if tap.currentDeviceUID == deviceUID {
                    tap.isDeviceMuted = isMuted
                    if tap.currentDeviceUIDs.count == 1,
                       self.outputVolumeBackend(for: deviceID) == .software {
                        tap.volume = self.effectiveVolume(for: tap.app.id, deviceUIDs: tap.currentDeviceUIDs)
                    }
                }
            }
        }

        processMonitor.onAppsChanged = { [weak self] apps in
            self?.releaseCallPassthroughTaps()
            self?.applyPersistedSettings()
            self?.scheduleStaleCleanup()
        }

        // Priority order closures — only for concrete AudioDeviceMonitor
        if let realMonitor = deviceMonitor as? AudioDeviceMonitor {
            realMonitor.outputPriorityOrder = { [weak self] in
                self?.settingsManager.devicePriorityOrder ?? []
            }
            realMonitor.inputPriorityOrder = { [weak self] in
                self?.settingsManager.inputDevicePriorityOrder ?? []
            }
            realMonitor.onOutputDeviceFormatChanging = { [weak self] uid in
                self?.prepareTapsForOutputFormatChange(uid: uid)
            }
            realMonitor.onOutputDeviceFormatUnchanged = { [weak self] uid in
                self?.cancelTapsOutputFormatChangePreparation(uid: uid)
            }
            realMonitor.onOutputDeviceFormatChanged = { [weak self] uid in
                Task { @MainActor [weak self] in
                    await self?.handleOutputDeviceFormatChanged(uid: uid)
                }
            }
        }

        deviceMonitor.onDeviceDisconnected = { [weak self] deviceUID, deviceName in
            self?.handleDeviceDisconnected(deviceUID, name: deviceName)
            self?.refreshCallDuckingGuard()
            self?.bluetoothDeviceMonitor.refresh()
        }

        deviceMonitor.onDeviceConnected = { [weak self] deviceUID, deviceName in
            self?.handleDeviceConnected(deviceUID, name: deviceName)
            self?.refreshCallDuckingGuard()
            self?.bluetoothDeviceMonitor.notifyDeviceAppearedInCoreAudio()
        }

        deviceMonitor.onInputDeviceDisconnected = { [weak self] deviceUID, deviceName in
            self?.logger.info("Input device disconnected: \(deviceName) (\(deviceUID))")
            self?.handleInputDeviceDisconnected(deviceUID)
        }

        deviceMonitor.onInputDeviceConnected = { [weak self] deviceUID, deviceName in
            self?.logger.info("Input device connected: \(deviceName) (\(deviceUID))")
            self?.settingsManager.ensureInputDeviceInPriority(deviceUID)
            self?.handleInputDeviceConnected(deviceUID, name: deviceName)
        }

        deviceVolumeMonitor.onDefaultDeviceChanged = { [weak self] newDefaultUID in
            self?.handleDefaultDeviceChanged(newDefaultUID)
        }

        deviceVolumeMonitor.onDefaultInputDeviceChanged = { [weak self] newDefaultInputUID in
            Task { @MainActor [weak self] in
                self?.handleDefaultInputDeviceChanged(newDefaultInputUID)
            }
        }
    }

    /// Audio apps currently streaming. AudioProcessMonitor deliberately keeps
    /// silent Core Audio process objects around so their later isRunning
    /// transition can be detected; the engine/UI should still operate only on
    /// processes that are actually producing output.
    var apps: [AudioApp] {
        processMonitor.activeApps
            .filter { processMonitor.isStreaming($0) }
    }

    // MARK: - Displayable Apps (Active + Pinned Inactive)

    /// Combined list of active apps and pinned inactive apps for UI display.
    /// Pinned apps appear first (sorted alphabetically), then unpinned active apps (sorted alphabetically).
    var displayableApps: [DisplayableApp] {
        let activeApps = apps
            .filter { !appListCoordinator.isIgnored(identifier: $0.persistenceIdentifier) }
        let activeIdentifiers = Set(activeApps.map { $0.persistenceIdentifier })

        // Get pinned apps that are not currently active
        let pinnedInactiveInfos = appListCoordinator.pinnedAppInfo()
            .filter { !activeIdentifiers.contains($0.persistenceIdentifier) }

        // Pinned active apps (sorted alphabetically)
        let pinnedActive = activeApps
            .filter { appListCoordinator.isPinned(identifier: $0.persistenceIdentifier) }
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
            .map { DisplayableApp.active($0) }

        // Pinned inactive apps (sorted alphabetically)
        let pinnedInactive = pinnedInactiveInfos
            .sorted { $0.displayName.localizedCaseInsensitiveCompare($1.displayName) == .orderedAscending }
            .map { DisplayableApp.pinnedInactive($0) }

        // Unpinned active apps (sorted alphabetically)
        let unpinnedActive = activeApps
            .filter { !appListCoordinator.isPinned(identifier: $0.persistenceIdentifier) }
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
            .map { DisplayableApp.active($0) }

        return pinnedActive + pinnedInactive + unpinnedActive
    }

    // MARK: - Pinning

    /// Pin an active app so it remains visible when inactive.
    func pinApp(_ app: AudioApp) {
        appListCoordinator.pinApp(app)
    }

    /// Unpin an app by its persistence identifier.
    func unpinApp(_ identifier: String) {
        appListCoordinator.unpinApp(identifier)
    }

    /// Check if an app is pinned.
    func isPinned(_ app: AudioApp) -> Bool {
        appListCoordinator.isPinned(app)
    }

    /// Check if an identifier is pinned (for inactive apps).
    func isPinned(identifier: String) -> Bool {
        appListCoordinator.isPinned(identifier: identifier)
    }

    // MARK: - Ignored Apps

    /// Hide an active app so FineTune ignores it entirely. Persists the ignore,
    /// then tears down the live tap so audio returns to natural volume.
    func ignoreApp(_ app: AudioApp) {
        appListCoordinator.recordIgnore(app)

        if let tap = taps.removeValue(forKey: app.id) {
            tap.invalidate()
        }
        appDeviceRouting.removeValue(forKey: app.id)
        followsDefault.remove(app.id)
        appliedPIDs.remove(app.id)
        reconcileStartGuard()
    }

    // MARK: - Call Passthrough

    /// True when this app should be left untapped because it is actively
    /// capturing audio input (i.e. on a call) and call passthrough is enabled.
    ///
    /// Tapping a call app re-renders its output through the aggregate device
    /// with added latency, so what reaches the speaker no longer matches the
    /// reference signal macOS's acoustic echo canceller was handed. The AEC
    /// can't subtract what it can't predict: the far end hears themselves and
    /// the OS ducks the call output to contain feedback (#113, #404). Unlike
    /// a bundle-ID exclusion list, `isRunningInput` detects any current or
    /// future call app with no list to maintain.
    func isCallPassthrough(_ app: AudioApp) -> Bool {
        settingsManager.appSettings.callPassthroughEnabled && app.isRunningInput
    }

    /// Releases live taps for apps that started capturing input, mirroring the
    /// teardown in `ignoreApp()` minus persistence. Routing state is kept so
    /// the app re-taps onto the same device after the call; clearing
    /// `appliedPIDs` lets `applyPersistedSettings()` re-provision it.
    private func releaseCallPassthroughTaps() {
        guard settingsManager.appSettings.callPassthroughEnabled else { return }
        for app in apps where app.isRunningInput {
            guard let tap = taps.removeValue(forKey: app.id) else { continue }
            tap.invalidate()
            appliedPIDs.remove(app.id)
            logger.info("Call passthrough: released tap for \(app.name) while it captures input")
        }
    }

    /// Re-evaluates call passthrough after the user toggles the setting:
    /// releases taps for in-call apps when enabling, or re-provisions them
    /// when disabling.
    func reconcileCallPassthrough() {
        releaseCallPassthroughTaps()
        applyPersistedSettings()
    }

    /// Rebuilds every tap after the routing mode changed (per app or per DAC). Routing state
    /// is kept; each app is re-tapped on the same devices with the new kind of controller.
    ///
    /// With the start guard on, every tapped app is first taken back under the guard, so it
    /// stays silent between its old tap and its new one instead of playing directly.
    func reconcileRoutingMode() {
        routingRebuildTask?.cancel()
        routingRebuildTask = nil
        guard let startGuard, startGuard.isRunning, !taps.isEmpty else {
            rebuildTapsForRoutingMode()
            return
        }
        startGuardState.forced.formUnion(taps.keys)
        reconcileStartGuard()
        routingRebuildTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: StartGuard.holdDelay)
            guard let self, !Task.isCancelled else { return }
            self.routingRebuildTask = nil
            self.rebuildTapsForRoutingMode()
        }
    }

    private func rebuildTapsForRoutingMode() {
        for (pid, tap) in taps {
            tap.invalidate()
            appliedPIDs.remove(pid)
        }
        taps.removeAll()
        mixerRegistry.invalidateAll()
        // The new taps let their apps go as soon as they carry them
        startGuardState.forced.removeAll()
        applyPersistedSettings()
        logger.info("Routing mode: \(self.settingsManager.appSettings.perDeviceMixingEnabled ? "per DAC" : "per app", privacy: .public)")
    }

    // MARK: - Start Guard

    /// Starts the start guard when it is enabled and taps can be made.
    func startGuardIfNeeded() {
        guard startGuard != nil, settingsManager.appSettings.startGuardEnabled,
              permission.status == .authorized else { return }
        startGuardActive = true
        reconcileStartGuard()
        guard startGuardTask == nil else { return }
        startGuardTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                // Often while an app is held as it plays (its tap confirmation, the fail-safe),
                // else only for the guard's watchdog
                let pending = self?.startGuardPending ?? false
                try? await Task.sleep(for: pending ? .milliseconds(100) : .seconds(1))
                guard let self, !Task.isCancelled else { return }
                self.reconcileStartGuard()
            }
        }
    }

    /// Stops the start guard: every app it held plays directly again.
    func stopStartGuard() {
        startGuardActive = false
        startGuardTask?.cancel()
        startGuardTask = nil
        startGuard?.invalidate()
        startGuardState = StartGuardPolicy.State()
        startGuardPending = false
    }

    /// Settings → Audio → Protect App Starts.
    func setStartGuardEnabled(_ enabled: Bool) {
        if enabled { startGuardIfNeeded() } else { stopStartGuard() }
    }

    // MARK: - Call Ducking

    func setKeepVolumeDuringCalls(_ enabled: Bool) {
        callDuckingGuard.setEnabled(enabled)
        refreshCallDuckingGuard()
    }

    /// Holds the guard's request on every output device, and only those.
    private func refreshCallDuckingGuard() {
        callDuckingGuard.update(outputDeviceIDs: outputDevices.map(\.id))
    }

    /// Holds every app FineTune will tap and has no tap carrying yet, lets the rest go.
    private func reconcileStartGuard() {
        guard let startGuard, startGuardActive,
              settingsManager.appSettings.startGuardEnabled,
              permission.status == .authorized else { return }
        let apps = processMonitor.activeApps.map { app in
            StartGuardPolicy.App(
                pid: app.id,
                processes: app.processObjectIDs,
                isEligible: !settingsManager.isIgnored(app.persistenceIdentifier) && !isCallPassthrough(app),
                isStreaming: processMonitor.isStreaming(app),
                lastCapturedHostTime: taps[app.id]?.lastCapturedAudioHostTime ?? 0
            )
        }
        let decision = StartGuardPolicy.decide(
            apps: apps, state: startGuardState, now: mach_absolute_time(),
            failSafeTicks: StartGuardPolicy.ticks(seconds: StartGuard.failSafeSeconds))
        startGuardState = decision.state
        startGuardPending = decision.isPending
        for pid in decision.newlyReleased {
            let name = processMonitor.activeApps.first { $0.id == pid }?.name ?? "PID \(pid)"
            logger.warning("Start guard: \(name, privacy: .public) played \(StartGuard.failSafeSeconds)s with no tap carrying it, let go")
        }
        startGuard.update(held: decision.held, allProcesses: (try? AudioObjectID.readProcessList()) ?? [])
    }

    /// Unhide an app by its persistence identifier.
    /// Immediately creates a tap if the app is currently running.
    func unignoreApp(_ identifier: String) {
        appListCoordinator.clearIgnore(identifier)
        applyPersistedSettings()
    }

    /// Check if an identifier is hidden.
    func isIgnored(identifier: String) -> Bool {
        appListCoordinator.isIgnored(identifier: identifier)
    }

    // MARK: - Inactive App Settings (by persistence identifier)

    func getVolumeForInactive(identifier: String) -> Float {
        appListCoordinator.getVolumeForInactive(identifier: identifier)
    }

    func setVolumeForInactive(identifier: String, to volume: Float) {
        appListCoordinator.setVolumeForInactive(identifier: identifier, to: volume)
    }

    func getBoostForInactive(identifier: String) -> BoostLevel {
        appListCoordinator.getBoostForInactive(identifier: identifier)
    }

    func setBoostForInactive(identifier: String, to boost: BoostLevel) {
        appListCoordinator.setBoostForInactive(identifier: identifier, to: boost)
    }

    func getMuteForInactive(identifier: String) -> Bool {
        appListCoordinator.getMuteForInactive(identifier: identifier)
    }

    func setMuteForInactive(identifier: String, to muted: Bool) {
        appListCoordinator.setMuteForInactive(identifier: identifier, to: muted)
    }

    func getEQSettingsForInactive(identifier: String) -> EQSettings {
        appListCoordinator.getEQSettingsForInactive(identifier: identifier)
    }

    func setEQSettingsForInactive(_ settings: EQSettings, identifier: String) {
        appListCoordinator.setEQSettingsForInactive(settings, identifier: identifier)
    }

    func getDeviceRoutingForInactive(identifier: String) -> String? {
        appListCoordinator.getDeviceRoutingForInactive(identifier: identifier)
    }

    func setDeviceRoutingForInactive(identifier: String, deviceUID: String?) {
        appListCoordinator.setDeviceRoutingForInactive(identifier: identifier, deviceUID: deviceUID)
    }

    func isFollowingDefaultForInactive(identifier: String) -> Bool {
        appListCoordinator.isFollowingDefaultForInactive(identifier: identifier)
    }

    func getDeviceSelectionModeForInactive(identifier: String) -> DeviceSelectionMode {
        appListCoordinator.getDeviceSelectionModeForInactive(identifier: identifier)
    }

    func setDeviceSelectionModeForInactive(identifier: String, to mode: DeviceSelectionMode) {
        appListCoordinator.setDeviceSelectionModeForInactive(identifier: identifier, to: mode)
    }

    func getSelectedDeviceUIDsForInactive(identifier: String) -> Set<String> {
        appListCoordinator.getSelectedDeviceUIDsForInactive(identifier: identifier)
    }

    func setSelectedDeviceUIDsForInactive(identifier: String, to uids: Set<String>) {
        appListCoordinator.setSelectedDeviceUIDsForInactive(identifier: identifier, to: uids)
    }

    /// Audio levels for all active apps (for VU meter visualization)
    /// Returns a dictionary mapping PID to peak audio level (0-1)
    var audioLevels: [pid_t: Float] {
        var levels: [pid_t: Float] = [:]
        for (pid, tap) in taps {
            levels[pid] = tap.audioLevel
        }
        return levels
    }

    /// Get audio level for a specific app
    func getAudioLevel(for app: AudioApp) -> Float {
        taps[app.id]?.audioLevel ?? 0.0
    }

    func start() {
        // Monitors have internal guards against double-starting
        if permission.status == .authorized {
            processMonitor.start()
        }
        deviceMonitor.start()
        startGuardIfNeeded()
        applyPersistedSettings()
        refreshCallDuckingGuard()
        if permission.status == .authorized {
            startHealthMonitor()
        }

        // Restore locked input device if feature is enabled
        if settingsManager.appSettings.lockInputDevice {
            restoreLockedInputDevice()
        }

        logger.info("AudioEngine started")
    }

    func stop() {
        stopHealthMonitor()
        callDuckingGuard.releaseAll()
        routingRebuildTask?.cancel()
        routingRebuildTask = nil
        stopStartGuard()
        processMonitor.stop()
        deviceMonitor.stop()
        for tap in taps.values {
            tap.invalidate()
        }
        taps.removeAll()
        mixerRegistry.invalidateAll()
        logger.info("AudioEngine stopped")
    }

    /// Explicit shutdown for app termination. Ensures all listeners are cleaned up.
    /// Call from applicationWillTerminate or equivalent lifecycle hook.
    /// Note: For menu bar apps, process exit cleans up resources anyway, so this is optional.
    func shutdown() {
        stop()
        deviceVolumeMonitor.stop()
        logger.info("AudioEngine shutdown complete")
    }

    // MARK: - Settings Reset

    /// Resets all persisted settings and synchronizes in-memory engine state.
    /// Active taps are kept alive but reverted to defaults (unity volume, unmuted, flat EQ).
    func handleSettingsReset() {
        let wasPerDeviceMixing = settingsManager.appSettings.perDeviceMixingEnabled
        let wereStereoSwapped = settingsManager.stereoSwappedDeviceUIDs

        // 1. Clear persisted state
        settingsManager.resetAllSettings()
        setStartGuardEnabled(settingsManager.appSettings.startGuardEnabled)
        setKeepVolumeDuringCalls(settingsManager.appSettings.keepVolumeDuringCalls)

        // 2. Clear in-memory routing and tracking state
        appliedPIDs.removeAll()
        appDeviceRouting.removeAll()
        followsDefault.removeAll()

        // 3. Clear cached per-app audio state
        volumeState.resetAll()

        #if !APP_STORE
        // The reset forgot which plugin each device uses: let go of the devices they drove
        volumePlugins.reload(force: true)
        #endif

        // 4. Refresh output state caches so software-backed devices reset to defaults.
        deviceVolumeMonitor.refreshOutputDeviceStates()

        // 5. Push defaults to all active taps
        for tap in taps.values {
            for uid in wereStereoSwapped { tap.setStereoSwapped(false, for: uid) }
            applyTapOutputState(to: tap, for: tap.app.id, deviceUIDs: tap.currentDeviceUIDs)
            tap.updateEQSettings(.flat)
            tap.updateAutoEQProfile(nil)
            tap.updateLoudnessCompensation(volume: effectiveLoudnessVolume(for: tap), enabled: false)
        }

        // 6. Re-apply from clean settings (re-establishes routing to system default)
        applyPersistedSettings()

        // 7. The reset turned per-DAC routing off: rebuild the taps it had made
        if wasPerDeviceMixing && !settingsManager.appSettings.perDeviceMixingEnabled {
            reconcileRoutingMode()
        }

        logger.info("Settings reset: engine state synchronized")
    }

    // MARK: - Left/Right Swap

    /// Whether FineTune swaps an output device's left and right channels.
    func isStereoSwapped(for deviceUID: String) -> Bool {
        settingsManager.isStereoSwapped(for: deviceUID)
    }

    /// Swaps an output device's left and right channels in everything FineTune taps. Every tap
    /// gets it, not only those on the device now: a tap keeps it for the devices it moves to.
    /// Audio FineTune doesn't tap (system sounds, ignored apps, apps on a call) is not swapped.
    func setStereoSwapped(_ swapped: Bool, for deviceUID: String) {
        settingsManager.setStereoSwapped(swapped, for: deviceUID)
        for tap in taps.values {
            tap.setStereoSwapped(swapped, for: deviceUID)
        }
    }

    // MARK: - Master Volume

    /// Master volume (0...1) of an output device, remembered per device: a software gain on top
    /// of the device's own hardware, DDC or software volume. Applied like a software-backed
    /// device's volume: folded into the gain of each tap playing on that device alone, so it adds
    /// no processing stage (1.0 changes nothing). A tap playing on several devices renders each
    /// device's buffer separately and applies each device's own master volume there
    /// (`setOutputGain`). Audio FineTune doesn't tap (system sounds, ignored apps, apps on a
    /// call) is not affected.
    func deviceMasterVolume(for deviceUID: String) -> Float {
        settingsManager.getDeviceMasterVolume(for: deviceUID)
    }

    func setDeviceMasterVolume(_ volume: Float, for deviceUID: String) {
        settingsManager.setDeviceMasterVolume(for: deviceUID, to: volume)
        refreshOutputGain(for: deviceUID)
        let loudnessEnabled = settingsManager.appSettings.loudnessCompensationEnabled
        for tap in taps.values where tap.currentDeviceUIDs == [deviceUID] {
            tap.volume = effectiveVolume(for: tap.app.id, deviceUIDs: tap.currentDeviceUIDs)
            if loudnessEnabled {
                tap.updateLoudnessCompensation(volume: effectiveLoudnessVolume(for: tap), enabled: true)
            }
        }
    }

    /// Master volume of the default output device: the master slider above the apps.
    var masterVolume: Float {
        guard let deviceUID = deviceVolumeMonitor.defaultDeviceUID else { return 1.0 }
        return deviceMasterVolume(for: deviceUID)
    }

    func setMasterVolume(_ volume: Float) {
        guard let deviceUID = deviceVolumeMonitor.defaultDeviceUID else { return }
        setDeviceMasterVolume(volume, for: deviceUID)
    }

    func setVolume(for app: AudioApp, to volume: Float) {
        volumeState.setVolume(for: app.id, to: volume, identifier: app.persistenceIdentifier)
        if let deviceUID = appDeviceRouting[app.id] {
            ensureTapExists(for: app, deviceUID: deviceUID)
        }
        if let tap = taps[app.id] {
            tap.volume = effectiveVolume(for: app.id, deviceUIDs: tap.currentDeviceUIDs)
            if settingsManager.appSettings.loudnessCompensationEnabled {
                tap.updateLoudnessCompensation(
                    volume: effectiveLoudnessVolume(for: tap),
                    enabled: true
                )
            }
        }
    }

    func getVolume(for app: AudioApp) -> Float {
        volumeState.getVolume(for: app.id)
    }

    // MARK: - Boost

    func setBoost(for app: AudioApp, to boost: BoostLevel) {
        volumeState.setBoost(for: app.id, to: boost, identifier: app.persistenceIdentifier)
        if let tap = taps[app.id] {
            tap.volume = effectiveVolume(for: app.id, deviceUIDs: tap.currentDeviceUIDs)
        }
    }

    func getBoost(for app: AudioApp) -> BoostLevel {
        volumeState.getBoost(for: app.id)
    }

    /// Effective gain for ProcessTapController: app volume × boost, plus the single
    /// device's master volume and, for software-backed devices, its software output gain.
    /// Multi-destination routing keeps `appGain` alone: the tap applies each device's
    /// `outputGain` to that device's buffer.
    private func effectiveVolume(for pid: pid_t, deviceUIDs: [String]? = nil) -> Float {
        let appGain = volumeState.getVolume(for: pid) * volumeState.getBoost(for: pid).rawValue

        guard let resolvedUIDs = deviceUIDs, resolvedUIDs.count == 1,
              let primaryUID = resolvedUIDs.first else {
            return appGain
        }
        let gain = appGain * deviceMasterVolume(for: primaryUID)

        guard let device = deviceMonitor.device(for: primaryUID),
              outputVolumeBackend(for: device.id) == .software else {
            return gain
        }

        return gain * deviceVolumeMonitor.outputProcessingGain(for: device.id)
    }

    /// Estimated listening level for loudness compensation: device volume × master volume ×
    /// per-app slider. Does not include boost (intentional amplification beyond reference).
    /// The compensator's phon estimation clamps to [0,1] so values > 1 are treated as reference.
    private func effectiveLoudnessVolume(for tap: any ProcessTapControlling) -> Float {
        let uids = tap.currentDeviceUIDs
        let master = uids.count == 1 ? deviceMasterVolume(for: uids[0]) : 1.0
        return tap.currentDeviceVolume * master * volumeState.getVolume(for: tap.app.id)
    }

    /// Gain a device applies on top of the app's in a multi-device tap: its master volume and,
    /// for a software-backed device, its software output gain (what `effectiveVolume` folds in
    /// for a tap on that device alone).
    private func outputGain(for deviceUID: String) -> Float {
        let master = deviceMasterVolume(for: deviceUID)
        guard let device = deviceMonitor.device(for: deviceUID),
              outputVolumeBackend(for: device.id) == .software else {
            return master
        }
        return master * deviceVolumeMonitor.outputProcessingGain(for: device.id)
    }

    /// Hands every tap the new gain of a device. Every tap, not only those on the device now:
    /// a tap keeps the gains it was given to build the chains of the devices it moves to.
    private func refreshOutputGain(for deviceUID: String) {
        let gain = outputGain(for: deviceUID)
        for tap in taps.values {
            tap.setOutputGain(gain, for: deviceUID)
        }
    }

    /// Hands a tap the gain and, when it is known without loading, the AutoEQ profile of each
    /// device it is about to play on, so that a multi-device aggregate built for them starts
    /// with the right ones (the profiles are applied again once the devices are in place).
    private func prepareOutputs(of tap: any ProcessTapControlling, for deviceUIDs: [String]) {
        for uid in deviceUIDs {
            tap.setOutputGain(outputGain(for: uid), for: uid)
            tap.setStereoSwapped(settingsManager.isStereoSwapped(for: uid), for: uid)
            if let known = immediateAutoEQProfile(for: uid) {
                tap.updateAutoEQProfile(known, for: uid)
            }
        }
    }

    /// The AutoEQ profile of a device when it is known without loading: `.some(nil)` when the
    /// device has no correction, nil when the device is unknown or its profile still loading.
    private func immediateAutoEQProfile(for deviceUID: String) -> AutoEQProfile?? {
        guard let device = deviceMonitor.device(for: deviceUID) else { return nil }
        if device.supportsAutoEQ, let preview = autoEQPreviews[deviceUID] { return .some(preview) }
        guard device.supportsAutoEQ, let selection = settingsManager.getAutoEQSelection(for: deviceUID) else {
            return .some(nil)
        }
        guard let profile = autoEQProfileManager.profile(for: selection.profileID) else { return nil }
        return .some(activeAutoEQProfile(profile, correctionEnabled: selection.isEnabled))
    }

    /// Where `moveTap` sends a tap: one device (`switchDevice`) or a set (`updateDevices`).
    private enum TapDestination {
        case device(String)
        case devices([String])

        var uids: [String] {
            switch self {
            case .device(let uid): return [uid]
            case .devices(let uids): return uids
            }
        }
    }

    /// Moves a tap to other output devices. Every move goes through here, in this order: each
    /// device's gain, swap and correction first, so that the new aggregate starts with them,
    /// then the switch, then the app's output state on the new devices (volume, mute, device
    /// volume). A move that skipped the first step played its first buffers on the new device
    /// without that device's correction: a loud burst.
    private func moveTap(
        _ tap: any ProcessTapControlling,
        to destination: TapDestination,
        preferredTapSourceDeviceUID: String?,
        sourceDeviceDead: Bool = false
    ) async throws {
        prepareOutputs(of: tap, for: destination.uids)
        switch destination {
        case .device(let uid):
            try await tap.switchDevice(
                to: uid, preferredTapSourceDeviceUID: preferredTapSourceDeviceUID, sourceDeviceDead: sourceDeviceDead
            )
        case .devices(let uids):
            try await tap.updateDevices(
                to: uids, preferredTapSourceDeviceUID: preferredTapSourceDeviceUID, sourceDeviceDead: sourceDeviceDead
            )
        }
        applyTapOutputState(to: tap, for: tap.app.id, deviceUIDs: destination.uids)
    }

    private func applyTapOutputState(to tap: any ProcessTapControlling, for pid: pid_t, deviceUIDs: [String]? = nil) {
        let resolvedUIDs = deviceUIDs ?? tap.currentDeviceUIDs
        tap.volume = effectiveVolume(for: pid, deviceUIDs: resolvedUIDs)
        for uid in resolvedUIDs {
            tap.setOutputGain(outputGain(for: uid), for: uid)
            tap.setStereoSwapped(settingsManager.isStereoSwapped(for: uid), for: uid)
        }
        tap.isMuted = volumeState.getMute(for: pid)

        if let primaryUID = resolvedUIDs.first,
           let device = deviceMonitor.device(for: primaryUID) {
            tap.currentDeviceVolume = deviceVolumeMonitor.volumes[device.id] ?? 1.0
            tap.isDeviceMuted = deviceVolumeMonitor.muteStates[device.id] ?? false
        } else {
            tap.currentDeviceVolume = 1.0
            tap.isDeviceMuted = false
        }
    }

    private func refreshAllTapOutputStates() {
        for tap in taps.values {
            applyTapOutputState(to: tap, for: tap.app.id, deviceUIDs: tap.currentDeviceUIDs)
        }
    }

    func toggleMute(for app: AudioApp) {
        let current = volumeState.getMute(for: app.id)
        setMute(for: app, to: !current)
    }

    func currentVolume(for app: AudioApp) -> Float {
        volumeState.getVolume(for: app.id)
    }

    func isMuted(for app: AudioApp) -> Bool {
        volumeState.getMute(for: app.id)
    }

    func isAudibleNow(bundleID: String) -> Bool {
        guard let app = apps.first(where: { $0.bundleID == bundleID }) else {
            return false
        }
        return app.processObjectIDs.contains { $0.readProcessIsRunning() }
    }

    func setMute(for app: AudioApp, to muted: Bool) {
        volumeState.setMute(for: app.id, to: muted, identifier: app.persistenceIdentifier)
        taps[app.id]?.isMuted = muted
    }

    func getMute(for app: AudioApp) -> Bool {
        volumeState.getMute(for: app.id)
    }

    /// Update EQ settings for an app
    func setEQSettings(_ settings: EQSettings, for app: AudioApp) {
        guard let tap = taps[app.id] else { return }
        tap.updateEQSettings(settings)
        settingsManager.setEQSettings(settings, for: app.persistenceIdentifier)
    }

    /// Get EQ settings for an app
    func getEQSettings(for app: AudioApp) -> EQSettings {
        return settingsManager.getEQSettings(for: app.persistenceIdentifier)
    }

    // MARK: - Per-Device AutoEQ

    func getAutoEQProfile(for deviceUID: String) -> AutoEQProfile? {
        guard let selection = settingsManager.getAutoEQSelection(for: deviceUID) else { return nil }
        return autoEQProfileManager.profile(for: selection.profileID)
    }

    func setAutoEQProfile(for deviceUID: String, profileID: String?) {
        if let profileID {
            settingsManager.setAutoEQSelection(for: deviceUID, to: AutoEQSelection(profileID: profileID, isEnabled: true))
        } else {
            settingsManager.setAutoEQSelection(for: deviceUID, to: nil)
        }
        applyAutoEQToTaps(for: deviceUID)
    }

    func setAutoEQEnabled(for deviceUID: String, enabled: Bool) {
        guard var selection = settingsManager.getAutoEQSelection(for: deviceUID) else { return }
        selection.isEnabled = enabled
        settingsManager.setAutoEQSelection(for: deviceUID, to: selection)
        applyAutoEQToTaps(for: deviceUID)
    }

    func getAutoEQSelection(for deviceUID: String) -> AutoEQSelection? {
        settingsManager.getAutoEQSelection(for: deviceUID)
    }

    /// Make the devices that use one profile use another: a preset made from the template they
    /// used. Each device keeps its correction on or off.
    func switchAutoEQProfile(from oldID: String, to newID: String, onDevices deviceUIDs: [String]) {
        for uid in deviceUIDs {
            guard let selection = settingsManager.getAutoEQSelection(for: uid), selection.profileID == oldID else { continue }
            settingsManager.setAutoEQSelection(for: uid, to: AutoEQSelection(profileID: newID, isEnabled: selection.isEnabled))
            applyAutoEQToTaps(for: uid)
        }
    }

    // MARK: - AutoEQ Preview

    /// Makes a device play `profile` (nil: no correction) instead of its stored AutoEQ, until
    /// `endAutoEQPreview(on:)`. Nothing is stored, so a profile can be heard saved or not.
    func previewAutoEQ(_ profile: AutoEQProfile?, on deviceUID: String) {
        if let current = autoEQPreviews[deviceUID], current == profile { return }
        autoEQPreviews.updateValue(profile, forKey: deviceUID)
        applyAutoEQToTaps(for: deviceUID)
    }

    /// The device plays its stored AutoEQ again.
    func endAutoEQPreview(on deviceUID: String) {
        guard autoEQPreviews.removeValue(forKey: deviceUID) != nil else { return }
        applyAutoEQToTaps(for: deviceUID)
    }

    /// Re-apply a preset to every tap whose device uses it (after it was edited and saved).
    func reapplyAutoEQProfile(id profileID: String) {
        for tap in taps.values {
            guard let deviceUID = tap.currentDeviceUID,
                  settingsManager.getAutoEQSelection(for: deviceUID)?.profileID == profileID else { continue }
            applyAutoEQToTap(tap)
        }
    }

    var autoEQPreampEnabled: Bool {
        settingsManager.autoEQPreampEnabled
    }

    func setAutoEQPreampEnabled(_ enabled: Bool) {
        settingsManager.autoEQPreampEnabled = enabled
        for tap in taps.values {
            tap.setAutoEQPreampEnabled(enabled)
        }
    }

    func setLoudnessCompensationEnabled(_ enabled: Bool) {
        for tap in taps.values {
            tap.updateLoudnessCompensation(volume: effectiveLoudnessVolume(for: tap), enabled: enabled)
        }
    }

    func setLoudnessEqualizationEnabled(_ enabled: Bool) {
        var settings = LoudnessEqualizerSettings()
        settings.enabled = enabled
        for tap in taps.values {
            tap.updateLoudnessEqualization(settings)
        }
    }

    /// Apply AutoEQ profile to all taps currently routed to the given device.
    private func applyAutoEQToTaps(for deviceUID: String) {
        for tap in taps.values {
            guard tap.currentDeviceUIDs.contains(deviceUID) else { continue }
            applyAutoEQToTap(tap)
        }
    }

    /// Synchronous in-memory AutoEQ profile lookup. nil = not yet cached.
    private func autoEQProfileForActivation(deviceUID: String) -> AutoEQProfile? {
        guard let device = deviceMonitor.device(for: deviceUID), device.supportsAutoEQ else { return nil }
        if let preview = autoEQPreviews[deviceUID] { return preview }
        guard let selection = settingsManager.getAutoEQSelection(for: deviceUID),
              let profile = autoEQProfileManager.profile(for: selection.profileID) else { return nil }
        return activeAutoEQProfile(profile, correctionEnabled: selection.isEnabled)
    }

    /// The profile handed to the processor. With the correction switched off, the filters are
    /// dropped but the preamp stays. With `levelMatched`, the level the correction takes away
    /// (or adds) is applied too (`levelMatchDB`), so switching the correction on and off keeps
    /// the same perceived level. The preset itself is left as it is.
    static func activeAutoEQProfile(
        _ profile: AutoEQProfile, correctionEnabled: Bool, levelMatched: Bool
    ) -> AutoEQProfile {
        guard !correctionEnabled else { return profile }
        var preampOnly = profile
        if levelMatched, let change = AutoEQResponse.perceivedLevelChangeDB(profile) {
            preampOnly.levelMatchDB = Float(change)
        }
        preampOnly.filters = []
        preampOnly.curve = []
        return preampOnly
    }

    /// `activeAutoEQProfile` with the level matching chosen in Settings.
    func activeAutoEQProfile(_ profile: AutoEQProfile, correctionEnabled: Bool) -> AutoEQProfile {
        Self.activeAutoEQProfile(
            profile, correctionEnabled: correctionEnabled,
            levelMatched: settingsManager.appSettings.autoEQLevelMatchEnabled)
    }

    /// Re-applies AutoEQ to every tap (after the level matching setting changed).
    func reapplyAllAutoEQ() {
        for tap in taps.values {
            applyAutoEQToTap(tap)
        }
    }

    private func tapInitialState(forApp app: AudioApp, primaryDeviceUID: String, deviceVolume: Float) -> TapInitialState {
        var loudnessEqSettings = LoudnessEqualizerSettings()
        loudnessEqSettings.enabled = settingsManager.appSettings.loudnessEqualizationEnabled
        return TapInitialState(
            eqSettings: settingsManager.getEQSettings(for: app.persistenceIdentifier),
            autoEQProfile: autoEQProfileForActivation(deviceUID: primaryDeviceUID),
            autoEQPreampEnabled: settingsManager.autoEQPreampEnabled,
            loudnessVolume: deviceVolume * volumeState.getVolume(for: app.id),
            loudnessCompensationEnabled: settingsManager.appSettings.loudnessCompensationEnabled,
            loudnessEqualizerSettings: loudnessEqSettings
        )
    }

    /// Applies the AutoEQ of the tap's devices: the first device's to the tap's main chain, and
    /// each device's to its own buffer (a tap on several devices renders each separately).
    /// Skips AutoEQ entirely for devices that don't support it (speakers, HDMI, etc.).
    /// If a profile isn't loaded yet, triggers an async fetch and applies it when ready.
    private func applyAutoEQToTap(_ tap: any ProcessTapControlling) {
        guard let primaryUID = tap.currentDeviceUID else { return }
        applyAutoEQ(of: primaryUID, to: tap, stillApplies: { tap.currentDeviceUID == primaryUID }) { profile in
            tap.updateAutoEQProfile(profile)
        }
        for uid in tap.currentDeviceUIDs {
            applyAutoEQ(of: uid, to: tap, stillApplies: { tap.currentDeviceUIDs.contains(uid) }) { profile in
                tap.updateAutoEQProfile(profile, for: uid)
            }
        }
    }

    private func applyAutoEQ(
        of deviceUID: String,
        to tap: any ProcessTapControlling,
        stillApplies: @escaping @MainActor () -> Bool,
        apply: @escaping @MainActor (AutoEQProfile?) -> Void
    ) {
        // Skip AutoEQ for non-headphone devices (or if device not found in monitor)
        guard let device = deviceMonitor.device(for: deviceUID) else {
            logger.debug("AutoEQ skip for \(tap.app.name): device \(deviceUID) not found in monitor")
            return
        }
        guard device.supportsAutoEQ else {
            apply(nil)
            logger.debug("AutoEQ skip for \(tap.app.name): \(device.name) doesn't support AutoEQ")
            return
        }

        // A preview on this device: it plays the profile it was given
        if let preview = autoEQPreviews[deviceUID] {
            apply(preview)
            return
        }

        guard let selection = settingsManager.getAutoEQSelection(for: deviceUID) else {
            apply(nil)
            logger.debug("AutoEQ skip for \(tap.app.name): no selection for \(device.name)")
            return
        }

        // Try in-memory first (instant)
        if let profile = autoEQProfileManager.profile(for: selection.profileID) {
            apply(activeAutoEQProfile(profile, correctionEnabled: selection.isEnabled))
            return
        }

        // Profile not loaded yet — fetch asynchronously
        apply(nil)
        Task { @MainActor in
            guard let profile = await autoEQProfileManager.resolveProfile(for: selection.profileID) else { return }
            // Verify the tap is still routed to the same device
            guard stillApplies() else { return }
            guard let latestSelection = settingsManager.getAutoEQSelection(for: deviceUID),
                  latestSelection.profileID == selection.profileID else { return }
            apply(self.activeAutoEQProfile(profile, correctionEnabled: latestSelection.isEnabled))
        }
    }

    /// Sets the system default output device, routes followsDefault apps, and registers
    /// an echo so the resulting CoreAudio callback is consumed rather than treated as
    /// an external change.
    /// UI code should call this instead of `deviceVolumeMonitor.setDefaultDevice` directly.
    @discardableResult
    func setDefaultOutputDevice(_ deviceID: AudioDeviceID) -> Bool {
        guard deviceVolumeMonitor.setDefaultDevice(deviceID) else { return false }
        if let uid = deviceMonitor.outputDevices.first(where: { $0.id == deviceID })?.uid {
            outputEchoTracker.increment(uid)
            pendingExternalOutputUID = nil
            routeFollowsDefaultApps(to: uid)
        }
        return true
    }

    /// Sets the output device for an app.
    /// - Parameters:
    ///   - app: The app to route
    ///   - deviceUID: The device UID to route to, or nil to follow system default
    func setDevice(for app: AudioApp, deviceUID: String?) {
        if let deviceUID = deviceUID {
            // Explicit device selection - stop following default
            followsDefault.remove(app.id)
            // Defensive: re-persist routing even if in-memory state matches,
            // to guard against settings file corruption or incomplete prior writes
            settingsManager.setDeviceRouting(for: app.persistenceIdentifier, deviceUID: deviceUID)

            // If transitioning from follows-default to explicit and tap has a stream-specific
            // source, refresh to mixdown so it won't go stale when the default changes later.
            if let tap = taps[app.id], tap.tapSourceDeviceUID != nil {
                Task {
                    do {
                        try await tap.refreshTapSource(nil)
                        self.applyTapOutputState(to: tap, for: app.id)
                    } catch {
                        self.logger.error("Failed to refresh tap source for \(app.name): \(error)")
                    }
                }
            }

            guard appDeviceRouting[app.id] != deviceUID else { return }
            appDeviceRouting[app.id] = deviceUID
        } else {
            // "System Audio" selected - follow default
            followsDefault.insert(app.id)
            settingsManager.setFollowDefault(for: app.persistenceIdentifier)

            // Route to current default (if available)
            guard let defaultUID = deviceVolumeMonitor.defaultDeviceUID else {
                // No default available yet - routing will happen when default becomes available
                // via handleDefaultDeviceChanged callback
                logger.warning("No default device available for \(app.name), will route when available")
                return
            }
            guard appDeviceRouting[app.id] != defaultUID else { return }
            appDeviceRouting[app.id] = defaultUID
        }

        // Switch tap if needed
        guard let targetUID = appDeviceRouting[app.id] else { return }
        let preferredTapSourceUID = preferredTapSourceDeviceUID(forOutputUIDs: [targetUID], isFollowsDefault: followsDefault.contains(app.id))
        if let tap = taps[app.id] {
            Task {
                do {
                    // Its correction and gain, before it plays there
                    try await self.moveTap(tap, to: .device(targetUID), preferredTapSourceDeviceUID: preferredTapSourceUID)
                    self.applyAutoEQToTap(tap)
                    self.logger.debug("Switched \(app.name) to device: \(targetUID)")
                } catch {
                    self.logger.error("Failed to switch device for \(app.name): \(error.localizedDescription)")
                }
            }
        } else {
            ensureTapExists(for: app, deviceUID: targetUID)
        }
    }

    func getDeviceUID(for app: AudioApp) -> String? {
        appDeviceRouting[app.id]
    }

    /// Returns true if the app follows system default device
    func isFollowingDefault(for app: AudioApp) -> Bool {
        followsDefault.contains(app.id)
    }

    /// True while an app plays on its own multi-device selection (multi mode with at least one
    /// selected device connected). Those outputs were chosen explicitly, so a change of the
    /// default output device does not concern the app: its tap is left exactly as it is.
    /// False for a multi-mode app that fell back to the default because every selected device
    /// is gone; that one follows the default like a single-device app.
    func isMultiRouted(_ pid: pid_t) -> Bool {
        guard volumeState.getDeviceSelectionMode(for: pid) == .multi else { return false }
        return volumeState.getSelectedDeviceUIDs(for: pid).contains { deviceMonitor.device(for: $0) != nil }
    }

    /// Whether an app's tap may capture the default device's own stream (see
    /// `preferredTapSourceDeviceUID`). Never for a multi-routed app: its tap must survive
    /// default changes untouched, which only the device-independent mixdown capture does.
    private func tapSourceFollowsDefault(_ pid: pid_t) -> Bool {
        followsDefault.contains(pid) && !isMultiRouted(pid)
    }

    // MARK: - Multi-Device Selection

    /// Gets the device selection mode for an app
    func getDeviceSelectionMode(for app: AudioApp) -> DeviceSelectionMode {
        volumeState.getDeviceSelectionMode(for: app.id)
    }

    /// Sets the device selection mode for an app.
    /// Triggers tap reconfiguration when mode changes.
    func setDeviceSelectionMode(for app: AudioApp, to mode: DeviceSelectionMode) {
        let previousMode = volumeState.getDeviceSelectionMode(for: app.id)
        volumeState.setDeviceSelectionMode(for: app.id, to: mode, identifier: app.persistenceIdentifier)

        guard previousMode != mode else { return }

        Task {
            await updateTapForCurrentMode(for: app)
        }
    }

    /// Gets the selected device UIDs for multi-mode
    func getSelectedDeviceUIDs(for app: AudioApp) -> Set<String> {
        volumeState.getSelectedDeviceUIDs(for: app.id)
    }

    /// Sets the selected device UIDs for multi-mode.
    /// Triggers tap reconfiguration when in multi mode.
    func setSelectedDeviceUIDs(for app: AudioApp, to uids: Set<String>) {
        let previousUIDs = volumeState.getSelectedDeviceUIDs(for: app.id)
        volumeState.setSelectedDeviceUIDs(for: app.id, to: uids, identifier: app.persistenceIdentifier)

        guard previousUIDs != uids,
              getDeviceSelectionMode(for: app) == .multi else { return }

        Task {
            await updateTapForCurrentMode(for: app)
        }
    }

    /// Updates tap configuration based on current mode and selected devices
    private func updateTapForCurrentMode(for app: AudioApp) async {
        let mode = getDeviceSelectionMode(for: app)

        let deviceUIDs: [String]
        switch mode {
        case .single:
            if isFollowingDefault(for: app), let defaultUID = deviceVolumeMonitor.defaultDeviceUID {
                deviceUIDs = [defaultUID]
                // Default changes were not applied to this app while it was multi-routed
                appDeviceRouting[app.id] = defaultUID
            } else if let deviceUID = appDeviceRouting[app.id] {
                deviceUIDs = [deviceUID]
            } else if let defaultUID = deviceVolumeMonitor.defaultDeviceUID {
                deviceUIDs = [defaultUID]
            } else {
                logger.warning("No device available for \(app.name) in single mode")
                return
            }

        case .multi:
            // Connected devices only: the selection keeps a device that is unplugged while
            // the app falls back to the default, and an aggregate cannot include it.
            let selectedUIDs = getSelectedDeviceUIDs(for: app)
                .filter { deviceMonitor.device(for: $0) != nil }
                .sorted()
            if selectedUIDs.isEmpty {
                return
            }
            deviceUIDs = selectedUIDs
        }

        // Update or create tap with the device set
        if let tap = taps[app.id] {
            // Tap exists - update devices
            if tap.currentDeviceUIDs != deviceUIDs {
                do {
                    let preferredTapSourceUID = preferredTapSourceDeviceUID(forOutputUIDs: deviceUIDs, isFollowsDefault: tapSourceFollowsDefault(app.id))
                    try await moveTap(tap, to: .devices(deviceUIDs), preferredTapSourceDeviceUID: preferredTapSourceUID)
                    applyAutoEQToTap(tap)
                    logger.debug("Updated \(app.name) to \(deviceUIDs.count) device(s)")
                } catch {
                    logger.error("Failed to update devices for \(app.name): \(error.localizedDescription)")
                }
            }
        } else {
            // No tap exists - create one
            ensureTapWithDevices(for: app, deviceUIDs: deviceUIDs)
        }
    }

    /// Creates a tap with the specified device UIDs
    private func ensureTapWithDevices(for app: AudioApp, deviceUIDs: [String]) {
        guard !deviceUIDs.isEmpty else { return }
        guard taps[app.id] == nil else { return }
        guard permission.status == .authorized else { return }
        guard !isCallPassthrough(app) else { return }
        releaseStaleTaps(conflictingWith: app)

        let preferredTapSourceUID = preferredTapSourceDeviceUID(forOutputUIDs: deviceUIDs, isFollowsDefault: tapSourceFollowsDefault(app.id))
        do {
            let tap = try tapFactory(app, deviceUIDs, preferredTapSourceUID)
            applyTapOutputState(to: tap, for: app.id, deviceUIDs: deviceUIDs)
            prepareOutputs(of: tap, for: deviceUIDs)

            let initial = tapInitialState(
                forApp: app,
                primaryDeviceUID: deviceUIDs[0],
                deviceVolume: tap.currentDeviceVolume
            )
            try tap.activate(initial: initial)
            taps[app.id] = tap

            // Catalog AutoEQ may not have been cached yet — kick off async resolve.
            // A tap on several devices also needs each device's own correction.
            if initial.autoEQProfile == nil || deviceUIDs.count > 1 {
                applyAutoEQToTap(tap)
            }

            logger.debug("Created tap for \(app.name) on \(deviceUIDs.count) device(s)")
        } catch {
            logger.error("Failed to create tap for \(app.name): \(error.localizedDescription)")
        }
    }

    func applyPersistedSettings() {
        guard permission.status == .authorized else { return }
        // New taps, released ones and changed settings all change what the guard holds
        defer { reconcileStartGuard() }

        // Warm the AutoEQ cache for every (app, device) selection so that subsequent
        // tap activations can apply correction synchronously inside activate(initial:)
        // instead of falling back to the async resolve path. Imported profiles are
        // already loaded by AutoEQProfileManager.init.
        let selectedProfileIDs: Set<String> = Set(apps.compactMap { app -> String? in
            let deviceUID = appDeviceRouting[app.id] ?? deviceVolumeMonitor.defaultDeviceUID
            guard let deviceUID, let selection = settingsManager.getAutoEQSelection(for: deviceUID) else { return nil }
            return selection.isEnabled ? selection.profileID : nil
        })
        let manager = autoEQProfileManager
        Task { @MainActor in
            for id in selectedProfileIDs where manager.profile(for: id) == nil {
                _ = await manager.resolveProfile(for: id)
            }
        }

        for app in apps {
            guard !appliedPIDs.contains(app.id) else { continue }
            guard !settingsManager.isIgnored(app.persistenceIdentifier) else { continue }
            // Call passthrough: leave apps capturing input untapped for the
            // duration of the call. releaseCallPassthroughTaps() cleared
            // appliedPIDs, so the tap is re-provisioned here once input stops.
            guard !isCallPassthrough(app) else { continue }

            // Load saved device selection mode (single vs multi)
            let savedMode = volumeState.loadSavedDeviceSelectionMode(for: app.id, identifier: app.persistenceIdentifier)
            let mode = savedMode ?? .single

            // Load saved volume, mute, and boost state
            let savedVolume = volumeState.loadSavedVolume(for: app.id, identifier: app.persistenceIdentifier)
            let savedMute = volumeState.loadSavedMute(for: app.id, identifier: app.persistenceIdentifier)
            _ = volumeState.loadSavedBoost(for: app.id, identifier: app.persistenceIdentifier)

            // Handle multi-device mode
            if mode == .multi {
                if let savedUIDs = volumeState.loadSavedSelectedDeviceUIDs(for: app.id, identifier: app.persistenceIdentifier),
                   !savedUIDs.isEmpty {
                    // Filter to currently available devices, maintaining deterministic order
                    let availableUIDs = savedUIDs.filter { deviceMonitor.device(for: $0) != nil }
                        .sorted()  // Deterministic ordering
                    if !availableUIDs.isEmpty {
                        logger.debug("Restoring multi-device mode for \(app.name) with \(availableUIDs.count) device(s)")
                        ensureTapWithDevices(for: app, deviceUIDs: availableUIDs)

                        // Mark as applied if tap created successfully
                        guard taps[app.id] != nil else { continue }
                        // Set primary device routing so the UI row renders
                        appDeviceRouting[app.id] = availableUIDs[0]
                        appliedPIDs.insert(app.id)

                        // Apply volume (with boost) and mute
                        if savedVolume != nil {
                            if let tap = taps[app.id] {
                                applyTapOutputState(to: tap, for: app.id, deviceUIDs: availableUIDs)
                            }
                        }
                        if let muted = savedMute, muted {
                            taps[app.id]?.isMuted = true
                        }
                        continue  // Skip single-device path
                    }
                    // All saved devices unavailable - fall through to single-device mode
                    logger.debug("All multi-mode devices unavailable for \(app.name), falling back to single mode")
                }
            }

            // Single-device mode (or multi-mode fallback)
            let deviceUID: String
            if settingsManager.isFollowingDefault(for: app.persistenceIdentifier) {
                // App follows system default (new app or explicitly set to follow)
                followsDefault.insert(app.id)
                guard let defaultUID = deviceVolumeMonitor.defaultDeviceUID else {
                    logger.warning("No default device available for \(app.name), deferring setup")
                    continue
                }
                deviceUID = defaultUID
                logger.debug("App \(app.name) follows system default: \(deviceUID)")
            } else if let savedDeviceUID = settingsManager.getDeviceRouting(for: app.persistenceIdentifier),
                      deviceMonitor.device(for: savedDeviceUID) != nil {
                // Explicit device routing exists and device is available
                deviceUID = savedDeviceUID
                logger.debug("Applying saved device routing to \(app.name): \(deviceUID)")
            } else {
                // Saved device temporarily unavailable: fall back to system default for now
                // Don't persist - keep original device preference for when it reconnects
                followsDefault.insert(app.id)
                guard let defaultUID = deviceVolumeMonitor.defaultDeviceUID else {
                    logger.warning("No default device for \(app.name), deferring setup")
                    continue
                }
                deviceUID = defaultUID
                logger.debug("App \(app.name) device temporarily unavailable, using default: \(deviceUID)")
            }
            appDeviceRouting[app.id] = deviceUID

            // If a tap already exists but is on the wrong device (e.g., app reappeared
            // after the default changed while it was absent), switch it.
            if let existingTap = taps[app.id], existingTap.currentDeviceUIDs != [deviceUID] {
                let preferredSource = preferredTapSourceDeviceUID(forOutputUIDs: [deviceUID], isFollowsDefault: followsDefault.contains(app.id))
                Task {
                    do {
                        // Its correction and gain, before it plays there
                        try await self.moveTap(existingTap, to: .device(deviceUID), preferredTapSourceDeviceUID: preferredSource)
                        self.applyAutoEQToTap(existingTap)
                    } catch {
                        self.logger.error("Failed to re-route \(app.name) to \(deviceUID): \(error.localizedDescription)")
                    }
                }
                appliedPIDs.insert(app.id)
                continue
            }

            // Always create tap for audio apps (always-on strategy)
            ensureTapExists(for: app, deviceUID: deviceUID)

            // Only mark as applied if tap was successfully created
            // This allows retry on next applyPersistedSettings() call if tap failed
            guard taps[app.id] != nil else { continue }
            appliedPIDs.insert(app.id)

            if savedVolume != nil {
                let effective = effectiveVolume(for: app.id, deviceUIDs: [deviceUID])
                let displayPercent = Int(effective * 100)
                logger.debug("Applying saved volume \(displayPercent)% (with boost) to \(app.name)")
                taps[app.id]?.volume = effective
            }

            if let muted = savedMute, muted {
                logger.debug("Applying saved mute state to \(app.name)")
                taps[app.id]?.isMuted = true
            }
        }
    }

    private func ensureTapExists(for app: AudioApp, deviceUID: String) {
        guard taps[app.id] == nil else { return }
        guard permission.status == .authorized else { return }
        guard !isCallPassthrough(app) else { return }
        releaseStaleTaps(conflictingWith: app)

        let preferredTapSourceUID = preferredTapSourceDeviceUID(forOutputUIDs: [deviceUID], isFollowsDefault: followsDefault.contains(app.id))
        do {
            let tap = try tapFactory(app, [deviceUID], preferredTapSourceUID)
            applyTapOutputState(to: tap, for: app.id, deviceUIDs: [deviceUID])

            let initial = tapInitialState(
                forApp: app,
                primaryDeviceUID: deviceUID,
                deviceVolume: tap.currentDeviceVolume
            )
            try tap.activate(initial: initial)
            taps[app.id] = tap

            // Catalog AutoEQ may not have been cached yet — kick off async resolve.
            // Imported profiles always hit the synchronous path above.
            if initial.autoEQProfile == nil {
                applyAutoEQToTap(tap)
            }

            logger.debug("Created tap for \(app.name)")
        } catch {
            logger.error("Failed to create tap for \(app.name): \(error.localizedDescription)")
        }
    }

    /// Ensures system default matches highest-priority alive connected device.
    /// Routes followsDefault apps and switches their taps if default changes.
    /// Returns the resolved target UID.
    @discardableResult
    private func reEvaluateOutputDefault(excluding: String? = nil) -> String? {
        guard let target = Self.resolveHighestPriority(
            priorityOrder: settingsManager.devicePriorityOrder,
            connectedDevices: outputDevices,
            excluding: excluding,
            isAlive: isAliveCheck
        ) else { return nil }

        let currentDefault = deviceVolumeMonitor.defaultDeviceUID
        if target.uid != currentDefault {
            if deviceVolumeMonitor.setDefaultDevice(target.id) {
                outputEchoTracker.increment(target.uid)
                logger.info("System default → \(target.name)")
            }
        }

        routeFollowsDefaultApps(to: target.uid)
        return target.uid
    }

    /// Ensures system default input matches highest-priority alive connected input device.
    /// Returns the resolved target UID.
    @discardableResult
    private func reEvaluateInputDefault(excluding: String? = nil) -> String? {
        guard let target = Self.resolveHighestPriority(
            priorityOrder: settingsManager.inputDevicePriorityOrder,
            connectedDevices: inputDevices,
            excluding: excluding,
            isAlive: isAliveCheck
        ) else { return nil }

        if target.uid != deviceVolumeMonitor.defaultInputDeviceUID {
            if deviceVolumeMonitor.setDefaultInputDevice(target.id) {
                inputEchoTracker.increment(target.uid)
                logger.info("Default input → \(target.name)")
            }
        }
        return target.uid
    }

    /// Routes all followsDefault apps to the given device UID and switches their taps.
    /// Early-exits if all apps are already routed to the target (avoids unnecessary tap switches).
    private func routeFollowsDefaultApps(to targetUID: String) {
        // An app playing on its own multi-device selection keeps it: re-routing it here would
        // collapse its outputs to the new default alone. Its tap is not touched at all, so the
        // default change does not disturb its audio.
        let followers = followsDefault.filter { !isMultiRouted($0) }
        guard !followers.allSatisfy({ appDeviceRouting[$0] == targetUID }) else { return }

        for pid in followers {
            appDeviceRouting[pid] = targetUID
        }

        // Every live tap, not only the apps streaming right now. An app often stops its output
        // for a moment while the devices change (AirPods connecting, for instance): it leaves
        // `apps`, but keeps its tap for the cleanup grace period. Skipped here, that tap came
        // back on the old device once the app played again, and stayed there, silent on the
        // new default, until the user switched outputs by hand.
        var tapsToSwitch: [(app: AudioApp, tap: any ProcessTapControlling)] = []
        for (pid, tap) in taps where followers.contains(pid) {
            tapsToSwitch.append((tap.app, tap))
        }
        guard !tapsToSwitch.isEmpty else { return }

        Task {
            for (app, tap) in tapsToSwitch {
                do {
                    let preferredTapSourceUID = self.preferredTapSourceDeviceUID(forOutputUIDs: [targetUID], isFollowsDefault: true)
                    // Its correction and gain, before it plays there
                    try await self.moveTap(tap, to: .device(targetUID), preferredTapSourceDeviceUID: preferredTapSourceUID)
                    self.applyAutoEQToTap(tap)
                } catch {
                    self.logger.error("Failed to switch \(app.name) to \(targetUID): \(error.localizedDescription)")
                }
            }
        }
    }

    /// Called when device disappears - updates routing and switches taps immediately
    private func handleDeviceDisconnected(_ deviceUID: String, name deviceName: String) {
        // Clean up alive watcher — use UID lookup since device is already removed from monitor
        removeAliveWatcher(forUID: deviceUID)

        if pendingExternalOutputUID == deviceUID {
            pendingExternalOutputUID = nil
        }

        // Snapshot before async callbacks can update it
        let wasDefaultOutput = deviceUID == deviceVolumeMonitor.defaultDeviceUID

        // Use priority-based fallback (resolve checks isDeviceAlive internally)
        let fallbackDevice = Self.resolveHighestPriority(
            priorityOrder: settingsManager.devicePriorityOrder,
            connectedDevices: outputDevices,
            excluding: deviceUID,
            isAlive: isAliveCheck
        )

        var affectedApps: [AudioApp] = []
        var singleModeTapsToSwitch: [(tap: any ProcessTapControlling, fallbackUID: String)] = []
        var multiModeTapsToUpdate: [(tap: any ProcessTapControlling, remainingUIDs: [String])] = []

        // Iterate over taps instead of apps - apps list may be empty if disconnected device
        // was the system default (CoreAudio removes app from process list when output disappears)
        for tap in taps.values {
            let app = tap.app
            let mode = getDeviceSelectionMode(for: app)

            // Check if this tap uses the disconnected device
            guard tap.currentDeviceUIDs.contains(deviceUID) else { continue }

            affectedApps.append(app)

            if mode == .multi && tap.currentDeviceUIDs.count > 1 {
                // Multi-device mode: remove disconnected device, keep others
                let remainingUIDs = tap.currentDeviceUIDs.filter { $0 != deviceUID }.sorted()
                if !remainingUIDs.isEmpty {
                    multiModeTapsToUpdate.append((tap: tap, remainingUIDs: remainingUIDs))
                    // Update in-memory selection to remove disconnected device (don't persist)
                    var currentSelection = volumeState.getSelectedDeviceUIDs(for: app.id)
                    currentSelection.remove(deviceUID)
                    volumeState.setSelectedDeviceUIDs(for: app.id, to: currentSelection, identifier: nil)
                    continue
                }
                // All devices gone in multi-mode, fall through to single-device fallback
            }

            // Single-device mode (or multi-mode with no remaining devices): switch to fallback
            if let fallback = fallbackDevice {
                appDeviceRouting[app.id] = fallback.uid
                // Set to follow default in-memory (UI shows "System Audio")
                // Don't persist - original device preference stays in settings for reconnection
                followsDefault.insert(app.id)
                singleModeTapsToSwitch.append((tap: tap, fallbackUID: fallback.uid))
            } else {
                logger.error("No fallback device available for \(app.name)")
            }
        }

        // Execute device switches
        if !singleModeTapsToSwitch.isEmpty || !multiModeTapsToUpdate.isEmpty {
            Task {
                // Handle single-mode switches — source device is dead, skip crossfade
                for (tap, fallbackUID) in singleModeTapsToSwitch {
                    do {
                        let preferredTapSourceUID = self.preferredTapSourceDeviceUID(forOutputUIDs: [fallbackUID], isFollowsDefault: true)
                        // Its correction and gain, before it plays there
                        try await self.moveTap(tap, to: .device(fallbackUID), preferredTapSourceDeviceUID: preferredTapSourceUID, sourceDeviceDead: true)
                        self.applyAutoEQToTap(tap)
                    } catch {
                        self.logger.error("Failed to switch \(tap.app.name) to fallback: \(error.localizedDescription)")
                    }
                }

                // Handle multi-mode updates (remove disconnected device from aggregate)
                // Source device is dead, skip crossfade
                for (tap, remainingUIDs) in multiModeTapsToUpdate {
                    do {
                        let preferredTapSourceUID = self.preferredTapSourceDeviceUID(forOutputUIDs: remainingUIDs, isFollowsDefault: self.tapSourceFollowsDefault(tap.app.id))
                        try await self.moveTap(tap, to: .devices(remainingUIDs), preferredTapSourceDeviceUID: preferredTapSourceUID, sourceDeviceDead: true)
                        // The first device may have changed, and with it the main chain's correction
                        self.applyAutoEQToTap(tap)
                        self.logger.debug("Removed \(deviceName) from \(tap.app.name) multi-device output")
                    } catch {
                        self.logger.error("Failed to update \(tap.app.name) devices: \(error.localizedDescription)")
                    }
                }
            }
        }

        if !affectedApps.isEmpty {
            let fallbackName = fallbackDevice?.name ?? "none"
            logger.info("\(deviceName) disconnected, \(affectedApps.count) app(s) affected")
            if settingsManager.appSettings.showDeviceDisconnectAlerts {
                showDisconnectNotification(deviceName: deviceName, fallbackName: fallbackName, affectedApps: affectedApps)
            }
        }

        // If the disconnected device was the system default, override to priority fallback
        if wasDefaultOutput {
            reEvaluateOutputDefault(excluding: deviceUID)
        }
    }

    /// Called when a device appears - switches pinned apps back to their preferred device
    private func handleDeviceConnected(_ deviceUID: String, name deviceName: String) {
        // Register newly connected device in priority list
        settingsManager.ensureDeviceInPriority(deviceUID)

        var affectedApps: [AudioApp] = []
        var tapsToSwitch: [any ProcessTapControlling] = []

        // Iterate over taps for consistency with handleDeviceDisconnected
        for tap in taps.values {
            let app = tap.app

            // Skip apps that are PERSISTED as following default - they don't have explicit device preferences
            // Note: in-memory followsDefault may include temporarily displaced apps, so check persisted state
            guard !settingsManager.isFollowingDefault(for: app.persistenceIdentifier) else { continue }

            // Check if this app was pinned to the reconnected device (from persisted settings)
            let persistedUID = settingsManager.getDeviceRouting(for: app.persistenceIdentifier)
            guard persistedUID == deviceUID else { continue }

            // App was pinned to this device - switch it back
            guard appDeviceRouting[app.id] != deviceUID else { continue }

            affectedApps.append(app)
            appDeviceRouting[app.id] = deviceUID
            // Remove from followsDefault since we're restoring explicit routing
            followsDefault.remove(app.id)
            tapsToSwitch.append(tap)
        }

        if !tapsToSwitch.isEmpty {
            Task {
                for tap in tapsToSwitch {
                    do {
                        let preferredTapSourceUID = self.preferredTapSourceDeviceUID(forOutputUIDs: [deviceUID], isFollowsDefault: false)
                        // Its correction and gain, before it plays there
                        try await self.moveTap(tap, to: .device(deviceUID), preferredTapSourceDeviceUID: preferredTapSourceUID)
                        self.applyAutoEQToTap(tap)
                    } catch {
                        self.logger.error("Failed to switch \(tap.app.name) back to \(deviceName): \(error.localizedDescription)")
                    }
                }
            }
        }

        // Second pass: restore multi-device apps that had this device in their selection
        var multiModeTapsToUpdate: [any ProcessTapControlling] = []
        for tap in taps.values {
            let app = tap.app
            guard settingsManager.getDeviceSelectionMode(for: app.persistenceIdentifier) == .multi else { continue }
            guard let persistedUIDs = settingsManager.getSelectedDeviceUIDs(for: app.persistenceIdentifier),
                  persistedUIDs.contains(deviceUID) else { continue }
            let currentUIDs = volumeState.getSelectedDeviceUIDs(for: app.id)
            // Already playing on it. (When every selected device was gone, the device stayed in
            // the selection while the tap fell back to the default: that one must come back.)
            guard !(currentUIDs.contains(deviceUID) && tap.currentDeviceUIDs.contains(deviceUID)) else { continue }

            // Add the reconnected device back to in-memory selection
            var updatedUIDs = currentUIDs
            updatedUIDs.insert(deviceUID)
            volumeState.setSelectedDeviceUIDs(for: app.id, to: updatedUIDs, identifier: app.persistenceIdentifier)
            multiModeTapsToUpdate.append(tap)
        }

        if !multiModeTapsToUpdate.isEmpty {
            Task {
                for tap in multiModeTapsToUpdate {
                    await self.updateTapForCurrentMode(for: tap.app)
                }
            }
            logger.info("\(deviceName) reconnected, restored to \(multiModeTapsToUpdate.count) multi-device app(s)")
        }

        if !affectedApps.isEmpty {
            logger.info("\(deviceName) reconnected, switched \(affectedApps.count) app(s) back")
            if settingsManager.appSettings.showDeviceDisconnectAlerts {
                showReconnectNotification(deviceName: deviceName, affectedApps: affectedApps)
            }
        }

        // A default event may precede discovery. Honour that system choice
        // before applying connection-time priorities.
        if let pendingUID = pendingExternalOutputUID,
           deviceMonitor.device(for: pendingUID) != nil {
            acceptDefaultOutput(pendingUID)
            return
        }

        // Priority selects newly connected preferred devices once. Subsequent
        // macOS output changes are authoritative, including Bluetooth changes.
        let currentDefault = deviceVolumeMonitor.defaultDeviceUID
        let isNewDeviceHigherPriority = (deviceUID == Self.resolveHighestPriority(
            priorityOrder: settingsManager.devicePriorityOrder,
            connectedDevices: outputDevices,
            isAlive: isAliveCheck
        )?.uid)

        if let device = deviceMonitor.device(for: deviceUID),
           !isAliveCheck(device.id) {
            installAliveWatcher(deviceID: device.id, uid: deviceUID, name: deviceName)
        }

        if isNewDeviceHigherPriority, deviceUID != currentDefault {
            reEvaluateOutputDefault()
        }
    }

    // MARK: - Alive Watchers

    /// Installs a one-shot HAL listener for kAudioDevicePropertyDeviceIsAlive on a device
    /// that is present but not yet alive. When the device becomes alive, re-runs
    /// handleDeviceConnected so priority is re-evaluated. Self-removes after firing or timeout.
    private func installAliveWatcher(deviceID: AudioDeviceID, uid: String, name: String) {
        guard aliveWatchers[deviceID] == nil else { return }

        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceIsAlive,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )

        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            Task { @MainActor [weak self] in
                guard let self, self.isAliveCheck(deviceID) else { return }
                self.logger.info("Device became alive: \(name) (\(uid)), re-evaluating priority")
                self.removeAliveWatcher(deviceID)
                self.handleDeviceConnected(uid, name: name)
            }
        }

        let status = AudioObjectAddPropertyListenerBlock(deviceID, &address, .main, block)
        guard status == noErr else {
            logger.warning("Failed to install alive watcher for \(name) (\(deviceID)): \(status)")
            return
        }

        let timeoutTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(30))
            guard let self, !Task.isCancelled else { return }
            self.logger.debug("Alive watcher timed out for \(name) (\(uid))")
            self.removeAliveWatcher(deviceID)
        }

        aliveWatchers[deviceID] = (uid: uid, block: block, timeout: timeoutTask)
        logger.debug("Installed alive watcher for \(name) (\(uid))")
    }

    /// Removes a one-shot alive watcher by device ID, cleaning up the HAL listener and timeout.
    private func removeAliveWatcher(_ deviceID: AudioDeviceID) {
        guard let watcher = aliveWatchers.removeValue(forKey: deviceID) else { return }
        watcher.timeout.cancel()

        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceIsAlive,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let status = AudioObjectRemovePropertyListenerBlock(deviceID, &address, .main, watcher.block)
        if status != noErr && status != OSStatus(kAudioHardwareBadObjectError) {
            logger.warning("Failed to remove alive watcher for device \(deviceID): \(status)")
        }
    }

    /// Removes a one-shot alive watcher by device UID. Used during disconnect when the
    /// device is already removed from the monitor's list and device(for:) returns nil.
    private func removeAliveWatcher(forUID uid: String) {
        guard let (deviceID, _) = aliveWatchers.first(where: { $0.value.uid == uid }) else { return }
        removeAliveWatcher(deviceID)
    }

    private func showReconnectNotification(deviceName: String, affectedApps: [AudioApp]) {
        let content = UNMutableNotificationContent()
        content.title = "Audio Device Reconnected"
        content.body = "\"\(deviceName)\" is back. \(affectedApps.count) app(s) switched back."
        content.sound = nil

        let request = UNNotificationRequest(
            identifier: "device-reconnect-\(deviceName)",
            content: content,
            trigger: nil
        )

        UNUserNotificationCenter.current().add(request) { [weak self] error in
            if let error {
                self?.logger.error("Failed to show notification: \(error.localizedDescription)")
            }
        }
    }

    private func showDisconnectNotification(deviceName: String, fallbackName: String, affectedApps: [AudioApp]) {
        let content = UNMutableNotificationContent()
        content.title = "Audio Device Disconnected"
        content.body = "\"\(deviceName)\" disconnected. \(affectedApps.count) app(s) switched to \(fallbackName)"
        content.sound = nil

        let request = UNNotificationRequest(
            identifier: "device-disconnect-\(deviceName)",
            content: content,
            trigger: nil
        )

        UNUserNotificationCenter.current().add(request) { [weak self] error in
            if let error {
                self?.logger.error("Failed to show notification: \(error.localizedDescription)")
            }
        }
    }

    /// Reconcile a missed acknowledgement with the currently observed system output.
    func reconcileDefaultOutput() {
        guard let uid = deviceVolumeMonitor.defaultDeviceUID else { return }
        acceptDefaultOutput(uid)
    }

    /// Accept every observed choice without guessing who initiated it. An old
    /// acknowledgement can share a UID with a newer manual selection, so
    /// consuming an echo must not skip routing that observed selection.
    private func handleDefaultDeviceChanged(_ newDefaultUID: String) {
        _ = outputEchoTracker.consume(newDefaultUID)
        acceptDefaultOutput(newDefaultUID)
    }

    private func acceptDefaultOutput(_ newDefaultUID: String) {
        guard let newDevice = deviceMonitor.device(for: newDefaultUID) else {
            pendingExternalOutputUID = newDefaultUID
            logger.debug("Default changed before device discovery: \(newDefaultUID)")
            return
        }

        pendingExternalOutputUID = nil
        guard isAliveCheck(newDevice.id) else {
            reEvaluateOutputDefault()
            return
        }

        routeFollowsDefaultApps(to: newDefaultUID)
        let affectedApps = apps.filter { followsDefault.contains($0.id) && !isMultiRouted($0.id) }
        if !affectedApps.isEmpty {
            logger.info("Default changed to \(newDevice.name), \(affectedApps.count) app(s) following")
            if settingsManager.appSettings.showDeviceDisconnectAlerts {
                showDefaultChangedNotification(newDeviceName: newDevice.name, affectedApps: affectedApps)
            }
        }
    }

    private func showDefaultChangedNotification(newDeviceName: String, affectedApps: [AudioApp]) {
        let content = UNMutableNotificationContent()
        content.title = "Default Audio Device Changed"
        content.body = "\(affectedApps.count) app(s) switched to \"\(newDeviceName)\""
        content.sound = nil

        let request = UNNotificationRequest(
            identifier: "default-device-changed",
            content: content,
            trigger: nil
        )

        UNUserNotificationCenter.current().add(request) { [weak self] error in
            if let error {
                self?.logger.error("Failed to show notification: \(error.localizedDescription)")
            }
        }
    }

    /// Returns the preferred tap source device UID for stream-specific capture.
    /// See `streamTapSourceUID` for which apps get one.
    private func preferredTapSourceDeviceUID(forOutputUIDs outputUIDs: [String], isFollowsDefault: Bool) -> String? {
        Self.streamTapSourceUID(
            forOutputUIDs: outputUIDs,
            isFollowsDefault: isFollowsDefault,
            defaultUID: deviceVolumeMonitor.defaultDeviceUID,
            isBluetooth: { self.deviceMonitor.device(for: $0)?.id.isBluetoothDevice() ?? false }
        )
    }

    /// The device whose own stream an app's tap captures, or nil for the stereo mixdown.
    ///
    /// Only follows-default apps use stream-specific taps (multichannel preserved, tap always
    /// valid because the app switches device when default changes). Explicitly-routed apps
    /// always use stereo mixdown (nil) — their tap never goes stale when the default changes.
    ///
    /// A Bluetooth default gets the mixdown too. It is stereo, so its own stream holds nothing
    /// the mixdown loses, and that stream can be empty: AirPods Max on a USB-C cable stay the
    /// Bluetooth device in the output list, but macOS plays their audio through a hidden USB
    /// device. A tap on the Bluetooth stream then captures silence while it still mutes the app,
    /// and every app goes quiet (ronitsingh10/FineTune#491). The mixdown follows the app's audio
    /// to whichever device actually plays it.
    static func streamTapSourceUID(
        forOutputUIDs outputUIDs: [String],
        isFollowsDefault: Bool,
        defaultUID: String?,
        isBluetooth: (String) -> Bool
    ) -> String? {
        guard isFollowsDefault else { return nil }
        guard let defaultUID, outputUIDs.contains(defaultUID) else { return nil }
        return isBluetooth(defaultUID) ? nil : defaultUID
    }

    /// Internal rather than private so tests can run a stale pass without waiting out the debounce.
    func cleanupStaleTaps() {
        let activePIDs = Set(apps.map { $0.id })
        let stalePIDs = Set(taps.keys).subtracting(activePIDs)
        let liveObjects = liveProcessObjectIDs
        var needsReprovision = false

        // Cancel cleanup for PIDs that reappeared — but only if bundleID matches.
        // PID reuse by a different app should not rescue the old tap.

        for pid in activePIDs {
            guard let task = pendingCleanup[pid] else { continue }

            let reappearedApp = apps.first { $0.id == pid }
            let existingTap = taps[pid]

            // Same PID, but the processes the tap was built for are gone: a new process
            // reuses the PID (a relaunch or another app). Rebuild instead of rescuing.
            if let existingTap, tapProcessesExited(existingTap, liveObjects: liveObjects) {
                releaseTapImmediately(pid: pid, reason: "the PID now belongs to a new process")
                needsReprovision = true
                continue
            }

            if let reappearedApp, let existingTap,
               reappearedApp.bundleID != existingTap.app.bundleID {
                // PID was reused by a different app — let the old tap be destroyed
                logger.debug("PID \(pid) reused by different app (\(reappearedApp.bundleID ?? "nil") vs \(existingTap.app.bundleID ?? "nil")), not cancelling cleanup")
                continue
            }

            pendingCleanup.removeValue(forKey: pid)
            task.cancel()
            // Don't remove from appliedPIDs — the tap is still alive and the aggregate
            // device is still running. The process just transiently stopped audio I/O
            // during a device change (kAudioProcessPropertyIsRunning flicker).
            // Device routing is already handled by routeFollowsDefaultApps (follows-default,
            // which switches pending taps too) or stays put (explicit routing). Re-processing would cause an unnecessary
            // crossfade that interrupts audio.
            logger.debug("Cancelled pending cleanup for PID \(pid) - app reappeared")
        }

        // Schedule cleanup for newly stale PIDs (with grace period)
        for pid in stalePIDs {
            // The grace period is for apps that paused or flickered during a device change:
            // their process objects stay in Core Audio. Once those are gone (the app quit or
            // crashed), the tap can't carry the app's audio again, and keeping it lets macOS
            // attach the app's next launch to it, which then plays through two taps at once.
            if let tap = taps[pid], tapProcessesExited(tap, liveObjects: liveObjects) {
                releaseTapImmediately(pid: pid, reason: "its processes exited")
                continue
            }
            guard pendingCleanup[pid] == nil else { continue }  // Already pending

            pendingCleanup[pid] = Task { @MainActor in
                try? await Task.sleep(for: .seconds(30))
                guard !Task.isCancelled else { return }

                // Double-check still stale
                let currentPIDs = Set(self.apps.map { $0.id })
                guard !currentPIDs.contains(pid) else {
                    self.pendingCleanup.removeValue(forKey: pid)
                    return
                }

                // Now safe to cleanup
                if let tap = self.taps.removeValue(forKey: pid) {
                    tap.invalidate()
                    self.logger.debug("Cleaned up stale tap for PID \(pid)")
                }
                self.appDeviceRouting.removeValue(forKey: pid)
                self.followsDefault.remove(pid)
                self.appliedPIDs.remove(pid)  // Allow re-initialization if app resumes
                self.pendingCleanup.removeValue(forKey: pid)
                // Silent now, but held again before it plays
                self.reconcileStartGuard()
            }
        }

        // Include pending PIDs in cleanup exclusion to avoid premature state cleanup
        let pidsToKeep = activePIDs.union(Set(pendingCleanup.keys))
        appliedPIDs = appliedPIDs.intersection(pidsToKeep)
        followsDefault = followsDefault.intersection(pidsToKeep)
        volumeState.cleanup(keeping: pidsToKeep)

        // A tap released above for a PID that is still streaming needs its replacement.
        if needsReprovision {
            applyPersistedSettings()
        }
    }

    /// Every process object Core Audio lists for an app right now, streaming or not.
    private var liveProcessObjectIDs: Set<AudioObjectID> {
        Set(processMonitor.activeApps.flatMap { $0.processObjectIDs })
    }

    /// A tap belongs to the process objects it was created for, not to a PID. True once
    /// none of them is left in Core Audio: the app quit or crashed, and the tap can never
    /// carry that process's audio again. A paused app keeps its process objects.
    private func tapProcessesExited(_ tap: any ProcessTapControlling, liveObjects: Set<AudioObjectID>) -> Bool {
        let tapObjects = tap.app.processObjectIDs
        return !tapObjects.isEmpty && liveObjects.isDisjoint(with: tapObjects)
    }

    /// Tears a tap down now instead of at the end of its grace period, with the same state cleanup.
    private func releaseTapImmediately(pid: pid_t, reason: String) {
        pendingCleanup.removeValue(forKey: pid)?.cancel()
        if let tap = taps.removeValue(forKey: pid) {
            tap.invalidate()
            logger.info("Released tap for PID \(pid) without grace period: \(reason, privacy: .public)")
        }
        appDeviceRouting.removeValue(forKey: pid)
        followsDefault.remove(pid)
        appliedPIDs.remove(pid)
    }

    /// Keeps a process from being captured by two taps at once, which plays its audio twice
    /// (about +6 dB). macOS re-attaches a relaunched app's processes to the tap left from its
    /// previous launch, so before `app` is tapped, the tap of any app that is not streaming is
    /// released if its own processes are gone or if Core Audio routes one of `app`'s into it.
    private func releaseStaleTaps(conflictingWith app: AudioApp) {
        let streamingPIDs = Set(apps.map { $0.id })
        let liveObjects = liveProcessObjectIDs
        let newObjects = Set(app.processObjectIDs)
        var conflicting: [pid_t] = []
        for (pid, tap) in taps where pid != app.id && !streamingPIDs.contains(pid) {
            if tapProcessesExited(tap, liveObjects: liveObjects)
                || !tap.capturedProcessObjectIDs.isDisjoint(with: newObjects) {
                conflicting.append(pid)
            }
        }
        for pid in conflicting {
            releaseTapImmediately(pid: pid, reason: "\(app.name) is about to be tapped")
        }
    }

    /// Debounced stale tap cleanup — coalesces rapid app-list changes into a single cleanup pass.
    private func scheduleStaleCleanup() {
        staleCleanupTask?.cancel()
        staleCleanupTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(350))
            guard !Task.isCancelled else { return }
            self.cleanupStaleTaps()
        }
    }

    // MARK: - Tap Health Monitor

    /// Starts a periodic health check that recreates unresponsive taps.
    /// Checks every 2 seconds; after 3 consecutive misses (~6s), the tap is presumed dead.
    private func startHealthMonitor() {
        guard healthMonitorTask == nil else { return }
        healthMonitorTask = Task { @MainActor [weak self] in
            var consecutiveMisses: [pid_t: Int] = [:]
            var consecutiveRateMismatches: [pid_t: Int] = [:]
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(2))
                guard !Task.isCancelled, let self else { return }

                // A device whose ID changed without a connect event gets its request back
                self.refreshCallDuckingGuard()

                // Skip entirely when no taps exist — avoids unnecessary work at idle (#176)
                guard !self.taps.isEmpty else { continue }

                let now = Date()

                for (pid, tap) in self.taps {
                    // Skip muted apps — no callbacks while muted isn't a health signal
                    guard !tap.isMuted else { continue }

                    // Skip PIDs in recovery cooldown to prevent recreation thrashing
                    if let cooldownEnd = self.tapRecoveryCooldownUntil[pid], now < cooldownEnd {
                        continue
                    }

                    guard tap.isHealthCheckEligible(minActiveSeconds: 5.0) else { continue }

                    // Only health-check apps that are actively streaming (isRunning=true).
                    // AudioProcessMonitor also retains silent process objects for
                    // transition detection, so ask the monitor for live streaming state.
                    let isActivelyStreaming = self.processMonitor.activeApps.first { $0.id == pid }
                        .map { self.processMonitor.isStreaming($0) } ?? false
                    guard isActivelyStreaming else {
                        consecutiveMisses[pid] = 0
                        consecutiveRateMismatches[pid] = 0
                        continue
                    }

                    // Skip rate-mismatch recovery while a format change is already in flight for this device.
                    if let uid = tap.currentDeviceUID, self.outputFormatChangeInFlight.contains(uid) {
                        consecutiveRateMismatches[pid] = 0
                    } else if tap.hasOutputSampleRateMismatch() {
                        let mismatches = (consecutiveRateMismatches[pid] ?? 0) + 1
                        consecutiveRateMismatches[pid] = mismatches
                        if mismatches >= 2, let uid = tap.currentDeviceUID {
                            self.logger.warning("Tap for PID \(pid) output rate mismatch (\(mismatches) checks), recreating aggregate")
                            consecutiveRateMismatches[pid] = 0
                            await self.handleOutputDeviceFormatChanged(uid: uid)
                        }
                    } else {
                        consecutiveRateMismatches[pid] = 0
                    }

                    if tap.hasRecentAudioCallback(within: 3.0) {
                        consecutiveMisses[pid] = 0
                    } else {
                        let misses = (consecutiveMisses[pid] ?? 0) + 1
                        consecutiveMisses[pid] = misses

                        if misses >= 3 {
                            self.logger.warning("Tap for PID \(pid) unresponsive (\(misses) misses), recreating")
                            consecutiveMisses[pid] = 0
                            await self.recreateTap(for: pid)
                        }
                    }
                }

                // Prune entries for PIDs no longer tracked
                consecutiveMisses = consecutiveMisses.filter { self.taps[$0.key] != nil }
                consecutiveRateMismatches = consecutiveRateMismatches.filter { self.taps[$0.key] != nil }
                self.tapRecoveryCooldownUntil = self.tapRecoveryCooldownUntil.filter { self.taps[$0.key] != nil }
            }
        }
    }

    private func stopHealthMonitor() {
        healthMonitorTask?.cancel()
        healthMonitorTask = nil
    }

    /// Tears down and recreates a tap for a given PID, preserving routing and settings.
    /// Async: awaits full CoreAudio resource teardown before creating the replacement tap
    /// to prevent orphaned IO procs from accumulating (issue #176).
    private func recreateTap(for pid: pid_t) async {
        guard let oldTap = taps.removeValue(forKey: pid) else { return }
        let deviceUIDs = oldTap.currentDeviceUIDs
        await oldTap.invalidateAsync()

        // Set cooldown to prevent thrashing
        tapRecoveryCooldownUntil[pid] = Date().addingTimeInterval(20)

        // Find the current AudioApp entry for this PID
        guard let app = apps.first(where: { $0.id == pid }) else {
            logger.debug("No active app for PID \(pid), skipping tap recreation")
            appliedPIDs.remove(pid)
            return
        }

        // Allow re-initialization
        appliedPIDs.remove(pid)

        // Re-route to the same device(s), preserving multi-device routing
        if deviceUIDs.count > 1 {
            ensureTapWithDevices(for: app, deviceUIDs: deviceUIDs)
            if taps[app.id] != nil {
                appDeviceRouting[app.id] = deviceUIDs[0]
            }
        } else if let deviceUID = deviceUIDs.first {
            ensureTapExists(for: app, deviceUID: deviceUID)
        }

        // Mark as applied to avoid redundant re-processing in applyPersistedSettings
        if taps[pid] != nil {
            appliedPIDs.insert(pid)
        }

        // Restore mute state
        if let muted = volumeState.loadSavedMute(for: pid, identifier: app.persistenceIdentifier), muted {
            taps[pid]?.isMuted = true
        }
    }

    /// Silence every tap routed to `uid` while the HAL settles (called before debounce confirms the change).
    private func prepareTapsForOutputFormatChange(uid: String) {
        for tap in taps.values where tap.currentDeviceUIDs.contains(uid) {
            tap.prepareForOutputFormatChange()
        }
    }

    private func cancelTapsOutputFormatChangePreparation(uid: String) {
        guard !outputFormatChangeInFlight.contains(uid) else { return }
        for tap in taps.values where tap.currentDeviceUIDs.contains(uid) {
            tap.cancelOutputFormatChangePreparation()
        }
    }

    /// Recreates the aggregate at the device's new rate/format for every affected tap so each IOProc
    /// re-rates to match. Falls back to a full tap recreate if in-controller recreation throws.
    private func handleOutputDeviceFormatChanged(uid: String) async {
        guard !outputFormatChangeInFlight.contains(uid) else { return }
        outputFormatChangeInFlight.insert(uid)
        defer { outputFormatChangeInFlight.remove(uid) }

        logger.info("[RATE] Output device \(uid, privacy: .public) format changed — recreating affected taps (clean dip)")
        let affected = taps.filter { $0.value.currentDeviceUIDs.contains(uid) }
        for (pid, tap) in affected {
            do {
                try await tap.recreateForOutputRateChange()
                tapRecoveryCooldownUntil[pid] = Date().addingTimeInterval(20)
            } catch {
                logger.error("[RATE] Recreate failed for PID \(pid): \(error.localizedDescription) — falling back to full recreate")
                await recreateTap(for: pid)
            }
        }
    }

    // MARK: - Input Device Lock

    /// Handles changes to the default input device.
    /// Uses state machine to distinguish auto-switch (from device connection) vs user action.
    private func handleDefaultInputDeviceChanged(_ newDefaultInputUID: String) {
        // State machine: if we're waiting for macOS to auto-switch after input device connect,
        // check whether this change is the expected auto-switch or user intent.
        if case .pendingAutoSwitch(let pendingUID, let timeoutTask) = inputPriorityState {
            if newDefaultInputUID == pendingUID, settingsManager.appSettings.lockInputDevice {
                // Case 1: macOS auto-switched to the newly connected device — restore locked device.
                // Re-enter PENDING_AUTOSWITCH because macOS may auto-switch multiple times.
                timeoutTask.cancel()
                restoreLockedInputDevice()
                let transport = deviceMonitor.inputDevice(for: pendingUID)?.id.readTransportType()
                let timeout = (transport == .bluetooth || transport == .bluetoothLE)
                    ? btAutoSwitchGracePeriod
                    : autoSwitchGracePeriod
                let newTimeoutTask = Task { @MainActor [weak self] in
                    try? await Task.sleep(for: .seconds(timeout))
                    guard let self, !Task.isCancelled else { return }
                    self.inputPriorityState = .stable
                    self.logger.debug("Input auto-switch grace period expired after override")
                }
                inputPriorityState = .pendingAutoSwitch(
                    connectedDeviceUID: pendingUID,
                    timeoutTask: newTimeoutTask
                )
                return
            }
            // Case 2: Our own echo from the override. Consume without disrupting state machine.
            if inputEchoTracker.consume(newDefaultInputUID) {
                return
            }
            // Case 3: Genuine user intent — respect it.
            timeoutTask.cancel()
            inputPriorityState = .stable
        }

        // Suppress echo from our own input device override (when not in pendingAutoSwitch)
        if inputEchoTracker.consume(newDefaultInputUID) {
            return
        }

        // If any input echo counter is pending, skip routing
        if inputEchoTracker.hasPending {
            logger.debug("Skipping input routing — echo pending")
            return
        }

        // If lock is disabled, let system control input freely
        guard settingsManager.appSettings.lockInputDevice else { return }

        // Restore the locked device — any change outside FineTune's UI is either
        // macOS auto-switch or System Settings, and the lock should hold either way.
        // Users change the lock via FineTune's UI (setLockedInputDevice).
        guard let lockedUID = settingsManager.lockedInputDeviceUID else { return }
        if newDefaultInputUID != lockedUID {
            restoreLockedInputDevice()
        }
    }

    /// Restores the locked input device, or falls back to built-in mic if unavailable.
    private func restoreLockedInputDevice() {
        guard let lockedUID = settingsManager.lockedInputDeviceUID,
              let lockedDevice = deviceMonitor.inputDevice(for: lockedUID) else {
            // No locked device or it's unavailable - fall back to built-in
            lockToBuiltInMicrophone()
            return
        }

        // Don't restore if already on the locked device
        guard deviceVolumeMonitor.defaultInputDeviceUID != lockedUID else { return }

        logger.info("Restoring locked input device: \(lockedDevice.name)")
        if deviceVolumeMonitor.setDefaultInputDevice(lockedDevice.id) {
            inputEchoTracker.increment(lockedDevice.uid)
        }
    }

    /// Locks the input device to the built-in microphone.
    /// This is a fallback — does NOT update preferredInputDeviceUID.
    private func lockToBuiltInMicrophone() {
        guard let builtInMic = deviceMonitor.inputDevices.first(where: {
            $0.id.readTransportType() == .builtIn
        }) else {
            logger.warning("No built-in microphone found")
            return
        }

        applyInputDeviceLock(builtInMic)
    }

    /// Applies input device lock without changing the user's preferred device.
    /// Used for fallback scenarios (disconnect, built-in mic recovery).
    private func applyInputDeviceLock(_ device: AudioDevice) {
        logger.info("Locking input device to: \(device.name)")
        settingsManager.setLockedInputDeviceUID(device.uid)
        if deviceVolumeMonitor.setDefaultInputDevice(device.id) {
            inputEchoTracker.increment(device.uid)
        }
    }

    /// Called when the user toggles lockInputDevice ON in settings.
    /// Captures the current default input device as the locked and preferred device.
    func handleInputLockEnabled() {
        guard let currentUID = deviceVolumeMonitor.defaultInputDeviceUID,
              let device = deviceMonitor.inputDevice(for: currentUID) else {
            return
        }
        logger.info("Input lock enabled, locking to current default: \(device.name)")
        settingsManager.setLockedInputDeviceUID(device.uid)
        settingsManager.setPreferredInputDeviceUID(device.uid)
    }

    /// Called when user explicitly selects an input device (via FineTune UI).
    /// Persists the choice and applies the change.
    func setLockedInputDevice(_ device: AudioDevice) {
        logger.info("User locked input device to: \(device.name)")

        // Persist the choice — both current lock and preferred (user intent)
        settingsManager.setLockedInputDeviceUID(device.uid)
        settingsManager.setPreferredInputDeviceUID(device.uid)

        // Apply the change
        if deviceVolumeMonitor.setDefaultInputDevice(device.id) {
            inputEchoTracker.increment(device.uid)
        }
    }

    /// Called when an input device connects — restores locked/preferred device and guards against auto-switch.
    private func handleInputDeviceConnected(_ deviceUID: String, name deviceName: String) {
        guard settingsManager.appSettings.lockInputDevice else { return }

        // If the reconnected device is the user's preferred device, restore the lock to it
        if let preferredUID = settingsManager.preferredInputDeviceUID,
           deviceUID == preferredUID,
           settingsManager.lockedInputDeviceUID != preferredUID,
           let device = deviceMonitor.inputDevice(for: deviceUID) {
            logger.info("Preferred input device reconnected: \(deviceName), restoring lock")
            settingsManager.setLockedInputDeviceUID(device.uid)
        }

        // Restore the user's locked device (not priority-based — lock overrides priority)
        restoreLockedInputDevice()

        // Cancel any existing PENDING_AUTOSWITCH before entering a new one
        if case .pendingAutoSwitch(_, let oldTask) = inputPriorityState {
            oldTask.cancel()
        }

        // Always enter PENDING_AUTOSWITCH — macOS may auto-switch to the newly connected
        // device multiple times during BT handshake, even if we just restored the lock.
        let transport = deviceMonitor.inputDevice(for: deviceUID)?.id.readTransportType()
        let timeout = (transport == .bluetooth || transport == .bluetoothLE)
            ? btAutoSwitchGracePeriod
            : autoSwitchGracePeriod

        let timeoutTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(timeout))
            guard let self, !Task.isCancelled else { return }
            self.inputPriorityState = .stable
            self.logger.debug("Input auto-switch grace period expired, no macOS switch detected")
        }

        inputPriorityState = .pendingAutoSwitch(
            connectedDeviceUID: deviceUID,
            timeoutTask: timeoutTask
        )
    }

    /// Handles input device disconnect — uses priority fallback, then built-in mic.
    private func handleInputDeviceDisconnected(_ deviceUID: String) {
        // If we were waiting for macOS to auto-switch to this device, cancel — it's gone
        if case .pendingAutoSwitch(let uid, let task) = inputPriorityState, uid == deviceUID {
            task.cancel()
            inputPriorityState = .stable
        }

        // Snapshot before async callbacks can update it
        let wasDefaultInput = deviceUID == deviceVolumeMonitor.defaultInputDeviceUID

        let priorityFallback = Self.resolveHighestPriority(
            priorityOrder: settingsManager.inputDevicePriorityOrder,
            connectedDevices: inputDevices,
            excluding: deviceUID,
            isAlive: isAliveCheck
        )

        // If the disconnected device was the default input, override to priority fallback
        if wasDefaultInput {
            reEvaluateInputDefault(excluding: deviceUID)
        }

        // If the locked device disconnected, update the lock to the fallback (or built-in mic)
        guard settingsManager.appSettings.lockInputDevice,
              settingsManager.lockedInputDeviceUID == deviceUID else { return }

        if let fallbackDevice = priorityFallback {
            logger.info("Locked input device disconnected, falling back to priority: \(fallbackDevice.name)")
            if wasDefaultInput {
                // Default already switched above, just update the lock setting
                settingsManager.setLockedInputDeviceUID(fallbackDevice.uid)
            } else {
                applyInputDeviceLock(fallbackDevice)
            }
        } else {
            logger.info("Locked input device disconnected, falling back to built-in mic")
            lockToBuiltInMicrophone()
        }
    }
}

// MARK: - URLHandlerEngine Conformance

extension AudioEngine: URLHandlerEngine {}
