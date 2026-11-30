// FineTune/Views/EQManager/EQManagerPresetChooser.swift
import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// Sheet of the EQ Manager window: pick the preset to view, create an empty one,
/// or import a ParametricEQ.txt or GraphicEQ.txt file (AutoEQ, Wavelet, Equalizer APO).
/// The library lists the user's presets, then the templates (imported files and downloaded
/// catalog profiles), whose changes are saved as new presets. Folders, listed first, sort
/// presets and templates; a preset's right-click menu moves it in or out of one.
@MainActor
struct EQManagerPresetChooser: View {
    @Bindable var settings: SettingsManager
    let profileManager: AutoEQProfileManager
    let selectedPresetID: String?
    /// While choosing a preset to compare with: the preset shown, which the chosen one is
    /// compared with. Listed first and marked, it cannot be chosen.
    var basePresetID: String? = nil
    var title = "Choose a Preset"
    /// Shows the New Preset and Import buttons.
    var allowsCreation = true
    let onChoose: (AutoEQProfile) -> Void
    /// Lists the preset shown first, with a cross on hover that shows none without choosing
    /// another preset.
    var onDeselect: (() -> Void)? = nil
    /// A filter list picked to import: the chooser closes, and its base rate is asked for in a
    /// sheet of its own. Without it, the list is imported at the last rate chosen.
    var onImportFilterList: ((EQManagerImportRequest) -> Void)? = nil
    /// Offers Delete in the context menu of a preset or template of the library, after a
    /// confirmation. The caller deletes it and frees the devices that use it.
    var onDelete: ((_ profileID: String) -> Void)? = nil
    let onCancel: () -> Void

    private enum Mode { case choose, create }

    /// What the folder name is asked for: a new folder, with the preset to put in it if any,
    /// or a folder to rename.
    private enum FolderPrompt: Equatable {
        case create(movingProfileID: String?)
        case rename(folderID: String)
    }

    @State private var mode: Mode = .choose
    /// Searches the user's library by default; the AutoEQ catalog is opt-in.
    @State private var scope: AutoEQSearchScope = .library
    @State private var downloadingID: String?
    /// Bumped after a download so rows re-read the library.
    @State private var libraryRevision = 0
    @State private var searchText = ""
    @State private var debouncedQuery = ""
    @State private var debounceTask: Task<Void, Never>?
    @State private var searchResult = AutoEQSearchResult(entries: [], totalCount: 0)
    @State private var hoveredID: String?
    /// The library profile whose deletion waits for confirmation.
    @State private var deleteCandidate: AutoEQCatalogEntry?
    @State private var loadingID: String?
    @State private var errorMessage: String?
    @State private var isImporterPresented = false

    /// The name asked for a new folder or a renamed one
    @State private var folderPrompt: FolderPrompt?
    @State private var folderName = ""

    @State private var newName = ""
    @State private var newKind: AutoEQPresetKind = .parametric
    @State private var newEngine: AutoEQCorrectionEngine = .minimumPhaseFIR
    @FocusState private var isSearchFocused: Bool

    /// Wide enough for most headphone names in full.
    private static let size = CGSize(width: 600, height: 520)

    var body: some View {
        VStack(spacing: 0) {
            switch mode {
            case .choose: chooseView
            case .create: createView
            }
        }
        .frame(width: Self.size.width, height: Self.size.height)
        .fileImporter(isPresented: $isImporterPresented, allowedContentTypes: [.plainText]) { result in
            if case .success(let url) = result { importFile(url) }
        }
    }

    // MARK: - Choose

