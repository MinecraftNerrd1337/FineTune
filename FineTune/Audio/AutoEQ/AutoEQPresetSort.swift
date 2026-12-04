// FineTune/Audio/AutoEQ/AutoEQPresetSort.swift
import Foundation

/// When a preset of the library was added, last saved and last opened, to sort the presets by
/// date. Presets added before FineTune kept these dates have none.
struct AutoEQProfileDates: Codable, Equatable, Sendable {
    var added: Date?
    var modified: Date?
    var opened: Date?

    init(added: Date? = nil, modified: Date? = nil, opened: Date? = nil) {
        self.added = added
        self.modified = modified
        self.opened = opened
    }
}

/// An order of the EQ Manager's preset chooser, as in the Finder: the chooser sorts by one,
/// then by a second for the presets the first leaves equal, then by name.
enum AutoEQPresetSortKey: String, CaseIterable, Identifiable, Sendable {
    case name
    case favoritesFirst
    case templatesFirst
    case presetsFirst
    case dateAdded
    case dateModified
    case lastOpened

    var id: String { rawValue }

    var title: String {
        switch self {
        case .name: "Name"
        case .favoritesFirst: "Favorites First"
        case .templatesFirst: "Templates First"
        case .presetsFirst: "Presets First"
        case .dateAdded: "Date Added"
        case .dateModified: "Date Modified"
        case .lastOpened: "Last Opened"
        }
    }

    /// Whether this order can come after `primary` in Then By. Name always can, since it breaks
    /// the ties of every order. Nothing else can come after Name, which leaves no ties, nor after
    /// itself or its reverse, which leave nothing for it to sort.
    func canFollow(_ primary: AutoEQPresetSortKey) -> Bool {
        switch (self, primary) {
        case (.name, _): true
        case (_, .name): false
        case (.templatesFirst, .presetsFirst), (.presetsFirst, .templatesFirst): false
        default: self != primary
        }
    }
}

enum AutoEQPresetSort {
    /// The orders after `key` is picked to sort by, as the Finder's columns do: the order the list
    /// was sorted by becomes Then By, a Then By the user picked is kept while it still sorts
    /// something, and picking the Then By swaps the two. Name sorts everything, so it takes
    /// Name as Then By.
    static func picking(
        _ key: AutoEQPresetSortKey,
        primary: AutoEQPresetSortKey,
        secondary: AutoEQPresetSortKey
    ) -> (primary: AutoEQPresetSortKey, secondary: AutoEQPresetSortKey) {
        guard key != primary else { return (primary, secondary) }
        guard key != .name else { return (.name, .name) }
        if secondary == .name || secondary == key || !secondary.canFollow(key) {
            return (key, primary.canFollow(key) ? primary : .name)
        }
        return (key, secondary)
    }

    /// What the orders read of a preset.
    struct Attributes: Equatable, Sendable {
        var name: String
        var isFavorite = false
        var isTemplate = false
        var dates = AutoEQProfileDates()
    }

    /// `items` sorted by `keys` in turn, then by name when `nameBreaksTies`, then in their own
    /// order. A search passes its results by relevance and no name, so that the orders it keeps
    /// leave them by relevance.
    static func sorted<Item>(
        _ items: [Item],
        by keys: [AutoEQPresetSortKey],
        nameBreaksTies: Bool = true,
        attributes: (Item) -> Attributes
    ) -> [Item] {
        let keys = nameBreaksTies ? keys + [.name] : keys.filter { $0 != .name }
        guard !keys.isEmpty else { return items }
        let decorated = items.enumerated().map { (index: $0.offset, item: $0.element, attributes: attributes($0.element)) }
        return decorated.sorted { a, b in
            for key in keys {
                switch compare(a.attributes, b.attributes, by: key) {
                case .orderedAscending: return true
                case .orderedDescending: return false
                case .orderedSame: continue
                }
            }
            return a.index < b.index
        }
        .map(\.item)
    }

    /// Ascending when `a` comes first.
    static func compare(_ a: Attributes, _ b: Attributes, by key: AutoEQPresetSortKey) -> ComparisonResult {
        switch key {
        case .name: a.name.localizedStandardCompare(b.name)
        case .favoritesFirst: first(a.isFavorite, b.isFavorite)
        case .templatesFirst: first(a.isTemplate, b.isTemplate)
        case .presetsFirst: first(!a.isTemplate, !b.isTemplate)
        case .dateAdded: newestFirst(a.dates.added, b.dates.added)
        // A preset never saved since it was added was last modified then
        case .dateModified: newestFirst(a.dates.modified ?? a.dates.added, b.dates.modified ?? b.dates.added)
        case .lastOpened: newestFirst(a.dates.opened, b.dates.opened)
        }
    }

    private static func first(_ a: Bool, _ b: Bool) -> ComparisonResult {
        a == b ? .orderedSame : (a ? .orderedAscending : .orderedDescending)
    }

    /// The most recent first; a preset with no date last.
    private static func newestFirst(_ a: Date?, _ b: Date?) -> ComparisonResult {
        switch (a, b) {
        case (nil, nil): .orderedSame
        case (nil, _): .orderedDescending
        case (_, nil): .orderedAscending
        case let (a?, b?): a == b ? .orderedSame : (a > b ? .orderedAscending : .orderedDescending)
        }
    }
}
