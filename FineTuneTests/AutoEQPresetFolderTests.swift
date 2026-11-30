// FineTuneTests/AutoEQPresetFolderTests.swift
//
// Folders sort the EQ Manager's library: a preset is in one folder at most, a folder only
// sorts (deleting it keeps its presets), and folders are remembered across launches.

import Testing
import Foundation
@testable import FineTune

@Suite("EQ Manager — preset folders")
@MainActor
struct AutoEQPresetFolderTests {

    private func makeSettings(_ directory: URL = FileManager.default.temporaryDirectory
        .appendingPathComponent(UUID().uuidString)) -> SettingsManager {
        SettingsManager(directory: directory)
    }

    @Test("A preset moves between folders and out of them")
    func move() {
        var folders = [AutoEQPresetFolder(id: "a", name: "A"), AutoEQPresetFolder(id: "b", name: "B")]

        #expect(AutoEQPresetFolders.move("p", to: "a", in: &folders))
        #expect(AutoEQPresetFolders.folderID(containing: "p", in: folders) == "a")

        #expect(AutoEQPresetFolders.move("p", to: "b", in: &folders))
        #expect(folders[0].profileIDs.isEmpty)
        #expect(folders[1].profileIDs == ["p"])

        #expect(!AutoEQPresetFolders.move("p", to: "b", in: &folders))
        #expect(!AutoEQPresetFolders.move("p", to: "missing", in: &folders))
        #expect(folders[1].profileIDs == ["p"])

        #expect(AutoEQPresetFolders.move("p", to: nil, in: &folders))
        #expect(AutoEQPresetFolders.folderID(containing: "p", in: folders) == nil)
    }

    @Test("A preset made from a template joins the template's folder, which keeps the template")
    func placeBeside() {
        var folders = [AutoEQPresetFolder(id: "a", name: "A", profileIDs: ["template"])]

        #expect(AutoEQPresetFolders.placeBeside("preset", of: "template", in: &folders))
        #expect(folders[0].profileIDs == ["template", "preset"])

        // Not filed: nothing to follow
        #expect(!AutoEQPresetFolders.placeBeside("other", of: "unfiled", in: &folders))
    }

    @Test("Names are trimmed and never empty; folders are listed by name")
    func names() {
        #expect(AutoEQPresetFolders.cleanName("  HD 600 ") == "HD 600")
        #expect(AutoEQPresetFolders.cleanName("   ") == "New Folder")

        let sorted = AutoEQPresetFolders.sorted([
            AutoEQPresetFolder(name: "Sennheiser 10"),
            AutoEQPresetFolder(name: "AirPods"),
            AutoEQPresetFolder(name: "Sennheiser 2"),
        ])
        #expect(sorted.map(\.name) == ["AirPods", "Sennheiser 2", "Sennheiser 10"])
    }

    @Test("Deleting a folder keeps its presets, out of any folder")
    func deleteFolder() {
        let settings = makeSettings()
        let id = settings.createAutoEQPresetFolder(name: "AirPods Max")
        settings.moveAutoEQProfile(id: "apm2", toFolder: id)
        #expect(settings.autoEQPresetFolderID(containing: "apm2") == id)

        settings.deleteAutoEQPresetFolder(id: id)
        #expect(settings.autoEQPresetFolders.isEmpty)
        #expect(settings.autoEQPresetFolderID(containing: "apm2") == nil)
    }

    @Test("Remapping a template to its preset files the preset beside it")
    func remap() {
        let settings = makeSettings()
        let id = settings.createAutoEQPresetFolder(name: "HD 600")
        settings.moveAutoEQProfile(id: "template", toFolder: id)

        settings.remapAutoEQProfile(from: "template", to: "preset")
        #expect(settings.autoEQPresetFolderID(containing: "template") == id)
        #expect(settings.autoEQPresetFolderID(containing: "preset") == id)
    }

    @Test("Folders, their presets and their open state are remembered across launches")
    func persisted() {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let settings = makeSettings(directory)
        let id = settings.createAutoEQPresetFolder(name: "AirPods Max")
        settings.moveAutoEQProfile(id: "apm2", toFolder: id)
        settings.setAutoEQPresetFolderExpanded(id: id, false)
        settings.renameAutoEQPresetFolder(id: id, to: "APM 2")
        settings.flushSync()

        let reloaded = makeSettings(directory)
        #expect(reloaded.autoEQPresetFolders == [
            AutoEQPresetFolder(id: id, name: "APM 2", profileIDs: ["apm2"], isExpanded: false)
        ])
    }

    @Test("The folder listed is remembered by a key that reads back the same")
    func sidebarKeys() {
        typealias Folder = EQManagerPresetChooser.LibraryFolder
        for folder in [Folder.favorites, .defaultFolder, .folder(id: "8C1F-AB")] {
            #expect(Folder(key: folder.key) == folder)
        }
        // An unknown key lists Default
        #expect(Folder(key: "") == .defaultFolder)
        #expect(Folder.folder(id: "x").userFolderID == "x")
        #expect(Folder.defaultFolder.userFolderID == nil)
    }

    @Test("Settings saved before folders existed load with none")
    func olderSettings() throws {
        let decoded = try JSONDecoder().decode(SettingsManager.Settings.self, from: Data(#"{"version": 12}"#.utf8))
        #expect(decoded.autoEQPresetFolders.isEmpty)
    }
}
