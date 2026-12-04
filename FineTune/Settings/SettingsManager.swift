// FineTune/Settings/SettingsManager.swift
import Foundation
import os
import ServiceManagement
import AppKit

// MARK: - Pinned App Info

struct PinnedAppInfo: Codable, Equatable {
    let persistenceIdentifier: String
    let displayName: String
    let bundleID: String?
}

// MARK: - Ignored App Info

struct IgnoredAppInfo: Codable, Equatable {
    let persistenceIdentifier: String
    let displayName: String
    let bundleID: String?
}

// MARK: - App-Wide Settings Model

nonisolated struct AppSettings: Codable, Equatable {
    // General
    var launchAtLogin: Bool = false
    var menuBarIconStyle: MenuBarIconStyle = .default

    // Audio
    var defaultNewAppVolume: Float = 1.0      // 100% (unity gain)
    var masterVolumeOptionKeyEnabled: Bool = true  // Hold ⌥ on a device slider to adjust that device's master volume

    // Input Device Lock
    var lockInputDevice: Bool = true          // Prevent auto-switching input device

    // Notifications
    var showDeviceDisconnectAlerts: Bool = true

    // Audio Processing
    var loudnessCompensationEnabled: Bool = false  // ISO 226:2023 equal-loudness contour compensation
    var loudnessEqualizationEnabled: Bool = false  // Real-time loudness equalization
    // Per-DAC routing: the apps of each plain stereo output device share one aggregate, so
    // AutoEQ runs once per device on their sum (`DeviceMixer`). Off = one aggregate per app.
    var perDeviceMixingEnabled: Bool = false
    // Start guard: mute an app from its first sample until FineTune's tap carries it, so the
    // start of its sound never plays without FineTune's volume (`StartGuard`).
    var startGuardEnabled: Bool = true

    // Call Passthrough
    // Leave apps untapped while they capture audio input (voice/video calls).
    // Tapping a call app desyncs macOS's acoustic echo canceller reference,
    // which leaks echo to the far end and ducks the call's output (#113, #404).
    var callPassthroughEnabled: Bool = true
    // Keep FineTune's output at full level while a call app ducks the Mac (`CallDuckingGuard`).
    var keepVolumeDuringCalls: Bool = true

    // Media Keys & HUD
    var hudStyle: HUDStyle = .tahoe                // Visual style of the volume HUD
    var mediaKeyControlEnabled: Bool = true        // Intercept F10/F11/F12 to drive the default output device
    var fineTuneHUDEnabled: Bool = true            // FineTune's HUD for the default output device, else none
    var hudAbsolutePosition: Bool = false          // Under macOS Zoom, the HUD in the part of the screen shown
    var hudLiquidGlass: Bool = true                // The HUD on Liquid Glass (macOS 26+), else on a blur
    var hudDisplay: HUDDisplay = .active          // The screen the HUD shows on
    var hudShowsInFullScreen: Bool = false         // The HUD also over an app that fills the screen
    var volumeHotkeyStep: VolumeHotkeyStep = .normal  // Slider-domain step per keypress; user-configurable

    // Global Hotkeys
    // Keyed by ShortcutAction.rawValue. Values mirror what KeyboardShortcuts persists in
    // its UserDefaults; settings.json is the source of truth.
    var customShortcuts: [String: ShortcutCodable] = [:]

    // Appearance
    var appearance: AppearancePreference = .system  // Follow system appearance, or lock light/dark

    // Panel
    var panelSize: MenuBarPanelSize = .comfortable  // Overall menu bar panel size and density
    var keepPanelOpen: Bool = false  // Panel stays open when clicking elsewhere; closed by the menu bar icon

    // EQ Manager presets
    var confirmPresetSaves: Bool = true  // Ask before a save replaces the stored version of a preset
    var presetHistoryLimit: Int = AutoEQPresetHistoryStore.defaultLimit  // Earlier versions kept per preset (0 = none)

    // AutoEQ
    // With the correction off, play the level the correction takes away (or adds), so switching
    // it on and off keeps the same perceived level (`AutoEQResponse.perceivedLevelChangeDB`).
    var autoEQLevelMatchEnabled: Bool = true

    init() {}

    mutating func setUnifiedLoudnessEnabled(_ enabled: Bool) {
        loudnessCompensationEnabled = enabled
        loudnessEqualizationEnabled = enabled
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        launchAtLogin = try c.decodeIfPresent(Bool.self, forKey: .launchAtLogin) ?? false
        menuBarIconStyle = try c.decodeIfPresent(MenuBarIconStyle.self, forKey: .menuBarIconStyle) ?? .default
        defaultNewAppVolume = try c.decodeIfPresent(Float.self, forKey: .defaultNewAppVolume) ?? 1.0
        masterVolumeOptionKeyEnabled = try c.decodeIfPresent(Bool.self, forKey: .masterVolumeOptionKeyEnabled) ?? true
        lockInputDevice = try c.decodeIfPresent(Bool.self, forKey: .lockInputDevice) ?? true
        showDeviceDisconnectAlerts = try c.decodeIfPresent(Bool.self, forKey: .showDeviceDisconnectAlerts) ?? true
        loudnessCompensationEnabled = try c.decodeIfPresent(Bool.self, forKey: .loudnessCompensationEnabled) ?? false
        loudnessEqualizationEnabled = try c.decodeIfPresent(Bool.self, forKey: .loudnessEqualizationEnabled) ?? false
        perDeviceMixingEnabled = try c.decodeIfPresent(Bool.self, forKey: .perDeviceMixingEnabled) ?? false
        startGuardEnabled = try c.decodeIfPresent(Bool.self, forKey: .startGuardEnabled) ?? true
        callPassthroughEnabled = try c.decodeIfPresent(Bool.self, forKey: .callPassthroughEnabled) ?? true
        keepVolumeDuringCalls = try c.decodeIfPresent(Bool.self, forKey: .keepVolumeDuringCalls) ?? true
        hudStyle = try c.decodeIfPresent(HUDStyle.self, forKey: .hudStyle) ?? .tahoe
        mediaKeyControlEnabled = try c.decodeIfPresent(Bool.self, forKey: .mediaKeyControlEnabled) ?? true
        fineTuneHUDEnabled = try c.decodeIfPresent(Bool.self, forKey: .fineTuneHUDEnabled) ?? true
        hudAbsolutePosition = try c.decodeIfPresent(Bool.self, forKey: .hudAbsolutePosition) ?? false
        hudLiquidGlass = try c.decodeIfPresent(Bool.self, forKey: .hudLiquidGlass) ?? true
        hudDisplay = try c.decodeIfPresent(HUDDisplay.self, forKey: .hudDisplay) ?? .active
        hudShowsInFullScreen = try c.decodeIfPresent(Bool.self, forKey: .hudShowsInFullScreen) ?? false
        volumeHotkeyStep = try c.decodeIfPresent(VolumeHotkeyStep.self, forKey: .volumeHotkeyStep) ?? .normal
        customShortcuts = try c.decodeIfPresent([String: ShortcutCodable].self, forKey: .customShortcuts) ?? [:]
        appearance = try c.decodeIfPresent(AppearancePreference.self, forKey: .appearance) ?? .system
        // settings.json written before the popup → panel rename uses the old keys.
        let legacy = try decoder.container(keyedBy: LegacyCodingKeys.self)
        panelSize = try c.decodeIfPresent(MenuBarPanelSize.self, forKey: .panelSize)
            ?? legacy.decodeIfPresent(MenuBarPanelSize.self, forKey: .popupSize)
            ?? .comfortable
        keepPanelOpen = try c.decodeIfPresent(Bool.self, forKey: .keepPanelOpen)
            ?? legacy.decodeIfPresent(Bool.self, forKey: .keepPopupOpen)
            ?? false
        confirmPresetSaves = try c.decodeIfPresent(Bool.self, forKey: .confirmPresetSaves) ?? true
        let limitRange = AutoEQPresetHistoryStore.limitRange
        let storedLimit = try c.decodeIfPresent(Int.self, forKey: .presetHistoryLimit) ?? AutoEQPresetHistoryStore.defaultLimit
        presetHistoryLimit = min(max(storedLimit, limitRange.lowerBound), limitRange.upperBound)
        autoEQLevelMatchEnabled = try c.decodeIfPresent(Bool.self, forKey: .autoEQLevelMatchEnabled) ?? true
    }

    private enum LegacyCodingKeys: String, CodingKey {
        case popupSize
        case keepPopupOpen
    }
}