    private var chooseView: some View {
        VStack(spacing: 0) {
            header(title)

            searchField
                .padding(.horizontal, DesignTokens.Spacing.lg)
                .padding(.bottom, DesignTokens.Spacing.sm)

            Picker("Search in", selection: $scope) {
                ForEach(AutoEQSearchScope.allCases) { Text($0.displayName).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .padding(.horizontal, DesignTokens.Spacing.lg)
            .padding(.bottom, DesignTokens.Spacing.sm)

            Divider()

            list

            if let errorMessage {
                Text(errorMessage)
                    .font(.system(size: 11))
                    .foregroundStyle(.red.opacity(0.9))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, DesignTokens.Spacing.lg)
                    .padding(.top, DesignTokens.Spacing.xs)
            }

            Divider()

            HStack(spacing: DesignTokens.Spacing.sm) {
                if allowsCreation {
                    Button("New Preset...") {
                        newName = ""
                        mode = .create
                    }
                    Button("Import File...") { isImporterPresented = true }
                        .help("A ParametricEQ.txt or GraphicEQ.txt file from AutoEQ, Wavelet or Equalizer APO")
                    Button("New Folder...") { askFolderName(.create(movingProfileID: nil)) }
                        .help("A folder to sort presets, for example the ones of one pair of headphones")
                }
                Spacer()
                Button("Cancel", action: onCancel)
                    .keyboardShortcut(.cancelAction)
            }
            .padding(DesignTokens.Spacing.md)
        }
        .onAppear { isSearchFocused = true }
        .onChange(of: searchText) { _, newValue in
            debounceTask?.cancel()
            debounceTask = Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(150))
                guard !Task.isCancelled else { return }
                debouncedQuery = newValue
            }
        }
        .onChange(of: debouncedQuery) { _, _ in runSearch() }
        .onChange(of: scope) { _, _ in runSearch() }
        .confirmationDialog(
            "Delete “\(deleteCandidate?.name ?? "")”?",
            isPresented: Binding(get: { deleteCandidate != nil }, set: { if !$0 { deleteCandidate = nil } }),
            titleVisibility: .visible,
            presenting: deleteCandidate
        ) { entry in
            Button("Delete", role: .destructive) { delete(entry) }
            Button("Cancel", role: .cancel) {}
        } message: { entry in
            Text(deleteMessage(entry))
        }
        .alert(
            folderPromptTitle,
            isPresented: Binding(get: { folderPrompt != nil }, set: { if !$0 { folderPrompt = nil } })
        ) {
            TextField("Name", text: $folderName)
            Button(folderPromptAction) { commitFolderName() }
            Button("Cancel", role: .cancel) {}
        }
    }

    // MARK: - Folders

    private var folderPromptTitle: String {
        if case .rename = folderPrompt { return "Rename Folder" }
        return "New Folder"
    }

    private var folderPromptAction: String {
        if case .rename = folderPrompt { return "Rename" }
        return "Create"
    }

    private func askFolderName(_ prompt: FolderPrompt) {
        if case .rename(let id) = prompt {
            folderName = settings.autoEQPresetFolders.first { $0.id == id }?.name ?? ""
        } else {
            folderName = ""
        }
        folderPrompt = prompt
    }

    private func commitFolderName() {
        switch folderPrompt {
        case .create(let movingProfileID):
            let id = settings.createAutoEQPresetFolder(name: folderName)
            if let movingProfileID {
                settings.moveAutoEQProfile(id: movingProfileID, toFolder: id)
            }
        case .rename(let id):
            settings.renameAutoEQPresetFolder(id: id, to: folderName)
        case nil:
            break
        }
        folderPrompt = nil
    }

    /// The library profiles of a folder, sorted by name; a deleted one is left out.
    private func entries(of folder: AutoEQPresetFolder) -> [AutoEQCatalogEntry] {
        folder.profileIDs
            .compactMap { profileManager.profile(for: $0) }
            .filter { $0.source.isLocal }
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
            .map { libraryEntry($0) }
    }

    /// A folder, opened or closed with a click; its right-click menu renames or deletes it.
    private func folderRow(_ folder: AutoEQPresetFolder, count: Int) -> some View {
        let hoverID = "folder/\(folder.id)"
        let isHovered = hoveredID == hoverID
        return HStack(spacing: DesignTokens.Spacing.sm) {
            Image(systemName: "chevron.right")
                .font(.system(size: 9, weight: .semibold))
                .foregroundStyle(DesignTokens.Colors.textTertiary)
                .rotationEffect(.degrees(folder.isExpanded ? 90 : 0))
                .frame(width: 10)
            Image(systemName: folder.isExpanded ? "folder" : "folder.fill")
                .font(.system(size: 12))
                .foregroundStyle(Color.accentColor)
            Text(folder.name)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(DesignTokens.Colors.textPrimary)
                .lineLimit(1)
            Spacer()
            Text("\(count)")
                .font(.system(size: 10))
                .foregroundStyle(DesignTokens.Colors.textTertiary)
        }
        .padding(.horizontal, DesignTokens.Spacing.sm)
        .frame(height: 30)
        .background(rowBackground(isSelected: false, isHovered: isHovered))
        .contentShape(Rectangle())
        .onHover { hoveredID = $0 ? hoverID : (hoveredID == hoverID ? nil : hoveredID) }
        .onTapGesture {
            withAnimation(.easeInOut(duration: 0.15)) {
                settings.setAutoEQPresetFolderExpanded(id: folder.id, !folder.isExpanded)
            }
        }
        .accessibilityAddTraits(.isButton)
        .accessibilityLabel("\(folder.name), folder, \(count == 1 ? "1 preset" : "\(count) presets")")
        .accessibilityValue(folder.isExpanded ? "Open" : "Closed")
        .contextMenu {
            Button("Rename...") { askFolderName(.rename(folderID: folder.id)) }
            Button("Delete Folder") { settings.deleteAutoEQPresetFolder(id: folder.id) }
                .help("Its presets are kept, out of any folder")
        }
    }

    /// For a preset's right-click menu: the folders it can be moved to, and the one it is in.
    private func folderMenu(for entry: AutoEQCatalogEntry) -> EQManagerPresetMenu.FolderMenu? {
        guard allowsCreation, profileManager.profile(for: entry.id)?.source.isLocal == true else { return nil }
        return EQManagerPresetMenu.FolderMenu(
            folders: settings.autoEQPresetFolders.map { (id: $0.id, name: $0.name) },
            currentFolderID: settings.autoEQPresetFolderID(containing: entry.id),
            onMove: { folderID in settings.moveAutoEQProfile(id: entry.id, toFolder: folderID) },
            onNewFolder: { askFolderName(.create(movingProfileID: entry.id)) }
        )
    }

    // MARK: - Delete

    /// Presets and templates of the library; catalog profiles are not stored, so not deletable.
    private func isDeletable(_ entry: AutoEQCatalogEntry) -> Bool {
        onDelete != nil && profileManager.profile(for: entry.id)?.source.isLocal == true
    }

    private func deleteMessage(_ entry: AutoEQCatalogEntry) -> String {
        let devices = settings.deviceUIDs(usingAutoEQProfile: entry.id).count
        var text = "The preset and its version history are deleted. This cannot be undone."
        if devices > 0 {
            text += devices == 1
                ? " 1 device uses it: it will have no AutoEQ preset."
                : " \(devices) devices use it: they will have no AutoEQ preset."
        }
        return text
    }

    // MARK: - Export

    /// Saves the preset as a ParametricEQ.txt or GraphicEQ.txt file, where the user picks.
    /// A catalog profile is fetched first, as choosing it would.
    private func export(_ entry: AutoEQCatalogEntry) {
        guard loadingID == nil else { return }
        errorMessage = nil
        if let profile = profileManager.profile(for: entry.id) {
            save(profile)
            return
        }
        loadingID = entry.id
        Task { @MainActor in
            let profile = await profileManager.resolveProfile(for: entry)
            loadingID = nil
            if let profile {
                save(profile)
            } else {
                errorMessage = "Could not load \(entry.name)"
            }
        }
    }

    private func save(_ profile: AutoEQProfile) {
        let panel = NSSavePanel()
        panel.title = "Export “\(profile.name)”"
        panel.message = "Equalizer APO, AutoEQ and Wavelet read this file, as FineTune does."
        panel.nameFieldStringValue = AutoEQExporter.fileName(for: profile)
        panel.allowedContentTypes = [.plainText]
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try AutoEQExporter.text(for: profile).write(to: url, atomically: true, encoding: .utf8)
        } catch {
            errorMessage = "Could not save \(url.lastPathComponent): \(error.localizedDescription)"
        }
    }

    private func delete(_ entry: AutoEQCatalogEntry) {
        deleteCandidate = nil
        onDelete?(entry.id)
        libraryRevision += 1
        runSearch()
    }

    private var searchField: some View {
        HStack(spacing: DesignTokens.Spacing.sm) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 12))
                .foregroundStyle(DesignTokens.Colors.textTertiary)
            TextField(scope == .library ? "Search my library..." : "Search the AutoEQ catalog...", text: $searchText)
                .textFieldStyle(.plain)
                .font(.system(size: 12))
                .focused($isSearchFocused)
            if !searchText.isEmpty {
                Button("Clear search", systemImage: "xmark.circle.fill") { searchText = "" }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.plain)
                    .font(.system(size: 11))
                    .foregroundStyle(DesignTokens.Colors.textTertiary)
            }
        }
        .padding(.horizontal, DesignTokens.Spacing.sm)
        .frame(height: 28)
        .background(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(DesignTokens.Colors.pickerBackground)
        )
    }

    @ViewBuilder
    private var list: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 2) {
                if debouncedQuery.isEmpty && scope == .catalog {
                    emptyMessage(catalogHint)
                } else if debouncedQuery.isEmpty {
                    let favorites = settings.favoriteAutoEQProfileIDs
                        .compactMap { profileManager.entry(for: $0) }
                        .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
                    let folders = settings.autoEQPresetFolders
                    let filedIDs = Set(folders.flatMap(\.profileIDs))
                    let presets = profileManager.localPresets
                        .filter { !filedIDs.contains($0.id) }
                        .map { libraryEntry($0) }
                    let templates = profileManager.localTemplates
                        .filter { !filedIDs.contains($0.id) }
                        .map { libraryEntry($0) }
                    let shown = shownEntry
                    let base = basePresetID.flatMap { libraryOrCatalogEntry($0) }
                    let hasShortcuts = shown != nil || base != nil

                    // The preset shown first, without a title
                    if let shown {
                        row(shown, hoverKey: "shown", onDeselect: onDeselect)
                    }
                    // The preset compared with, first, so the same one is not picked twice
                    if let base {
                        row(base, hoverKey: "base")
                    }
                    // A favorite is listed twice (in Favorites and in its own section): each row
                    // gets an identity of its own, or the lazy stack leaves a blank row
                    if !favorites.isEmpty {
                        sectionTitle("Favorites", isFirst: !hasShortcuts)
                        ForEach(favorites.map { SectionEntry(section: "favorites", entry: $0) }) { row($0.entry) }
                    }
                    // Folders first, in My Presets: they can hold templates too
                    if !presets.isEmpty || !folders.isEmpty {
                        sectionTitle("My Presets", isFirst: !hasShortcuts && favorites.isEmpty)
                        ForEach(folders) { folder in
                            let folderEntries = entries(of: folder)
                            folderRow(folder, count: folderEntries.count)
                            if folder.isExpanded {
                                ForEach(folderEntries.map { SectionEntry(section: "folder-\(folder.id)", entry: $0) }) {
                                    row($0.entry)
                                        .padding(.leading, DesignTokens.Spacing.lg)
                                }
                            }
                        }
                        ForEach(presets.map { SectionEntry(section: "presets", entry: $0) }) { row($0.entry) }
                    }
                    if !templates.isEmpty {
                        sectionTitle("Templates", isFirst: !hasShortcuts && favorites.isEmpty && presets.isEmpty && folders.isEmpty)
                        ForEach(templates.map { SectionEntry(section: "templates", entry: $0) }) { row($0.entry) }
                    }
                    if favorites.isEmpty && presets.isEmpty && templates.isEmpty && folders.isEmpty {
                        emptyMessage("No presets yet. Create one, import a file, or download one from the AutoEQ catalog.")
                    }
                } else if searchResult.entries.isEmpty {
                    emptyMessage("No presets found")
                } else {
                    ForEach(searchResult.entries) { row($0) }
                    if searchResult.totalCount > searchResult.entries.count {
                        Text("Showing \(searchResult.entries.count) of \(searchResult.totalCount) results")
                            .font(.system(size: 10))
                            .foregroundStyle(DesignTokens.Colors.textTertiary)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, DesignTokens.Spacing.xs)
                    }
                }
            }
            .padding(DesignTokens.Spacing.sm)
        }
        .frame(maxHeight: .infinity)
    }

    /// The preset shown, listed before Favorites.
    private var shownEntry: AutoEQCatalogEntry? {
        guard onDeselect != nil, let id = selectedPresetID else { return nil }
        return libraryOrCatalogEntry(id)
    }

    private func libraryOrCatalogEntry(_ id: String) -> AutoEQCatalogEntry? {
        profileManager.entry(for: id) ?? profileManager.profile(for: id).map { libraryEntry($0) }
    }

    private func libraryEntry(_ profile: AutoEQProfile) -> AutoEQCatalogEntry {
        AutoEQCatalogEntry(id: profile.id, name: profile.name, measuredBy: profileManager.libraryLabel(of: profile), relativePath: "")
    }

    private var catalogHint: String {
        let count = profileManager.catalogEntries.count
        switch profileManager.catalogState {
        case .loading where count == 0:
            return "Loading the AutoEQ catalog..."
        default:
            return count > 0
                ? "Type to search \(count) headphones in the AutoEQ catalog"
                : "The AutoEQ catalog is not available right now"
        }
    }

    private func emptyMessage(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 11))
            .foregroundStyle(DesignTokens.Colors.textTertiary)
            .multilineTextAlignment(.center)
            .frame(maxWidth: .infinity)
            .padding(.vertical, DesignTokens.Spacing.lg)
    }

    private func runSearch() {
        searchResult = profileManager.search(query: debouncedQuery, limit: 100, scope: scope)
    }

    /// A row of one section of the library list.
    private struct SectionEntry: Identifiable {
        let section: String
        let entry: AutoEQCatalogEntry
        var id: String { "\(section)/\(entry.id)" }
    }

    /// A section header; the ones after the first get more room above them.
    private func sectionTitle(_ title: String, isFirst: Bool) -> some View {
        Text(title.uppercased())
            .font(.system(size: 9, weight: .bold))
            .tracking(1.0)
            .foregroundStyle(DesignTokens.Colors.textTertiary)
            .padding(.horizontal, DesignTokens.Spacing.sm)
            .padding(.top, isFirst ? DesignTokens.Spacing.sm : DesignTokens.Spacing.xl)
            .padding(.bottom, DesignTokens.Spacing.xxs)
    }

    /// A preset; `hoverKey` sets a shortcut row apart from the same preset in its section.
    /// `onDeselect` adds a cross on hover to the preset shown.
    private func row(
        _ entry: AutoEQCatalogEntry,
        hoverKey: String? = nil,
        onDeselect: (() -> Void)? = nil
    ) -> some View {
        let isSelected = entry.id == selectedPresetID
        let isBase = entry.id == basePresetID
        let hoverID = hoverKey.map { "\($0)/\(entry.id)" } ?? entry.id
        let isHovered = hoveredID == hoverID && !isBase
        let isFavorite = settings.isAutoEQFavorite(id: entry.id)
        let _ = libraryRevision
        let isCatalogEntry = profileManager.profile(for: entry.id)?.source.isLocal != true
            && profileManager.catalogEntry(for: entry.id) != nil

        return HStack(spacing: DesignTokens.Spacing.sm) {
            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 5) {
                    Text(entry.name)
                        .font(.system(size: 12, weight: isSelected ? .semibold : .regular))
                        .foregroundStyle(DesignTokens.Colors.textPrimary)
                        .lineLimit(1)
                    if settings.isAutoEQProfileUnopened(id: entry.id) {
                        Circle()
                            .fill(Color.accentColor)
                            .frame(width: 6, height: 6)
                            .help("Added, not opened yet")
                            .accessibilityLabel("Not opened yet")
                    }
                }
                if !entry.measuredBy.isEmpty {
                    Text(entry.measuredBy)
                        .font(.system(size: 10))
                        .foregroundStyle(DesignTokens.Colors.textTertiary)
                        .lineLimit(1)
                }
            }
            Spacer()
            if isBase {
                Text("Shown")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(DesignTokens.Colors.textTertiary)
            }
            if loadingID == entry.id {
                ProgressView().controlSize(.mini)
            }
            if scope == .catalog && isCatalogEntry {
                downloadControl(for: entry)
            }
            if isSelected, let onDeselect, isHovered {
                Button("Show No Preset", systemImage: "xmark.circle.fill", action: onDeselect)
                    .labelStyle(.iconOnly)
                    .buttonStyle(.plain)
                    .font(.system(size: 13))
                    .foregroundStyle(DesignTokens.Colors.textSecondary)
                    .frame(width: 22, height: 22)
                    .contentShape(Rectangle())
                    .help("Show no preset, without choosing another one")
            } else if isSelected {
                Image(systemName: "checkmark")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(Color.accentColor)
                    .frame(width: onDeselect == nil ? nil : 22)
            }
            Button {
                if isFavorite {
                    settings.unfavoriteAutoEQProfile(id: entry.id)
                } else {
                    settings.favoriteAutoEQProfile(id: entry.id)
                }
            } label: {
                Image(systemName: isFavorite ? "star.fill" : "star")
                    .font(.system(size: 11))
                    .foregroundStyle(isFavorite ? DesignTokens.Colors.interactiveActive : DesignTokens.Colors.interactiveDefault)
                    .frame(width: 22, height: 22)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .opacity(isFavorite || isHovered ? 1 : 0)
            .accessibilityLabel(isFavorite ? "Remove from favorites" : "Add to favorites")
        }
        .padding(.horizontal, DesignTokens.Spacing.sm)
        .frame(height: 34)
        .background(rowBackground(isSelected: isSelected, isHovered: isHovered))
        .opacity(isBase ? 0.5 : 1)
        .contentShape(Rectangle())
        .onHover { hoveredID = $0 ? hoverID : (hoveredID == hoverID ? nil : hoveredID) }
        .onTapGesture { if !isBase { choose(entry) } }
        .help(isBase ? "The preset shown: choose another one to compare it with" : "")
        .accessibilityAddTraits(isSelected ? AccessibilityTraits([.isButton, .isSelected]) : .isButton)
        .overlay {
            EQManagerPresetMenu(
                title: entry.name,
                onExport: { export(entry) },
                onDelete: isDeletable(entry) ? { deleteCandidate = entry } : nil,
                folderMenu: folderMenu(for: entry)
            )
        }
    }

    /// The preset shown keeps a tint, so it stands out without hovering.
    private func rowBackground(isSelected: Bool, isHovered: Bool) -> some View {
        RoundedRectangle(cornerRadius: 6, style: .continuous)
            .fill(Color.accentColor.opacity(isHovered ? 0.18 : isSelected ? 0.10 : 0))
    }

    @ViewBuilder
    private func downloadControl(for entry: AutoEQCatalogEntry) -> some View {
        if profileManager.libraryCopy(of: entry) != nil {
            Text("In My Library")
                .font(.system(size: 10))
                .foregroundStyle(DesignTokens.Colors.textTertiary)
        } else if downloadingID == entry.id {
            ProgressView().controlSize(.mini)
        } else {
            Button {
                download(entry)
            } label: {
                Image(systemName: "arrow.down.circle")
                    .font(.system(size: 12))
                    .foregroundStyle(DesignTokens.Colors.interactiveDefault)
                    .frame(width: 22, height: 22)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Download to My Library, as a template")
            .accessibilityLabel("Download \(entry.name) to My Library")
        }
    }

    // MARK: - Create

    private var createView: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.lg) {
            header("New Preset")

            VStack(alignment: .leading, spacing: DesignTokens.Spacing.lg) {
                field("Name") {
                    TextField("My headphones", text: $newName)
                        .textFieldStyle(.roundedBorder)
                }
                field("Type") {
                    Picker("Type", selection: $newKind) {
                        ForEach(AutoEQPresetKind.allCases) { Text($0.displayName).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                }
                field("Correction") {
                    Picker("Correction", selection: $newEngine) {
                        ForEach(AutoEQCorrectionEngine.available(for: newKind)) { Text($0.displayName).tag($0) }
                    }
                    .pickerStyle(.menu)
                    .labelsHidden()
                    .fixedSize()
                    .onChange(of: newKind) { _, kind in
                        if !AutoEQCorrectionEngine.available(for: kind).contains(newEngine) {
                            newEngine = .minimumPhaseFIR
                        }
                    }
                }
                Text(newEngine.summary)
                    .font(.system(size: 11))
                    .foregroundStyle(DesignTokens.Colors.textTertiary)
                    .fixedSize(horizontal: false, vertical: true)
                Text("The preset starts empty. Band editing comes in a later version.")
                    .font(.system(size: 11))
                    .foregroundStyle(DesignTokens.Colors.textTertiary)
            }
            .padding(.horizontal, DesignTokens.Spacing.lg)

            if let errorMessage {
                Text(errorMessage)
                    .font(.system(size: 11))
                    .foregroundStyle(.red.opacity(0.9))
                    .padding(.horizontal, DesignTokens.Spacing.lg)
            }

            Spacer()
            Divider()

            HStack {
                Button("Back") {
                    errorMessage = nil
                    mode = .choose
                }
                .keyboardShortcut(.cancelAction)
                Spacer()
                Button("Create", action: create)
                    .keyboardShortcut(.defaultAction)
                    .disabled(trimmedName.isEmpty)
            }
            .padding(DesignTokens.Spacing.md)
        }
    }

    private var trimmedName: String {
        newName.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func field<Content: View>(_ label: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.xs) {
            Text(label)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(DesignTokens.Colors.textSecondary)
            content()
        }
    }

    private func header(_ title: String) -> some View {
        Text(title)
            .font(.system(size: 13, weight: .semibold))
            .foregroundStyle(DesignTokens.Colors.textPrimary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, DesignTokens.Spacing.lg)
            .padding(.top, DesignTokens.Spacing.lg)
            .padding(.bottom, DesignTokens.Spacing.sm)
    }

    // MARK: - Actions

    private func choose(_ entry: AutoEQCatalogEntry) {
        guard loadingID == nil else { return }
        errorMessage = nil
        if let profile = profileManager.profile(for: entry.id) {
            onChoose(profile)
            return
        }
        loadingID = entry.id
        Task { @MainActor in
            if let profile = await profileManager.resolveProfile(for: entry) {
                onChoose(profile)
            } else {
                errorMessage = "Could not load \(entry.name)"
            }
            loadingID = nil
        }
    }

    private func download(_ entry: AutoEQCatalogEntry) {
        guard downloadingID == nil else { return }
        errorMessage = nil
        downloadingID = entry.id
        // Already in the library: downloading it again changes nothing, and adds no dot
        let isNew = profileManager.libraryCopy(of: entry) == nil
        Task { @MainActor in
            if let copy = await profileManager.downloadToLibrary(entry) {
                if isNew { settings.markAutoEQProfileUnopened(id: copy.id) }
            } else {
                errorMessage = "Could not download \(entry.name)"
            }
            downloadingID = nil
            libraryRevision += 1
        }
    }

    private func create() {
        guard !trimmedName.isEmpty else { return }
        if let profile = profileManager.createPreset(name: trimmedName, kind: newKind, engine: newEngine) {
            onChoose(profile)
        } else {
            errorMessage = "Could not save the preset"
        }
    }

    /// Reads the file first: a filter list then asks for its base rate, a graphic curve (in Hz)
    /// is imported at once and shows up in the list, marked as not opened yet. Importing opens
    /// nothing: the preset shown stays shown.
    private func importFile(_ url: URL) {
        errorMessage = nil
        let didAccess = url.startAccessingSecurityScopedResource()
        defer { if didAccess { url.stopAccessingSecurityScopedResource() } }
        let name = url.deletingPathExtension().lastPathComponent
        guard let data = try? Data(contentsOf: url), let text = AutoEQParser.decodeText(data),
              let parsed = AutoEQParser.parse(text: text, name: name, source: .imported) else {
            errorMessage = "Could not read \(url.lastPathComponent). Check the file format."
            return
        }
        if parsed.kind == .parametric, let onImportFilterList {
            onImportFilterList(EQManagerImportRequest(url: url, name: name, bandCount: parsed.filters.count, preampDB: parsed.preampDB))
            return
        }
        if let profile = profileManager.importProfile(from: url, name: name, baseRate: AutoEQBaseRate.lastImportRate) {
            settings.markAutoEQProfileUnopened(id: profile.id)
            libraryRevision += 1
            runSearch()
        } else {
            errorMessage = "Could not read \(url.lastPathComponent). Check the file format."
        }
    }
}

