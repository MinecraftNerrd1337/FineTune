// FineTune/Audio/AutoEQ/AutoEQPresetFolder.swift
import Foundation

/// A folder of the EQ Manager's library, to sort presets and templates, for example the
/// several presets of one pair of headphones. It holds the IDs of the presets in it, which
/// stay where they are stored: a folder only sorts them, and deleting it deletes none.
struct AutoEQPresetFolder: Codable, Equatable, Identifiable, Sendable {
    let id: String
    var name: String
    /// Presets and templates of the library in the folder, in the order they were put in
    var profileIDs: [String]
    /// Shows its presets in the list
    var isExpanded: Bool

    init(id: String = UUID().uuidString, name: String, profileIDs: [String] = [], isExpanded: Bool = true) {
        self.id = id
        self.name = name
        self.profileIDs = profileIDs
        self.isExpanded = isExpanded
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? ""
        profileIDs = try c.decodeIfPresent([String].self, forKey: .profileIDs) ?? []
        isExpanded = try c.decodeIfPresent(Bool.self, forKey: .isExpanded) ?? true
    }
}

/// The changes made to the library's folders. A preset is in one folder at most.
enum AutoEQPresetFolders {
    /// The folder a preset is in, if any.
    static func folderID(containing profileID: String, in folders: [AutoEQPresetFolder]) -> String? {
        folders.first { $0.profileIDs.contains(profileID) }?.id
    }

    /// Puts a preset in a folder, out of the one it was in; nil takes it out of any folder.
    /// An unknown folder changes nothing. Returns whether anything changed.
    @discardableResult
    static func move(_ profileID: String, to folderID: String?, in folders: inout [AutoEQPresetFolder]) -> Bool {
        let current = self.folderID(containing: profileID, in: folders)
        guard current != folderID else { return false }
        if let folderID, !folders.contains(where: { $0.id == folderID }) { return false }

        for index in folders.indices {
            folders[index].profileIDs.removeAll { $0 == profileID }
        }
        if let folderID, let index = folders.firstIndex(where: { $0.id == folderID }) {
            folders[index].profileIDs.append(profileID)
        }
        return true
    }

    /// Puts a preset made from another one in the same folder, next to it (a template's
    /// preset beside its template). Returns whether anything changed.
    @discardableResult
    static func placeBeside(_ newID: String, of oldID: String, in folders: inout [AutoEQPresetFolder]) -> Bool {
        guard newID != oldID,
              let folderID = folderID(containing: oldID, in: folders),
              self.folderID(containing: newID, in: folders) == nil
        else { return false }
        return move(newID, to: folderID, in: &folders)
    }

    /// A folder's name: trimmed, and never empty.
    static func cleanName(_ name: String) -> String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "New Folder" : trimmed
    }

    /// Sorted by name, as the list shows them.
    static func sorted(_ folders: [AutoEQPresetFolder]) -> [AutoEQPresetFolder] {
        folders.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }
}
