// FineTuneTests/AutoEQPresetSortTests.swift
//
// The preset chooser sorts as the Finder does: by one order, then by a second for the presets
// the first leaves equal, then by name. A search keeps its relevance order instead of the name.

import Testing
import Foundation
@testable import FineTune

@Suite("EQ Manager — preset sort")
@MainActor
struct AutoEQPresetSortTests {

    private typealias Item = AutoEQPresetSort.Attributes

    private func names(_ items: [Item], by keys: [AutoEQPresetSortKey], nameBreaksTies: Bool = true) -> [String] {
        AutoEQPresetSort.sorted(items, by: keys, nameBreaksTies: nameBreaksTies) { $0 }.map(\.name)
    }

    private let day: TimeInterval = 86_400

    @Test("Name orders as the Finder does, numbers by value")
    func byName() {
        let items = [Item(name: "HD 800"), Item(name: "AKG K240"), Item(name: "HD 60")]
        #expect(names(items, by: [.name]) == ["AKG K240", "HD 60", "HD 800"])
    }

    @Test("A second order sorts what the first leaves equal, then the name")
    func secondary() {
        let items = [
            Item(name: "B", isFavorite: false, isTemplate: true),
            Item(name: "A", isFavorite: true, isTemplate: false),
            Item(name: "D", isFavorite: true, isTemplate: true),
            Item(name: "C", isFavorite: false, isTemplate: false),
        ]
        #expect(names(items, by: [.favoritesFirst]) == ["A", "D", "B", "C"])
        #expect(names(items, by: [.favoritesFirst, .templatesFirst]) == ["D", "A", "B", "C"])
        #expect(names(items, by: [.presetsFirst, .favoritesFirst]) == ["A", "C", "D", "B"])
    }

    @Test("Dates put the most recent first, and the presets with none last")
    func dates() {
        let now = Date()
        let items = [
            Item(name: "Old", dates: AutoEQProfileDates(added: now - 3 * day)),
            Item(name: "None"),
            Item(name: "New", dates: AutoEQProfileDates(added: now - day, opened: now - 5 * day)),
            Item(name: "Saved", dates: AutoEQProfileDates(added: now - 4 * day, modified: now, opened: now)),
        ]
        #expect(names(items, by: [.dateAdded]) == ["New", "Old", "Saved", "None"])
        // A preset never saved was last modified when it was added
        #expect(names(items, by: [.dateModified]) == ["Saved", "New", "Old", "None"])
        #expect(names(items, by: [.lastOpened]) == ["Saved", "New", "None", "Old"])
    }

    @Test("A search keeps its relevance order where the orders leave presets equal")
    func searchKeepsRelevance() {
        let results = [Item(name: "Z", isFavorite: false), Item(name: "Y", isFavorite: true), Item(name: "X")]
        #expect(names(results, by: [.name], nameBreaksTies: false) == ["Z", "Y", "X"])
        #expect(names(results, by: [.favoritesFirst], nameBreaksTies: false) == ["Y", "Z", "X"])
    }

    @Test("Dates are kept for a preset, and forgotten when it is deleted")
    func storedDates() {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let settings = SettingsManager(directory: directory)
        let added = Date(timeIntervalSince1970: 1_000)
        settings.noteAutoEQProfileAdded(id: "p", at: added)
        settings.noteAutoEQProfileOpened(id: "p", at: added + day)
        #expect(settings.autoEQProfileDates(id: "p") == AutoEQProfileDates(added: added, opened: added + day))
        settings.forgetAutoEQProfileDates(id: "p")
        #expect(settings.autoEQProfileDates(id: "p") == AutoEQProfileDates())
    }

    @Test("Then By offers only the orders that still sort something after Sort By")
    func thenByChoices() {
        let choices = { (primary: AutoEQPresetSortKey) in AutoEQPresetSortKey.allCases.filter { $0.canFollow(primary) } }
        #expect(choices(.name) == [.name])
        #expect(choices(.favoritesFirst) == [.name, .templatesFirst, .presetsFirst, .dateAdded, .dateModified, .lastOpened])
        #expect(choices(.templatesFirst) == [.name, .favoritesFirst, .dateAdded, .dateModified, .lastOpened])
        #expect(choices(.presetsFirst) == [.name, .favoritesFirst, .dateAdded, .dateModified, .lastOpened])
        #expect(choices(.dateAdded) == [.name, .favoritesFirst, .templatesFirst, .presetsFirst, .dateModified, .lastOpened])
    }

    @Test("Picking Sort By moves Then By as the Finder's columns do")
    func pickingPrimary() {
        func picking(_ key: AutoEQPresetSortKey, primary: AutoEQPresetSortKey, secondary: AutoEQPresetSortKey) -> [AutoEQPresetSortKey] {
            let orders = AutoEQPresetSort.picking(key, primary: primary, secondary: secondary)
            return [orders.primary, orders.secondary]
        }
        // The order the list was sorted by becomes Then By.
        #expect(picking(.templatesFirst, primary: .favoritesFirst, secondary: .name) == [.templatesFirst, .favoritesFirst])
        #expect(picking(.favoritesFirst, primary: .name, secondary: .name) == [.favoritesFirst, .name])
        // A Then By the user picked is kept.
        #expect(picking(.templatesFirst, primary: .favoritesFirst, secondary: .dateModified) == [.templatesFirst, .dateModified])
        // Picking the Then By swaps the two.
        #expect(picking(.dateModified, primary: .favoritesFirst, secondary: .dateModified) == [.dateModified, .favoritesFirst])
        // A Then By that would sort nothing after the new order gives way to the previous one.
        #expect(picking(.templatesFirst, primary: .favoritesFirst, secondary: .presetsFirst) == [.templatesFirst, .favoritesFirst])
        // Nor does the previous order come after its reverse.
        #expect(picking(.presetsFirst, primary: .templatesFirst, secondary: .name) == [.presetsFirst, .name])
        // Name leaves no ties, so Then By goes back to Name.
        #expect(picking(.name, primary: .favoritesFirst, secondary: .dateAdded) == [.name, .name])
        // Picking the order already picked changes nothing.
        #expect(picking(.favoritesFirst, primary: .favoritesFirst, secondary: .dateAdded) == [.favoritesFirst, .dateAdded])
    }

    @Test("Every order has a title for the menu")
    func titles() {
        #expect(Set(AutoEQPresetSortKey.allCases.map(\.title)).count == AutoEQPresetSortKey.allCases.count)
    }
}