// MARK: - Import Sheet

/// A filter list (ParametricEQ.txt) picked to import, read once to show what it holds.
struct EQManagerImportRequest: Identifiable {
    let id = UUID()
    let url: URL
    let name: String
    let bandCount: Int
    let preampDB: Float
}

/// Asks for the sample rate the filters of an imported filter list were designed for: the file
/// does not say it. A sheet of its own, so the question is not missed.
struct EQManagerImportSheet: View {
    let request: EQManagerImportRequest
    let onImport: (_ baseRate: Double) -> Void
    let onCancel: () -> Void

    @State private var baseRate = AutoEQBaseRate.lastImportRate

    var body: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.md) {
            Text("Import “\(request.name)”")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(DesignTokens.Colors.textPrimary)
                .lineLimit(2)

            Text(summary)
                .font(.system(size: 11))
                .foregroundStyle(DesignTokens.Colors.textSecondary)

            VStack(alignment: .leading, spacing: DesignTokens.Spacing.xs) {
                Text("Filters designed for")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(DesignTokens.Colors.textSecondary)
                Picker("Filters designed for", selection: $baseRate) {
                    ForEach(AutoEQBaseRate.choices, id: \.self) { Text(AutoEQBaseRate.label($0)).tag($0) }
                }
                .pickerStyle(.menu)
                .labelsHidden()
                .fixedSize()
            }

            Text("A filter list is made for one sample rate, which the file does not say. AutoEQ's own profiles are made for 44.1 kHz; other tools often use 48 kHz. If unsure, keep 44.1 kHz: it can be changed later in the preset's Base rate.")
                .font(.system(size: 11))
                .foregroundStyle(DesignTokens.Colors.textTertiary)
                .fixedSize(horizontal: false, vertical: true)

            Spacer(minLength: 0)

            HStack {
                Spacer()
                Button("Cancel", action: onCancel)
                    .keyboardShortcut(.cancelAction)
                Button("Import") { onImport(baseRate) }
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(DesignTokens.Spacing.lg)
        .frame(width: 400, height: 250)
    }

    private var summary: String {
        let bands = request.bandCount == 1 ? "1 band" : "\(request.bandCount) bands"
        return "Filter list: \(bands), preamp \(String(format: "%+.1f", request.preampDB)) dB"
    }
}