// MARK: - Volume plugin choice

/// The volume plugin a device uses (see `VolumePluginController`)
nonisolated enum VolumePluginChoice: Equatable, Sendable {
    /// No plugin, even one written for the device
    case noPlugin
    /// The plugin with this id
    case plugin(String)
}

// MARK: - Settings Manager

@Observable
@MainActor
final class SettingsManager {
    private var settings: Settings
    private var saveTask: Task<Void, Never>?
    private let settingsURL: URL
    private let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "FineTune", category: "SettingsManager")

    struct Settings: Codable {
        var version: Int = 12
        var appVolumes: [String: Float] = [:]
        var appDeviceRouting: [String: String] = [:]  // bundleID → deviceUID
        var appMutes: [String: Bool] = [:]  // bundleID → isMuted
        var appBoosts: [String: Float] = [:]  // bundleID → boost rawValue (1.0, 2.0, 3.0, 4.0)
        var appEQSettings: [String: EQSettings] = [:]  // bundleID → EQ settings
        var appSettings: AppSettings = AppSettings()  // App-wide settings
        var systemSoundsFollowsDefault: Bool = true  // Whether system sounds follows macOS default
        var appDeviceSelectionMode: [String: DeviceSelectionMode] = [:]  // bundleID → selection mode
        var appSelectedDeviceUIDs: [String: [String]] = [:]  // bundleID → array of device UIDs for multi mode
        var lockedInputDeviceUID: String? = nil  // Current locked input device (updated on fallback)
        var preferredInputDeviceUID: String? = nil  // User's intended input device (survives disconnect)
        var pinnedApps: Set<String> = []  // Persistence identifiers of pinned apps
        var pinnedAppInfo: [String: PinnedAppInfo] = [:]  // Persistence identifier → app metadata
        var ignoredApps: Set<String> = []  // Persistence identifiers of hidden apps
        var ignoredAppInfo: [String: IgnoredAppInfo] = [:]  // Persistence identifier → app metadata

        // DDC monitor speaker volumes (keyed by CoreAudio device UID for stability across reboots)
        var ddcVolumes: [String: Int] = [:]       // device UID → volume (0-100)
        var ddcMuteStates: [String: Bool] = [:]   // device UID → software mute state
        var ddcSavedVolumes: [String: Int] = [:]  // device UID → volume before mute

        // Volume plugins: hardware volume through a DAC's own USB commands (see VolumePluginController)
        var volumePluginChoices: [String: String] = [:]   // device UID → id of its plugin, "" for none
        var automaticVolumePlugins: Set<String> = []      // ids of the plugins that take new DACs
        var pluginDeviceVolumes: [String: Float] = [:]    // device UID → slider position (0.0-1.0)
        var pluginDeviceMuteStates: [String: Bool] = [:]  // device UID → mute state

        // Software-backed output volumes for devices without native volume control
        var softwareDeviceVolumes: [String: Float] = [:]      // device UID → visible volume (0.0-1.0)
        var softwareDeviceMuteStates: [String: Bool] = [:]    // device UID → software mute state
        var softwareDeviceSavedVolumes: [String: Float] = [:] // device UID → volume before mute

        // Master volume: software gain on top of a device's own volume, whatever its tier (missing = 100%)
        var deviceMasterVolumes: [String: Float] = [:]        // device UID → gain (0.0-1.0)

        // Per-device volume control tier override (overrides auto-detection).
        // nil/missing → auto-detect (hardware/ddc/software). Populated only by
        // the user via the device detail sheet's manual override toggle.
        var deviceVolumeTierOverride: [String: VolumeControlTier] = [:]
        var deviceIconOverrides: [String: String] = [:]  // device UID → SF Symbol name

        // Output devices FineTune keeps streaming silence to, so they never stop or power down
        var keepAliveDeviceUIDs: Set<String> = []

        // Output devices whose left and right channels FineTune swaps
        var stereoSwappedDeviceUIDs: Set<String> = []

        // Device priority (ordered device UIDs, highest priority first)
        var outputDevicePriority: [String] = []
        var inputDevicePriority: [String] = []

        // Hidden devices (UIDs of devices suppressed from the main view)
        var hiddenOutputDeviceUIDs: Set<String> = []
        var hiddenInputDeviceUIDs: Set<String> = []

        // Per-device AutoEQ headphone correction
        var deviceAutoEQ: [String: AutoEQSelection] = [:]  // deviceUID → selection
        var favoriteAutoEQProfiles: Set<String> = []  // profile IDs
        var unopenedAutoEQProfiles: Set<String> = []  // imported presets not shown yet in the EQ Manager
        var autoEQPresetFolders: [AutoEQPresetFolder] = []  // folders sorting the EQ Manager's library
        var autoEQProfileDates: [String: AutoEQProfileDates] = [:]  // profile ID → when added, saved, opened
        var autoEQPreampEnabled: Bool = true  // Use profile preamp vs bypass (rely on limiter)
        var autoEQUserProfiles: [String: AutoEQProfile] = [:]  // profile ID → preset created or edited in the EQ Manager
        var eqManagerWindowFrame: String? = nil  // NSWindow frame descriptor of the EQ Manager window

        // User-created EQ presets (named EQ curves)
        var userEQPresets: [UserEQPreset] = []

        init() {}

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            version = try c.decodeIfPresent(Int.self, forKey: .version) ?? 9
            appVolumes = (try c.decodeIfPresent([String: Float].self, forKey: .appVolumes) ?? [:])
                .filter { $0.value.isFinite && $0.value >= 0 }
                .mapValues { min($0, 1.0) }  // Clamp old volumes > 1.0 (boost is now per-app)
            appDeviceRouting = try c.decodeIfPresent([String: String].self, forKey: .appDeviceRouting) ?? [:]
            appMutes = try c.decodeIfPresent([String: Bool].self, forKey: .appMutes) ?? [:]
            appBoosts = try c.decodeIfPresent([String: Float].self, forKey: .appBoosts) ?? [:]
            appEQSettings = try c.decodeIfPresent([String: EQSettings].self, forKey: .appEQSettings) ?? [:]
            var decodedAppSettings = try c.decodeIfPresent(AppSettings.self, forKey: .appSettings) ?? AppSettings()
            if !decodedAppSettings.defaultNewAppVolume.isFinite || decodedAppSettings.defaultNewAppVolume < 0 {
                decodedAppSettings.defaultNewAppVolume = 1.0
            }

            appSettings = decodedAppSettings
            systemSoundsFollowsDefault = try c.decodeIfPresent(Bool.self, forKey: .systemSoundsFollowsDefault) ?? true
            appDeviceSelectionMode = try c.decodeIfPresent([String: DeviceSelectionMode].self, forKey: .appDeviceSelectionMode) ?? [:]
            appSelectedDeviceUIDs = try c.decodeIfPresent([String: [String]].self, forKey: .appSelectedDeviceUIDs) ?? [:]
            lockedInputDeviceUID = try c.decodeIfPresent(String.self, forKey: .lockedInputDeviceUID)
            preferredInputDeviceUID = try c.decodeIfPresent(String.self, forKey: .preferredInputDeviceUID)
            pinnedApps = try c.decodeIfPresent(Set<String>.self, forKey: .pinnedApps) ?? []
            pinnedAppInfo = try c.decodeIfPresent([String: PinnedAppInfo].self, forKey: .pinnedAppInfo) ?? [:]
            ignoredApps = try c.decodeIfPresent(Set<String>.self, forKey: .ignoredApps) ?? []
            ignoredAppInfo = try c.decodeIfPresent([String: IgnoredAppInfo].self, forKey: .ignoredAppInfo) ?? [:]
            ddcVolumes = try c.decodeIfPresent([String: Int].self, forKey: .ddcVolumes) ?? [:]
            ddcMuteStates = try c.decodeIfPresent([String: Bool].self, forKey: .ddcMuteStates) ?? [:]
            ddcSavedVolumes = try c.decodeIfPresent([String: Int].self, forKey: .ddcSavedVolumes) ?? [:]
            volumePluginChoices = try c.decodeIfPresent([String: String].self, forKey: .volumePluginChoices) ?? [:]
            automaticVolumePlugins = try c.decodeIfPresent(Set<String>.self, forKey: .automaticVolumePlugins) ?? []
            pluginDeviceVolumes = (try c.decodeIfPresent([String: Float].self, forKey: .pluginDeviceVolumes) ?? [:])
                .filter { $0.value.isFinite && $0.value >= 0 }
                .mapValues { min($0, 1.0) }
            pluginDeviceMuteStates = try c.decodeIfPresent([String: Bool].self, forKey: .pluginDeviceMuteStates) ?? [:]
            softwareDeviceVolumes = (try c.decodeIfPresent([String: Float].self, forKey: .softwareDeviceVolumes) ?? [:])
                .filter { $0.value.isFinite && $0.value >= 0 }
                .mapValues { min($0, 1.0) }
            softwareDeviceMuteStates = try c.decodeIfPresent([String: Bool].self, forKey: .softwareDeviceMuteStates) ?? [:]
            softwareDeviceSavedVolumes = (try c.decodeIfPresent([String: Float].self, forKey: .softwareDeviceSavedVolumes) ?? [:])
                .filter { $0.value.isFinite && $0.value >= 0 }
                .mapValues { min($0, 1.0) }
            deviceMasterVolumes = (try c.decodeIfPresent([String: Float].self, forKey: .deviceMasterVolumes) ?? [:])
                .filter { $0.value.isFinite && $0.value >= 0 }
                .mapValues { min($0, 1.0) }
            deviceVolumeTierOverride = try c.decodeIfPresent([String: VolumeControlTier].self, forKey: .deviceVolumeTierOverride) ?? [:]
            deviceIconOverrides = try c.decodeIfPresent([String: String].self, forKey: .deviceIconOverrides) ?? [:]
            keepAliveDeviceUIDs = try c.decodeIfPresent(Set<String>.self, forKey: .keepAliveDeviceUIDs) ?? []
            stereoSwappedDeviceUIDs = try c.decodeIfPresent(Set<String>.self, forKey: .stereoSwappedDeviceUIDs) ?? []
            outputDevicePriority = try c.decodeIfPresent([String].self, forKey: .outputDevicePriority) ?? []
            inputDevicePriority = try c.decodeIfPresent([String].self, forKey: .inputDevicePriority) ?? []
            hiddenOutputDeviceUIDs = try c.decodeIfPresent(Set<String>.self, forKey: .hiddenOutputDeviceUIDs) ?? []
            hiddenInputDeviceUIDs = try c.decodeIfPresent(Set<String>.self, forKey: .hiddenInputDeviceUIDs) ?? []
            deviceAutoEQ = try c.decodeIfPresent([String: AutoEQSelection].self, forKey: .deviceAutoEQ) ?? [:]
            favoriteAutoEQProfiles = try c.decodeIfPresent(Set<String>.self, forKey: .favoriteAutoEQProfiles) ?? []
            unopenedAutoEQProfiles = try c.decodeIfPresent(Set<String>.self, forKey: .unopenedAutoEQProfiles) ?? []
            autoEQPresetFolders = try c.decodeIfPresent([AutoEQPresetFolder].self, forKey: .autoEQPresetFolders) ?? []
            autoEQProfileDates = try c.decodeIfPresent([String: AutoEQProfileDates].self, forKey: .autoEQProfileDates) ?? [:]
            autoEQPreampEnabled = try c.decodeIfPresent(Bool.self, forKey: .autoEQPreampEnabled) ?? true
            autoEQUserProfiles = try c.decodeIfPresent([String: AutoEQProfile].self, forKey: .autoEQUserProfiles) ?? [:]
            eqManagerWindowFrame = try c.decodeIfPresent(String.self, forKey: .eqManagerWindowFrame)
            userEQPresets = try c.decodeIfPresent([UserEQPreset].self, forKey: .userEQPresets) ?? []
        }
    }

    init(directory: URL? = nil) {
        let baseDir = directory ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!.appendingPathComponent("FineTune")
        self.settingsURL = baseDir.appendingPathComponent("settings.json")
        self.settings = Settings()
        loadFromDisk()
    }

    func getVolume(for identifier: String) -> Float? {
        settings.appVolumes[identifier]
    }

    func setVolume(for identifier: String, to volume: Float) {
        settings.appVolumes[identifier] = volume
        scheduleSave()
    }

    // MARK: - Per-App Boost

    func getBoost(for identifier: String) -> BoostLevel? {
        guard let raw = settings.appBoosts[identifier] else { return nil }
        return BoostLevel(rawValue: raw)
    }

    func setBoost(for identifier: String, to boost: BoostLevel) {
        settings.appBoosts[identifier] = boost.rawValue
        scheduleSave()
    }

    func getDeviceRouting(for identifier: String) -> String? {
        settings.appDeviceRouting[identifier]
    }

    func setDeviceRouting(for identifier: String, deviceUID: String) {
        settings.appDeviceRouting[identifier] = deviceUID
        scheduleSave()
    }

    /// Returns true if the app follows system default (no explicit device routing saved)
    func isFollowingDefault(for identifier: String) -> Bool {
        settings.appDeviceRouting[identifier] == nil
    }

    /// Clears device routing for an app, making it follow system default
    func setFollowDefault(for identifier: String) {
        settings.appDeviceRouting.removeValue(forKey: identifier)
        scheduleSave()
    }

    // MARK: - System Sounds Settings

    /// Returns whether system sounds should follow the macOS default output device
    var isSystemSoundsFollowingDefault: Bool {
        settings.systemSoundsFollowsDefault
    }

    /// Sets whether system sounds should follow the macOS default output device
    func setSystemSoundsFollowDefault(_ follows: Bool) {
        settings.systemSoundsFollowsDefault = follows
        scheduleSave()
    }

    func getMute(for identifier: String) -> Bool? {
        settings.appMutes[identifier]
    }

    func setMute(for identifier: String, to muted: Bool) {
        settings.appMutes[identifier] = muted
        scheduleSave()
    }

    func getEQSettings(for appIdentifier: String) -> EQSettings {
        return settings.appEQSettings[appIdentifier] ?? EQSettings.flat
    }

    func setEQSettings(_ eqSettings: EQSettings, for appIdentifier: String) {
        settings.appEQSettings[appIdentifier] = eqSettings
        scheduleSave()
    }

    // MARK: - Device Selection Mode

    func getDeviceSelectionMode(for identifier: String) -> DeviceSelectionMode? {
        settings.appDeviceSelectionMode[identifier]
    }

    func setDeviceSelectionMode(for identifier: String, to mode: DeviceSelectionMode) {
        settings.appDeviceSelectionMode[identifier] = mode
        scheduleSave()
    }

    // MARK: - Selected Device UIDs (Multi Mode)

    func getSelectedDeviceUIDs(for identifier: String) -> Set<String>? {
        guard let uids = settings.appSelectedDeviceUIDs[identifier] else { return nil }
        return Set(uids)
    }

    func setSelectedDeviceUIDs(for identifier: String, to uids: Set<String>) {
        settings.appSelectedDeviceUIDs[identifier] = Array(uids)
        scheduleSave()
    }

    // MARK: - Input Device Lock

    var lockedInputDeviceUID: String? {
        settings.lockedInputDeviceUID
    }

    func setLockedInputDeviceUID(_ uid: String?) {
        settings.lockedInputDeviceUID = uid
        scheduleSave()
    }

    var preferredInputDeviceUID: String? {
        settings.preferredInputDeviceUID
    }

    func setPreferredInputDeviceUID(_ uid: String?) {
        settings.preferredInputDeviceUID = uid
        scheduleSave()
    }

    // MARK: - Pinned Apps

    func pinApp(_ identifier: String, info: PinnedAppInfo) {
        settings.pinnedApps.insert(identifier)
        settings.pinnedAppInfo[identifier] = info
        scheduleSave()
    }

    func unpinApp(_ identifier: String) {
        settings.pinnedApps.remove(identifier)
        settings.pinnedAppInfo.removeValue(forKey: identifier)
        scheduleSave()
    }

    func isPinned(_ identifier: String) -> Bool {
        settings.pinnedApps.contains(identifier)
    }

    /// Returns metadata for all pinned apps
    func getPinnedAppInfo() -> [PinnedAppInfo] {
        settings.pinnedApps.compactMap { settings.pinnedAppInfo[$0] }
    }

    // MARK: - Ignored Apps

    func ignoreApp(_ identifier: String, info: IgnoredAppInfo) {
        settings.ignoredApps.insert(identifier)
        settings.ignoredAppInfo[identifier] = info
        // Hiding is mutually exclusive with pinning
        settings.pinnedApps.remove(identifier)
        settings.pinnedAppInfo.removeValue(forKey: identifier)
        // Clear per-app settings — FineTune won't interact with this app
        settings.appVolumes.removeValue(forKey: identifier)
        settings.appBoosts.removeValue(forKey: identifier)
        settings.appMutes.removeValue(forKey: identifier)
        settings.appDeviceRouting.removeValue(forKey: identifier)
        settings.appEQSettings.removeValue(forKey: identifier)
        settings.appDeviceSelectionMode.removeValue(forKey: identifier)
        settings.appSelectedDeviceUIDs.removeValue(forKey: identifier)
        scheduleSave()
    }

    func unignoreApp(_ identifier: String) {
        settings.ignoredApps.remove(identifier)
        settings.ignoredAppInfo.removeValue(forKey: identifier)
        scheduleSave()
    }

    func isIgnored(_ identifier: String) -> Bool {
        settings.ignoredApps.contains(identifier)
    }

    func getIgnoredAppInfo() -> [IgnoredAppInfo] {
        settings.ignoredApps.compactMap { settings.ignoredAppInfo[$0] }
    }

    // MARK: - DDC Monitor Volume

    func getDDCVolume(for deviceUID: String) -> Int? {
        settings.ddcVolumes[deviceUID]
    }

    func setDDCVolume(for deviceUID: String, to volume: Int) {
        settings.ddcVolumes[deviceUID] = volume
        scheduleSave()
    }

    func getDDCMuteState(for deviceUID: String) -> Bool {
        settings.ddcMuteStates[deviceUID] ?? false
    }

    func setDDCMuteState(for deviceUID: String, to muted: Bool) {
        settings.ddcMuteStates[deviceUID] = muted
        scheduleSave()
    }

    func getDDCSavedVolume(for deviceUID: String) -> Int? {
        settings.ddcSavedVolumes[deviceUID]
    }

    func setDDCSavedVolume(for deviceUID: String, to volume: Int) {
        settings.ddcSavedVolumes[deviceUID] = volume
        scheduleSave()
    }

    // MARK: - Volume Plugins

    /// The volume plugin of a device, or nil while neither the user nor a plugin that takes new
    /// DACs chose for it
    func volumePluginChoice(for deviceUID: String) -> VolumePluginChoice? {
        guard let pluginID = settings.volumePluginChoices[deviceUID] else { return nil }
        return pluginID.isEmpty ? .noPlugin : .plugin(pluginID)
    }

    func setVolumePluginChoice(_ choice: VolumePluginChoice?, for deviceUID: String) {
        switch choice {
        case nil: settings.volumePluginChoices[deviceUID] = nil
        case .noPlugin?: settings.volumePluginChoices[deviceUID] = ""
        case .plugin(let pluginID)?: settings.volumePluginChoices[deviceUID] = pluginID
        }
        scheduleSave()
    }

    /// Whether a volume plugin takes the new DACs it is written for (off until the user turns it on)
    func isVolumePluginAutomatic(_ pluginID: String) -> Bool {
        settings.automaticVolumePlugins.contains(pluginID)
    }

    func setVolumePluginAutomatic(_ pluginID: String, _ automatic: Bool) {
        if automatic {
            settings.automaticVolumePlugins.insert(pluginID)
        } else {
            settings.automaticVolumePlugins.remove(pluginID)
        }
        scheduleSave()
    }

    /// Slider position (0.0-1.0) of a device driven by a volume plugin
    func getPluginDeviceVolume(for deviceUID: String) -> Float? {
        settings.pluginDeviceVolumes[deviceUID]
    }

    func setPluginDeviceVolume(for deviceUID: String, to volume: Float) {
        settings.pluginDeviceVolumes[deviceUID] = normalizedDeviceVolume(volume)
        scheduleSave()
    }

    /// nil until a volume plugin has driven the device
    func getPluginDeviceMuteState(for deviceUID: String) -> Bool? {
        settings.pluginDeviceMuteStates[deviceUID]
    }

    func setPluginDeviceMuteState(for deviceUID: String, to muted: Bool) {
        settings.pluginDeviceMuteStates[deviceUID] = muted
        scheduleSave()
    }

    // MARK: - Software Output Device Volume

    func getSoftwareDeviceVolume(for deviceUID: String) -> Float? {
        settings.softwareDeviceVolumes[deviceUID]
    }

    func setSoftwareDeviceVolume(for deviceUID: String, to volume: Float) {
        settings.softwareDeviceVolumes[deviceUID] = normalizedDeviceVolume(volume)
        scheduleSave()
    }

    func getSoftwareDeviceMuteState(for deviceUID: String) -> Bool {
        settings.softwareDeviceMuteStates[deviceUID] ?? false
    }

    func setSoftwareDeviceMuteState(for deviceUID: String, to muted: Bool) {
        settings.softwareDeviceMuteStates[deviceUID] = muted
        scheduleSave()
    }

    func getSoftwareDeviceSavedVolume(for deviceUID: String) -> Float? {
        settings.softwareDeviceSavedVolumes[deviceUID]
    }

    func setSoftwareDeviceSavedVolume(for deviceUID: String, to volume: Float) {
        settings.softwareDeviceSavedVolumes[deviceUID] = normalizedDeviceVolume(volume)
        scheduleSave()
    }

    // MARK: - Per-Device Master Volume

    /// Master volume of a device: software gain on top of its own volume, whatever its tier. 1.0 = off.
    func getDeviceMasterVolume(for deviceUID: String) -> Float {
        settings.deviceMasterVolumes[deviceUID] ?? 1.0
    }

    func setDeviceMasterVolume(for deviceUID: String, to volume: Float) {
        let clamped = volume.isFinite ? min(max(volume, 0), 1) : 1.0
        guard clamped != getDeviceMasterVolume(for: deviceUID) else { return }
        // 100% is the default, so it is stored as no entry at all.
        settings.deviceMasterVolumes[deviceUID] = clamped < 1.0 ? clamped : nil
        scheduleSave()
    }

    // MARK: - Per-Device Volume Tier Override

    /// Returns the user-set override tier for a device, or nil when
    /// auto-detection should take effect.
    func getDeviceVolumeTierOverride(for deviceUID: String) -> VolumeControlTier? {
        settings.deviceVolumeTierOverride[deviceUID]
    }

    /// Sets or clears the volume tier override for a device. Passing `nil` removes
    /// the override, returning the device to auto-detection.
    func setDeviceVolumeTierOverride(for deviceUID: String, to tier: VolumeControlTier?) {
        if let tier {
            settings.deviceVolumeTierOverride[deviceUID] = tier
        } else {
            settings.deviceVolumeTierOverride.removeValue(forKey: deviceUID)
        }
        scheduleSave()
    }

    // MARK: - Per-Device Icon Override

    // MARK: - Per-Device Keep-Alive

    /// Output devices FineTune keeps streaming silence to (see `DeviceKeepAliveService`).
    var keepAliveDeviceUIDs: Set<String> {
        settings.keepAliveDeviceUIDs
    }

    func isKeepAliveEnabled(for deviceUID: String) -> Bool {
        settings.keepAliveDeviceUIDs.contains(deviceUID)
    }

    func setKeepAliveEnabled(_ enabled: Bool, for deviceUID: String) {
        guard enabled != isKeepAliveEnabled(for: deviceUID) else { return }
        if enabled {
            settings.keepAliveDeviceUIDs.insert(deviceUID)
        } else {
            settings.keepAliveDeviceUIDs.remove(deviceUID)
        }
        scheduleSave()
    }

    // MARK: - Per-Device Left/Right Swap

    /// Output devices whose left and right channels FineTune swaps.
    var stereoSwappedDeviceUIDs: Set<String> {
        settings.stereoSwappedDeviceUIDs
    }

    func isStereoSwapped(for deviceUID: String) -> Bool {
        settings.stereoSwappedDeviceUIDs.contains(deviceUID)
    }

    func setStereoSwapped(_ swapped: Bool, for deviceUID: String) {
        guard swapped != isStereoSwapped(for: deviceUID) else { return }
        if swapped {
            settings.stereoSwappedDeviceUIDs.insert(deviceUID)
        } else {
            settings.stereoSwappedDeviceUIDs.remove(deviceUID)
        }
        scheduleSave()
    }

    /// Returns the user-chosen SF Symbol override for a device, or nil when
    /// the automatic icon should take effect.
    func getDeviceIconOverride(for deviceUID: String) -> String? {
        settings.deviceIconOverrides[deviceUID]
    }

    /// All UID → symbol overrides, for views that render many devices.
    var deviceIconOverrides: [String: String] {
        settings.deviceIconOverrides
    }

    /// Sets or clears the icon override for a device. Passing `nil` removes
    /// the override, returning the device to its automatic icon.
    func setDeviceIconOverride(for deviceUID: String, to symbol: String?) {
        if let symbol {
            settings.deviceIconOverrides[deviceUID] = symbol
        } else {
            settings.deviceIconOverrides.removeValue(forKey: deviceUID)
        }
        scheduleSave()
    }

    // MARK: - Device Priority

    var devicePriorityOrder: [String] {
        settings.outputDevicePriority
    }

    func setDevicePriorityOrder(_ uids: [String]) {
        settings.outputDevicePriority = uids
        scheduleSave()
    }

    func ensureDeviceInPriority(_ uid: String) {
        guard !settings.outputDevicePriority.contains(uid) else { return }
        settings.outputDevicePriority.append(uid)
        scheduleSave()
    }

    var inputDevicePriorityOrder: [String] {
        settings.inputDevicePriority
    }

    func setInputDevicePriorityOrder(_ uids: [String]) {
        settings.inputDevicePriority = uids
        scheduleSave()
    }

    func ensureInputDeviceInPriority(_ uid: String) {
        guard !settings.inputDevicePriority.contains(uid) else { return }
        settings.inputDevicePriority.append(uid)
        scheduleSave()
    }

    // MARK: - Hidden Devices

    /// Hides an output device from the main view. Has no effect when the device is the current default.
    func hideOutputDevice(uid: String) {
        settings.hiddenOutputDeviceUIDs.insert(uid)
        scheduleSave()
    }

    /// Reveals a previously hidden output device in the main view.
    func unhideOutputDevice(uid: String) {
        settings.hiddenOutputDeviceUIDs.remove(uid)
        scheduleSave()
    }

    /// Returns true if the output device is hidden from the main view.
    func isOutputDeviceHidden(_ uid: String) -> Bool {
        settings.hiddenOutputDeviceUIDs.contains(uid)
    }

    /// All UIDs of hidden output devices.
    var hiddenOutputDeviceUIDs: Set<String> {
        settings.hiddenOutputDeviceUIDs
    }

    /// Flips the hidden state of an output device based on the persisted set.
    /// Prefer this over read-then-hide/unhide from the view layer, which can
    /// desync under rapid taps that re-read stale captured state.
    func toggleOutputDeviceHidden(uid: String) {
        if settings.hiddenOutputDeviceUIDs.contains(uid) {
            settings.hiddenOutputDeviceUIDs.remove(uid)
        } else {
            settings.hiddenOutputDeviceUIDs.insert(uid)
        }
        scheduleSave()
    }

    /// Hides an input device from the main view. Has no effect when the device is the current default.
    func hideInputDevice(uid: String) {
        settings.hiddenInputDeviceUIDs.insert(uid)
        scheduleSave()
    }

    /// Reveals a previously hidden input device in the main view.
    func unhideInputDevice(uid: String) {
        settings.hiddenInputDeviceUIDs.remove(uid)
        scheduleSave()
    }

    /// Returns true if the input device is hidden from the main view.
    func isInputDeviceHidden(_ uid: String) -> Bool {
        settings.hiddenInputDeviceUIDs.contains(uid)
    }

    /// All UIDs of hidden input devices.
    var hiddenInputDeviceUIDs: Set<String> {
        settings.hiddenInputDeviceUIDs
    }

    /// Flips the hidden state of an input device based on the persisted set.
    func toggleInputDeviceHidden(uid: String) {
        if settings.hiddenInputDeviceUIDs.contains(uid) {
            settings.hiddenInputDeviceUIDs.remove(uid)
        } else {
            settings.hiddenInputDeviceUIDs.insert(uid)
        }
        scheduleSave()
    }

    /// Merges reordered connected devices into the full priority list, preserving
    /// disconnected device positions via an anchor algorithm.
    ///
    /// Each disconnected UID is anchored to the last connected UID that preceded it
    /// in `oldPriority`. When rebuilding, disconnected UIDs are inserted after their
    /// anchor (or at the start if no anchor exists).
    ///
    /// - Parameters:
    ///   - oldPriority: The full saved priority list (connected + disconnected UIDs).
    ///   - connectedOrder: The user's reordered list of currently-connected UIDs.
    /// - Returns: Merged priority list preserving disconnected positions relative to connected anchors.
    func mergeDevicePriorityOrder(oldPriority: [String], connectedOrder: [String]) {
        settings.outputDevicePriority = Self.mergePriorityOrder(oldPriority: oldPriority, connectedOrder: connectedOrder)
        scheduleSave()
    }

    /// Input device variant of `mergeDevicePriorityOrder`.
    func mergeInputDevicePriorityOrder(oldPriority: [String], connectedOrder: [String]) {
        settings.inputDevicePriority = Self.mergePriorityOrder(oldPriority: oldPriority, connectedOrder: connectedOrder)
        scheduleSave()
    }

    /// Pure function: merges reordered connected UIDs back into the full priority list.
    ///
    /// Algorithm:
    /// 1. Walk `oldPriority` and assign each disconnected UID an "anchor" — the last
    ///    connected UID that preceded it.  UIDs with no preceding connected UID use
    ///    `nil` anchor (inserted at the front).
    /// 2. Build result from `connectedOrder`, inserting disconnected groups after
    ///    their anchor.
    /// 3. Append any connected UIDs not in `oldPriority` at the end (brand new devices).
    static func mergePriorityOrder(oldPriority: [String], connectedOrder: [String]) -> [String] {
        let connectedSet = Set(connectedOrder)

        // Step 1: Build anchor map — disconnected UID → last connected UID before it (or nil)
        // Also collect ordering of disconnected UIDs per anchor to preserve relative order
        var anchoredGroups: [String?: [String]] = [:]  // anchor → [disconnected UIDs]
        var currentAnchor: String? = nil

        for uid in oldPriority {
            if connectedSet.contains(uid) {
                currentAnchor = uid
            } else {
                anchoredGroups[currentAnchor, default: []].append(uid)
            }
        }

        // Step 2: Build result — insert disconnected groups after their anchors
        var result: [String] = []

        // First, insert any disconnected UIDs anchored to nil (they were before all connected devices)
        if let prefixGroup = anchoredGroups[nil] {
            result.append(contentsOf: prefixGroup)
        }

        for uid in connectedOrder {
            result.append(uid)
            if let group = anchoredGroups[uid] {
                result.append(contentsOf: group)
            }
        }

        return result
    }

    /// Removes per-app settings for apps that are no longer active, not pinned,
    /// and have only default values. Preserves device routing (explicit user intent).
    ///
    /// - Parameter activeIdentifiers: Persistence identifiers of currently active apps.
    func pruneStaleSettings(keeping activeIdentifiers: Set<String>) {
        let allIdentifiers = Set(settings.appVolumes.keys)
            .union(settings.appBoosts.keys)
            .union(settings.appMutes.keys)
            .union(settings.appEQSettings.keys)
            .union(settings.appDeviceSelectionMode.keys)
            .union(settings.appSelectedDeviceUIDs.keys)

        var pruned = 0
        for identifier in allIdentifiers {
            // Keep active apps
            if activeIdentifiers.contains(identifier) { continue }
            // Keep pinned apps
            if settings.pinnedApps.contains(identifier) { continue }
            // Keep apps with explicit device routing (user intent)
            if settings.appDeviceRouting[identifier] != nil { continue }

            // Check if all remaining settings are default values
            let volume = settings.appVolumes[identifier]
            let mute = settings.appMutes[identifier]
            let eq = settings.appEQSettings[identifier]
            let selectionMode = settings.appDeviceSelectionMode[identifier]
            let selectedUIDs = settings.appSelectedDeviceUIDs[identifier]

            let boost = settings.appBoosts[identifier]

            let isDefaultVolume = volume == nil || volume == 1.0
            let isDefaultBoost = boost == nil || boost == BoostLevel.x1.rawValue
            let isDefaultMute = mute == nil || mute == false
            let isDefaultEQ = eq == nil || eq == .flat
            let isDefaultSelectionMode = selectionMode == nil
            let isDefaultSelectedUIDs = selectedUIDs == nil || selectedUIDs?.isEmpty == true

            guard isDefaultVolume && isDefaultBoost && isDefaultMute && isDefaultEQ
                    && isDefaultSelectionMode && isDefaultSelectedUIDs else {
                continue
            }

            // All values are defaults — safe to prune
            settings.appVolumes.removeValue(forKey: identifier)
            settings.appBoosts.removeValue(forKey: identifier)
            settings.appMutes.removeValue(forKey: identifier)
            settings.appEQSettings.removeValue(forKey: identifier)
            settings.appDeviceSelectionMode.removeValue(forKey: identifier)
            settings.appSelectedDeviceUIDs.removeValue(forKey: identifier)
            pruned += 1
        }

        if pruned > 0 {
            logger.info("Pruned \(pruned) stale app settings entries")
            scheduleSave()
        }
    }

    // MARK: - Per-Device AutoEQ

    func getAutoEQSelection(for deviceUID: String) -> AutoEQSelection? {
        settings.deviceAutoEQ[deviceUID]
    }

    func setAutoEQSelection(for deviceUID: String, to selection: AutoEQSelection?) {
        settings.deviceAutoEQ[deviceUID] = selection
        scheduleSave()
    }

    func favoriteAutoEQProfile(id: String) {
        settings.favoriteAutoEQProfiles.insert(id)
        scheduleSave()
    }

    func unfavoriteAutoEQProfile(id: String) {
        settings.favoriteAutoEQProfiles.remove(id)
        scheduleSave()
    }

    func isAutoEQFavorite(id: String) -> Bool {
        settings.favoriteAutoEQProfiles.contains(id)
    }

    var favoriteAutoEQProfileIDs: Set<String> {
        settings.favoriteAutoEQProfiles
    }

    /// A preset imported and not shown yet in the EQ Manager: the preset list marks it with a dot.
    func isAutoEQProfileUnopened(id: String) -> Bool {
        settings.unopenedAutoEQProfiles.contains(id)
    }

    func markAutoEQProfileUnopened(id: String) {
        guard settings.unopenedAutoEQProfiles.insert(id).inserted else { return }
        scheduleSave()
    }

    /// Shown in the EQ Manager, or deleted.
    func markAutoEQProfileOpened(id: String) {
        guard settings.unopenedAutoEQProfiles.remove(id) != nil else { return }
        scheduleSave()
    }

    // MARK: - AutoEQ Preset Dates

    /// When a preset of the library was added, last saved and last opened, as far as FineTune
    /// knows.
    func autoEQProfileDates(id: String) -> AutoEQProfileDates {
        settings.autoEQProfileDates[id] ?? AutoEQProfileDates()
    }

    func noteAutoEQProfileAdded(id: String, at date: Date = Date()) {
        settings.autoEQProfileDates[id, default: AutoEQProfileDates()].added = date
        scheduleSave()
    }

    func noteAutoEQProfileModified(id: String, at date: Date = Date()) {
        settings.autoEQProfileDates[id, default: AutoEQProfileDates()].modified = date
        scheduleSave()
    }

    func noteAutoEQProfileOpened(id: String, at date: Date = Date()) {
        settings.autoEQProfileDates[id, default: AutoEQProfileDates()].opened = date
        scheduleSave()
    }

    /// A deleted preset.
    func forgetAutoEQProfileDates(id: String) {
        guard settings.autoEQProfileDates.removeValue(forKey: id) != nil else { return }
        scheduleSave()
    }

    // MARK: - AutoEQ Preset Folders

    /// The folders of the EQ Manager's library, sorted by name.
    var autoEQPresetFolders: [AutoEQPresetFolder] {
        AutoEQPresetFolders.sorted(settings.autoEQPresetFolders)
    }

    /// Creates an empty folder and returns its ID.
    @discardableResult
    func createAutoEQPresetFolder(name: String) -> String {
        let folder = AutoEQPresetFolder(name: AutoEQPresetFolders.cleanName(name))
        settings.autoEQPresetFolders.append(folder)
        scheduleSave()
        return folder.id
    }

    func renameAutoEQPresetFolder(id: String, to name: String) {
        guard let index = settings.autoEQPresetFolders.firstIndex(where: { $0.id == id }) else { return }
        settings.autoEQPresetFolders[index].name = AutoEQPresetFolders.cleanName(name)
        scheduleSave()
    }

    /// Deletes the folder only: its presets are kept, out of any folder.
    func deleteAutoEQPresetFolder(id: String) {
        let count = settings.autoEQPresetFolders.count
        settings.autoEQPresetFolders.removeAll { $0.id == id }
        if settings.autoEQPresetFolders.count != count { scheduleSave() }
    }

    func setAutoEQPresetFolderExpanded(id: String, _ isExpanded: Bool) {
        guard let index = settings.autoEQPresetFolders.firstIndex(where: { $0.id == id }),
              settings.autoEQPresetFolders[index].isExpanded != isExpanded else { return }
        settings.autoEQPresetFolders[index].isExpanded = isExpanded
        scheduleSave()
    }

    /// Puts a preset in a folder, out of the one it was in; nil takes it out of its folder.
    func moveAutoEQProfile(id: String, toFolder folderID: String?) {
        if AutoEQPresetFolders.move(id, to: folderID, in: &settings.autoEQPresetFolders) {
            scheduleSave()
        }
    }

    func autoEQPresetFolderID(containing profileID: String) -> String? {
        AutoEQPresetFolders.folderID(containing: profileID, in: settings.autoEQPresetFolders)
    }

    /// Devices whose AutoEQ selection is this profile.
    func deviceUIDs(usingAutoEQProfile profileID: String) -> [String] {
        settings.deviceAutoEQ.filter { $0.value.profileID == profileID }.keys.sorted()
    }

    /// Point the device selections and the favorite of a profile to another one (when a
    /// preset takes over from the template it was made from). On/off states are kept. The new
    /// preset joins the folder of the old one, which stays in it.
    func remapAutoEQProfile(from oldID: String, to newID: String) {
        var changed = AutoEQPresetFolders.placeBeside(newID, of: oldID, in: &settings.autoEQPresetFolders)
        for (uid, selection) in settings.deviceAutoEQ where selection.profileID == oldID {
            settings.deviceAutoEQ[uid] = AutoEQSelection(profileID: newID, isEnabled: selection.isEnabled)
            changed = true
        }
        if settings.favoriteAutoEQProfiles.remove(oldID) != nil {
            settings.favoriteAutoEQProfiles.insert(newID)
            changed = true
        }
        if changed { scheduleSave() }
    }

    var autoEQPreampEnabled: Bool {
        get { settings.autoEQPreampEnabled }
        set {
            settings.autoEQPreampEnabled = newValue
            scheduleSave()
        }
    }

    // MARK: - AutoEQ User Presets

    /// Presets created or edited in the EQ Manager.
    var autoEQUserProfiles: [AutoEQProfile] {
        Array(settings.autoEQUserProfiles.values)
    }

    func saveAutoEQUserProfile(_ profile: AutoEQProfile) {
        settings.autoEQUserProfiles[profile.id] = profile
        scheduleSave()
    }

    func removeAutoEQUserProfile(id: String) {
        guard settings.autoEQUserProfiles.removeValue(forKey: id) != nil else { return }
        scheduleSave()
    }

    // MARK: - EQ Manager Window

    /// Last frame of the EQ Manager window (`NSWindow.frameDescriptor`).
    var eqManagerWindowFrame: String? {
        get { settings.eqManagerWindowFrame }
        set {
            guard newValue != settings.eqManagerWindowFrame else { return }
            settings.eqManagerWindowFrame = newValue
            scheduleSave()
        }
    }

    // MARK: - User EQ Presets

    /// Returns all user-created EQ presets, ordered by creation date (newest first).
    func getUserPresets() -> [UserEQPreset] {
        settings.userEQPresets.sorted { $0.createdAt > $1.createdAt }
    }

    /// Creates a new user EQ preset with the given name and band gains.
    /// Trims whitespace, falls back to "Untitled" for empty names,
    /// and auto-suffixes duplicates Finder-style: "Name (2)", "Name (3)", etc.
    /// Returns the created preset.
    @discardableResult
    func createUserPreset(name: String, settings eqSettings: EQSettings) -> UserEQPreset {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let baseName = trimmed.isEmpty ? "Untitled" : trimmed
        let finalName = uniquePresetName(baseName)
        let preset = UserEQPreset(name: finalName, settings: eqSettings)
        settings.userEQPresets.append(preset)
        scheduleSave()
        return preset
    }

    /// Renames an existing user preset. Trims whitespace; rejects empty names (no-op).
    /// Auto-suffixes if the new name collides with another preset.
    /// No-op if the preset ID is not found.
    func updateUserPreset(id: UUID, name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        guard let index = settings.userEQPresets.firstIndex(where: { $0.id == id }) else { return }
        let finalName = uniquePresetName(trimmed, excluding: id)
        settings.userEQPresets[index].name = finalName
        scheduleSave()
    }

    /// Generates a unique preset name by appending (2), (3), etc. if the name
    /// already exists among user presets. Follows Finder duplicate naming convention.
    /// - Parameters:
    ///   - name: The desired base name.
    ///   - excludeID: A preset ID to exclude from collision checks (used during rename).
    /// - Returns: A unique name, either the original or with a numeric suffix.
    private func uniquePresetName(_ name: String, excluding excludeID: UUID? = nil) -> String {
        let existingNames = Set(
            settings.userEQPresets
                .filter { $0.id != excludeID }
                .map { $0.name }
        )
        guard existingNames.contains(name) else { return name }

        var counter = 2
        while true {
            let candidate = "\(name) (\(counter))"
            if !existingNames.contains(candidate) { return candidate }
            counter += 1
        }
    }

    /// Deletes a user preset by ID. No-op if the preset ID is not found.
    func deleteUserPreset(id: UUID) {
        settings.userEQPresets.removeAll { $0.id == id }
        scheduleSave()
    }

    // MARK: - App-Wide Settings

    var appSettings: AppSettings {
        get { settings.appSettings }
        set { updateAppSettings(newValue) }
    }

    func updateAppSettings(_ newSettings: AppSettings) {
        // Handle launch at login separately via ServiceManagement
        if newSettings.launchAtLogin != settings.appSettings.launchAtLogin {
            setLaunchAtLogin(newSettings.launchAtLogin)
        }
        settings.appSettings = newSettings
        scheduleSave()
    }

    private func setLaunchAtLogin(_ enabled: Bool) {
        do {
            if enabled {
                try SMAppService.mainApp.register()
                logger.info("Registered for launch at login")
            } else {
                try SMAppService.mainApp.unregister()
                logger.info("Unregistered from launch at login")
            }
        } catch {
            logger.error("Failed to set launch at login: \(error.localizedDescription)")
        }
    }

    /// Returns the actual launch at login status from the system
    var isLaunchAtLoginEnabled: Bool {
        SMAppService.mainApp.status == .enabled
    }

    // MARK: - Reset All Settings

    /// Resets all per-app settings and app-wide settings to defaults
    func resetAllSettings() {
        settings.appVolumes.removeAll()
        settings.appBoosts.removeAll()
        settings.appDeviceRouting.removeAll()
        settings.appMutes.removeAll()
        settings.appEQSettings.removeAll()
        settings.pinnedApps.removeAll()
        settings.pinnedAppInfo.removeAll()
        settings.ignoredApps.removeAll()
        settings.ignoredAppInfo.removeAll()
        settings.appSettings = AppSettings()
        settings.systemSoundsFollowsDefault = true
        settings.lockedInputDeviceUID = nil
        settings.preferredInputDeviceUID = nil
        settings.ddcVolumes.removeAll()
        settings.ddcMuteStates.removeAll()
        settings.ddcSavedVolumes.removeAll()
        settings.volumePluginChoices.removeAll()
        settings.automaticVolumePlugins.removeAll()
        settings.pluginDeviceVolumes.removeAll()
        settings.pluginDeviceMuteStates.removeAll()
        settings.softwareDeviceVolumes.removeAll()
        settings.softwareDeviceMuteStates.removeAll()
        settings.softwareDeviceSavedVolumes.removeAll()
        settings.deviceMasterVolumes.removeAll()
        settings.deviceVolumeTierOverride.removeAll()
        settings.deviceIconOverrides.removeAll()
        settings.keepAliveDeviceUIDs.removeAll()
        settings.stereoSwappedDeviceUIDs.removeAll()
        settings.outputDevicePriority.removeAll()
        settings.inputDevicePriority.removeAll()
        settings.hiddenOutputDeviceUIDs.removeAll()
        settings.hiddenInputDeviceUIDs.removeAll()
        settings.autoEQPreampEnabled = true
        settings.deviceAutoEQ.removeAll()
        settings.favoriteAutoEQProfiles.removeAll()
        // The user's presets and templates are not settings: they are kept (deleting one is a
        // separate, explicit action)
        settings.eqManagerWindowFrame = nil
        settings.appDeviceSelectionMode.removeAll()
        settings.appSelectedDeviceUIDs.removeAll()
        settings.userEQPresets.removeAll()

        // Also unregister from launch at login
        try? SMAppService.mainApp.unregister()

        scheduleSave()
        logger.info("Reset all settings to defaults")
    }

    private func loadFromDisk() {
        guard FileManager.default.fileExists(atPath: settingsURL.path) else { return }

        do {
            let data = try Data(contentsOf: settingsURL)
            settings = try JSONDecoder().decode(Settings.self, from: data)
            logger.debug("Loaded settings with \(self.settings.appVolumes.count) volumes, \(self.settings.appDeviceRouting.count) device routings, \(self.settings.appMutes.count) mutes, \(self.settings.appEQSettings.count) EQ settings")
        } catch {
            logger.error("Failed to load settings: \(error.localizedDescription)")
            // Backup corrupted file before resetting
            let backupURL = settingsURL.deletingPathExtension().appendingPathExtension("backup.json")
            try? FileManager.default.removeItem(at: backupURL)  // Remove old backup if exists
            try? FileManager.default.copyItem(at: settingsURL, to: backupURL)
            logger.warning("Backed up corrupted settings to \(backupURL.lastPathComponent)")
            settings = Settings()
        }
    }

    private func scheduleSave() {
        saveTask?.cancel()
        saveTask = Task {
            try? await Task.sleep(for: .milliseconds(500))
            guard !Task.isCancelled else { return }
            let snapshot = settings
            let url = settingsURL
            let data = try? JSONEncoder().encode(snapshot)
            guard let data else { return }
            Task.detached(priority: .utility) {
                do {
                    try Self.writeData(data, to: url)
                } catch {
                    // Avoid actor hops/logging on audio-critical paths; failures are
                    // non-fatal and will retry on the next settings mutation.
                }
            }
        }
    }

    /// Immediately writes pending changes to disk.
    /// Call this on app termination to prevent data loss.
    func flushSync() {
        saveTask?.cancel()
        saveTask = nil
        writeToDisk()
    }

    private func writeToDisk() {
        do {
            let data = try JSONEncoder().encode(settings)
            try Self.writeData(data, to: settingsURL)

            logger.debug("Saved settings")
        } catch {
            logger.error("Failed to save settings: \(error.localizedDescription)")
        }
    }

    private nonisolated static func writeData(_ data: Data, to url: URL) throws {
        let directory = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try data.write(to: url, options: .atomic)
    }

    private func normalizedDeviceVolume(_ volume: Float) -> Float {
        guard volume.isFinite else { return 1.0 }
        return max(0.0, min(1.0, volume))
    }
}
