// FineTuneTests/UnopenedPresetTests.swift
//
// An imported preset is marked as not opened yet (a dot in the preset list) until the EQ
// Manager shows it, and the mark is remembered across launches.

import Testing
import Foundation
@testable import FineTune

@Suite("EQ Manager — presets not opened yet")
@MainActor
struct UnopenedPresetTests {

    private func makeSettings(_ directory: URL) -> SettingsManager {
        SettingsManager(directory: directory)
    }

    @Test("Marked when imported, cleared when opened")
    func markAndClear() {
        let settings = makeSettings(FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        #expect(!settings.isAutoEQProfileUnopened(id: "imported"))

        settings.markAutoEQProfileUnopened(id: "imported")
        #expect(settings.isAutoEQProfileUnopened(id: "imported"))
        #expect(!settings.isAutoEQProfileUnopened(id: "other"))

        settings.markAutoEQProfileOpened(id: "imported")
        #expect(!settings.isAutoEQProfileUnopened(id: "imported"))
    }

    @Test("The mark is remembered across launches")
    func persisted() {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let settings = makeSettings(directory)
        settings.markAutoEQProfileUnopened(id: "imported")
        settings.flushSync()

        #expect(makeSettings(directory).isAutoEQProfileUnopened(id: "imported"))
    }

    @Test("Settings saved before the mark existed load with no preset marked")
    func olderSettings() throws {
        let decoded = try JSONDecoder().decode(SettingsManager.Settings.self, from: Data(#"{"version": 12}"#.utf8))
        #expect(decoded.unopenedAutoEQProfiles.isEmpty)
    }
}