// MARK: - Delete Menu

/// The right-click menu of a preset row, drawn by AppKit: SwiftUI's contextMenu does not show
/// a red item. Headed with the preset's name, so a misclick shows which one it is about, then
/// Export..., the folder items for the presets and templates of the library, then Delete... in
/// red for them.
struct EQManagerPresetMenu: NSViewRepresentable {
    /// Moving a preset between folders
    struct FolderMenu {
        /// ID and name of each folder, in the list's order
        let folders: [(id: String, name: String)]
        let currentFolderID: String?
        /// Nil takes the preset out of its folder
        let onMove: (_ folderID: String?) -> Void
        /// Asks for a name, then puts the preset in the new folder
        let onNewFolder: () -> Void
    }

    let title: String
    let onExport: () -> Void
    /// Nil for a preset that can't be deleted: the menu has no Delete then
    let onDelete: (() -> Void)?
    /// Nil for a preset that can't be put in a folder (a catalog profile)
    var folderMenu: FolderMenu? = nil

    func makeNSView(context: Context) -> RightClickView { RightClickView() }

    func updateNSView(_ view: RightClickView, context: Context) {
        view.title = title
        view.onExport = onExport
        view.onDelete = onDelete
        view.folderMenu = folderMenu
    }

    final class RightClickView: NSView {
        var title = ""
        var onExport: () -> Void = {}
        var onDelete: (() -> Void)?
        var folderMenu: FolderMenu?

        /// Takes right clicks (and control-clicks) only: the row under it keeps its hover,
        /// clicks and buttons.
        override func hitTest(_ point: NSPoint) -> NSView? {
            guard let event = NSApp.currentEvent else { return nil }
            let isMenuClick = event.type == .rightMouseDown
                || (event.type == .leftMouseDown && event.modifierFlags.contains(.control))
            return isMenuClick ? super.hitTest(point) : nil
        }

        override func menu(for event: NSEvent) -> NSMenu? {
            let menu = NSMenu()
            menu.autoenablesItems = false
            menu.addItem(.sectionHeader(title: title))

            let export = NSMenuItem(title: "Export...", action: #selector(exportChosen), keyEquivalent: "")
            export.target = self
            menu.addItem(export)

            if let folderMenu {
                menu.addItem(.separator())
                let moveItem = NSMenuItem(title: "Move to Folder", action: nil, keyEquivalent: "")
                let submenu = NSMenu()
                submenu.autoenablesItems = false
                for folder in folderMenu.folders {
                    let item = NSMenuItem(title: folder.name, action: #selector(folderChosen(_:)), keyEquivalent: "")
                    item.target = self
                    item.representedObject = folder.id
                    // The folder it is in is checked, and choosing it again does nothing
                    item.state = folder.id == folderMenu.currentFolderID ? .on : .off
                    item.isEnabled = folder.id != folderMenu.currentFolderID
                    submenu.addItem(item)
                }
                if !folderMenu.folders.isEmpty { submenu.addItem(.separator()) }
                let newFolder = NSMenuItem(title: "New Folder...", action: #selector(newFolderChosen), keyEquivalent: "")
                newFolder.target = self
                submenu.addItem(newFolder)
                moveItem.submenu = submenu
                menu.addItem(moveItem)

                if folderMenu.currentFolderID != nil {
                    let remove = NSMenuItem(title: "Remove from Folder", action: #selector(removeFromFolderChosen), keyEquivalent: "")
                    remove.target = self
                    menu.addItem(remove)
                }
            }

            if onDelete != nil {
                if folderMenu != nil { menu.addItem(.separator()) }
                let label = "Delete..."
                let item = NSMenuItem(title: label, action: #selector(deleteChosen), keyEquivalent: "")
                item.target = self
                item.attributedTitle = NSAttributedString(string: label, attributes: [
                    .foregroundColor: NSColor.systemRed,
                    .font: NSFont.menuFont(ofSize: 0),
                ])
                menu.addItem(item)
            }
            return menu
        }

        @objc private func exportChosen() { onExport() }
        @objc private func folderChosen(_ sender: NSMenuItem) {
            guard let id = sender.representedObject as? String else { return }
            folderMenu?.onMove(id)
        }
        @objc private func newFolderChosen() { folderMenu?.onNewFolder() }
        @objc private func removeFromFolderChosen() { folderMenu?.onMove(nil) }
        @objc private func deleteChosen() { onDelete?() }
    }
}
