// FineTune/Views/EQManager/EQManagerPresetChooser.swift
import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// Sheet of the EQ Manager window: pick the preset to view, create an empty one, import a
/// ParametricEQ.txt or GraphicEQ.txt file (AutoEQ, Wavelet, Equalizer APO), or search the
/// AutoEQ catalog in a sheet of its own.
///
/// The library is sorted in folders, picked in a sidebar on the left: Favorites, Default, which
/// holds every preset not put in another folder, then the user's folders. The sidebar can be
/// kept open, or shown while the pointer is on its button, to pick a folder in one click. Each
/// folder lists its presets and templates (imported files and downloaded catalog profiles,
/// whose changes are saved as new presets), by name or in the orders picked in the top bar.
/// A search looks through every folder.
@MainActor
struct EQManagerPresetChooser: View {
    @Bindable var settings: SettingsManager
    let profileManager: AutoEQProfileManager
    let selectedPresetID: String?
    /// While choosing a preset to compare with or to take the bands of: the preset shown.
    /// Listed first and marked, it cannot be chosen.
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
    /// Bumped after a download or an import so rows re-read the library.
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
    @State private var isCatalogPresented = false

    /// The name asked for a new folder or a renamed one
    @State private var folderPrompt: FolderPrompt?
    @State private var folderName = ""

    /// The sidebar stays open; otherwise it shows while the pointer is on its button or on it
    @AppStorage("EQManagerFolderSidebarPinned") private var isSidebarPinned = true
    /// The folder listed: see `LibraryFolder`
    @AppStorage("EQManagerSelectedFolder") private var selectedFolderKey = LibraryFolder.defaultFolder.key
    /// The order of the list, then the order of the presets it leaves equal
    @AppStorage("EQManagerSortPrimary") private var primarySort = AutoEQPresetSortKey.name
    @AppStorage("EQManagerSortSecondary") private var secondarySort = AutoEQPresetSortKey.name
    @State private var isSidebarPeeking = false
    @State private var isPointerOnSidebarButton = false
    /// Set when the sidebar closes under the pointer, so it does not open again on hover until
    /// the pointer has left the button
    @State private var ignoresSidebarButtonHover = false
    @State private var isPointerOnSidebar = false
    /// The list is scrolled down, so its title casts a shadow over it
    @State private var isListScrolled = false
    /// The folder a dragged preset is over
    @State private var dropTargetKey: String?

    @State private var newName = ""
    @State private var newKind: AutoEQPresetKind = .parametric
    @State private var newEngine: AutoEQCorrectionEngine = .minimumPhaseFIR
    @FocusState private var isSearchFocused: Bool

    /// Wide enough for most headphone names in full beside the open sidebar. The sheet keeps
    /// its width: closing the sidebar gives its room to the list.
    private static let width: CGFloat = 790
    private static let sidebarWidth: CGFloat = 190
    private static let height: CGFloat = 520

    var body: some View {
        VStack(spacing: 0) {
            switch mode {
            case .choose: chooseView
            case .create: createView
            }
        }
        .frame(width: Self.width, height: Self.height)
        .fileImporter(isPresented: $isImporterPresented, allowedContentTypes: [.plainText]) { result in
            if case .success(let url) = result { importFile(url) }
        }
    }

    // MARK: - Folders

    /// An entry of the sidebar.
    enum LibraryFolder: Equatable {
        case favorites
        /// Every preset not put in another folder
        case defaultFolder
        case folder(id: String)

        var key: String {
            switch self {
            case .favorites: "favorites"
            case .defaultFolder: "default"
            case .folder(let id): "folder/\(id)"
            }
        }

        init(key: String) {
            switch key {
            case "favorites": self = .favorites
            case let key where key.hasPrefix("folder/"): self = .folder(id: String(key.dropFirst("folder/".count)))
            default: self = .defaultFolder
            }
        }

        /// The user's folder a new preset goes in, when it is the one listed
        var userFolderID: String? {
            if case .folder(let id) = self { return id }
            return nil
        }
    }

    /// The folder listed, Default if the one saved was deleted.
    private var selectedFolder: LibraryFolder {
        let folder = LibraryFolder(key: selectedFolderKey)
        if case .folder(let id) = folder, !settings.autoEQPresetFolders.contains(where: { $0.id == id }) {
            return .defaultFolder
        }
        return folder
    }

    private func select(_ folder: LibraryFolder) {
        selectedFolderKey = folder.key
        searchText = ""
        isSidebarPeeking = false
    }

    // MARK: - Choose

    private var chooseView: some View {
        VStack(spacing: 0) {
            // The sidebar runs from the top of the window, so the title bar is beside it
            HStack(spacing: 0) {
                if isSidebarPinned {
                    sidebar
                        .transition(.move(edge: .leading))
                }
                VStack(spacing: 0) {
                    titleBar
                    searchField
                        .padding(.horizontal, DesignTokens.Spacing.lg)
                        .padding(.bottom, DesignTokens.Spacing.sm)
                    Divider()
                    listTitle
                    list
                    if let errorMessage {
                        Text(errorMessage)
                            .font(.system(size: 11))
                            .foregroundStyle(.red.opacity(0.9))
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, DesignTokens.Spacing.lg)
                            .padding(.top, DesignTokens.Spacing.xs)
                    }
                }
            }
            .overlay(alignment: .topLeading) {
                // The same sidebar, over the list without moving it, while the pointer is on
                // the sidebar button or on the sidebar itself
                if !isSidebarPinned && isSidebarPeeking {
                    sidebar
                        .shadow(color: .black.opacity(0.15), radius: 6, x: 2)
                        .onHover { isOn in
                            isPointerOnSidebar = isOn
                            if !isOn { hidePeekSoon() }
                        }
                        .transition(.move(edge: .leading))
                }
            }
            .clipped()

            Divider()

            HStack(spacing: DesignTokens.Spacing.sm) {
                Button("Search AutoEQ Catalog...") { isCatalogPresented = true }
                    .help("Thousands of headphones measured by the AutoEQ project")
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
        .sheet(isPresented: $isCatalogPresented) {
            EQManagerCatalogSearch(
                settings: settings,
                profileManager: profileManager,
                targetFolderID: selectedFolder.userFolderID,
                onChoose: { entry in
                    isCatalogPresented = false
                    choose(entry)
                },
                onExport: { entry in export(entry) },
                onClose: {
                    isCatalogPresented = false
                    libraryRevision += 1
                }
            )
        }
    }

    /// The sidebar button and the open folder while the sidebar is closed. The open sidebar has
    /// the button at the same place.
    private var titleBar: some View {
        HStack(spacing: DesignTokens.Spacing.sm) {
            if !isSidebarPinned {
                sidebarButton(inTitleBar: true)
            }
            if !isSidebarPinned {
                // The open folder, after a folder icon so it reads as one
                HStack(spacing: 4) {
                    Image(systemName: "folder")
                        .font(.system(size: 11))
                    Text(displayName(of: selectedFolder))
                        .font(.system(size: 12))
                        .lineLimit(1)
                }
                .foregroundStyle(DesignTokens.Colors.textSecondary)
                .accessibilityElement(children: .combine)
            }
            Spacer()
            sortMenu
        }
        // As tall as the sidebar button, even with nothing in the bar
        .frame(minHeight: 22)
        .modifier(TopRowPadding())
    }

    // MARK: - Sort

    /// The orders picked, as in the Finder: one, then a second for the presets the first leaves
    /// equal. Name orders the rest.
    private var sortKeys: [AutoEQPresetSortKey] {
        primarySort == .name ? [.name] : [primarySort, effectiveSecondarySort]
    }

    /// Then By, or Name when the one kept can no longer follow Sort By.
    private var effectiveSecondarySort: AutoEQPresetSortKey {
        secondarySort.canFollow(primarySort) ? secondarySort : .name
    }

    /// Sort By, which moves Then By as the Finder's columns do when another order is picked.
    private var primarySortSelection: Binding<AutoEQPresetSortKey> {
        Binding {
            primarySort
        } set: { key in
            let orders = AutoEQPresetSort.picking(key, primary: primarySort, secondary: effectiveSecondarySort)
            primarySort = orders.primary
            secondarySort = orders.secondary
        }
    }

    /// Picks the orders of the list.
    private var sortMenu: some View {
        Menu {
            Section("Sort By") {
                Picker("Sort By", selection: primarySortSelection) {
                    ForEach(AutoEQPresetSortKey.allCases) { key in
                        Text(key.title).tag(key)
                    }
                }
                .pickerStyle(.inline)
                .labelsHidden()
            }
            Section("Then By") {
                Picker("Then By", selection: Binding { effectiveSecondarySort } set: { secondarySort = $0 }) {
                    ForEach(AutoEQPresetSortKey.allCases.filter { $0.canFollow(primarySort) }) { key in
                        Text(key.title).tag(key)
                    }
                }
                .pickerStyle(.inline)
                .labelsHidden()
            }
        } label: {
            Image(systemName: "arrow.up.arrow.down")
                .font(.system(size: 12))
                .foregroundStyle(primarySort == .name ? DesignTokens.Colors.textSecondary : Color.accentColor)
                .frame(width: 26, height: 22)
                .contentShape(Rectangle())
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("Sort by \(sortKeys.map { $0.title.lowercased() }.joined(separator: ", then "))")
        .accessibilityLabel("Sort")
    }

    /// `entries` in the orders picked. A search's results stay by relevance where the orders
    /// leave them equal, rather than by name.
    private func sorted(_ entries: [AutoEQCatalogEntry], isSearch: Bool = false) -> [AutoEQCatalogEntry] {
        AutoEQPresetSort.sorted(entries, by: sortKeys, nameBreaksTies: !isSearch) { entry in
            AutoEQPresetSort.Attributes(
                name: entry.name,
                isFavorite: settings.isAutoEQFavorite(id: entry.id),
                // A catalog preset not downloaded yet is a template
                isTemplate: profileManager.profile(for: entry.id)?.isTemplate ?? true,
                dates: settings.autoEQProfileDates(id: entry.id)
            )
        }
    }

    /// What picking a preset does, above the list, with the New Preset and Import buttons at its
    /// end. It stays put while the list scrolls under it, and casts a shadow once the list is
    /// scrolled.
    private var listTitle: some View {
        HStack(spacing: DesignTokens.Spacing.xs) {
            Text(title)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(DesignTokens.Colors.textPrimary)
            Spacer()
            if allowsCreation {
                Button("New Preset...", systemImage: "plus") {
                    newName = ""
                    mode = .create
                }
                Button("Import File...", systemImage: "square.and.arrow.up") { isImporterPresented = true }
                    .help("A ParametricEQ.txt or GraphicEQ.txt file from AutoEQ, Wavelet or Equalizer APO")
            }
        }
        .labelStyle(.titleAndIcon)
        .controlSize(.small)
        .frame(minHeight: 22)
        .padding(.horizontal, DesignTokens.Spacing.lg)
        .padding(.top, DesignTokens.Spacing.sm)
        .padding(.bottom, DesignTokens.Spacing.xs)
        .background(Color(nsColor: .windowBackgroundColor))
        .overlay(alignment: .bottom) {
            LinearGradient(
                colors: [.black.opacity(0.12), .black.opacity(0)],
                startPoint: .top,
                endPoint: .bottom
            )
            .frame(height: 5)
            .offset(y: 5)
            .opacity(isListScrolled ? 1 : 0)
            .animation(.easeOut(duration: 0.15), value: isListScrolled)
            .allowsHitTesting(false)
        }
        // Above the list, so the shadow is drawn over it
        .zIndex(1)
    }

    /// The same padding for the title bar and the sidebar's top row, so the sidebar button does
    /// not move when the sidebar opens.
    private struct TopRowPadding: ViewModifier {
        func body(content: Content) -> some View {
            content
                .padding(.horizontal, DesignTokens.Spacing.md)
                .padding(.top, DesignTokens.Spacing.md)
                .padding(.bottom, DesignTokens.Spacing.sm)
        }
    }

    /// Click opens or closes the sidebar; hover shows it over the list.
    private func sidebarButton(inTitleBar: Bool) -> some View {
        Button {
            if isSidebarPeeking && !isSidebarPinned {
                // The hovered sidebar is already in place: it stays put, and the list makes
                // room for it
                var transaction = Transaction()
                transaction.disablesAnimations = true
                withTransaction(transaction) {
                    isSidebarPinned = true
                    isSidebarPeeking = false
                }
            } else {
                if isSidebarPinned { ignoresSidebarButtonHover = true }
                withAnimation(.easeInOut(duration: 0.2)) {
                    isSidebarPinned.toggle()
                    isSidebarPeeking = false
                }
            }
        } label: {
            Image(systemName: "sidebar.left")
                .font(.system(size: 13))
                .foregroundStyle(DesignTokens.Colors.textSecondary)
                .frame(width: 26, height: 22)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(isSidebarPinned ? "Hide the folders" : "Keep the folders open")
        .accessibilityLabel(isSidebarPinned ? "Hide folders" : "Show folders")
        .onContinuousHover { phase in
            switch phase {
            case .active:
                isPointerOnSidebarButton = true
                if !isSidebarPinned && !isSidebarPeeking && !ignoresSidebarButtonHover {
                    withAnimation(.easeOut(duration: 0.15)) { isSidebarPeeking = true }
                }
            case .ended:
                isPointerOnSidebarButton = false
                // Only the title bar's button: the sidebar's own goes away as the sidebar closes
                if inTitleBar { ignoresSidebarButtonHover = false }
                hidePeekSoon()
            }
        }
    }

    /// Lets the pointer go from the button to the sidebar without it closing in between.
    private func hidePeekSoon() {
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(250))
            guard !isPointerOnSidebarButton && !isPointerOnSidebar else { return }
            withAnimation(.easeIn(duration: 0.15)) { isSidebarPeeking = false }
        }
    }

    // MARK: - Sidebar

    private var sidebar: some View {
        let folders = settings.autoEQPresetFolders
        let hasFavorites = !settings.favoriteAutoEQProfileIDs.isEmpty
        return VStack(spacing: 0) {
            HStack(spacing: 0) {
                sidebarButton(inTitleBar: false)
                Spacer()
            }
            .modifier(TopRowPadding())

            HStack {
                Text("FOLDERS")
                    .font(.system(size: 9, weight: .bold))
                    .tracking(1.0)
                    .foregroundStyle(DesignTokens.Colors.textTertiary)
                Spacer()
                Button {
                    askFolderName(.create(movingProfileID: nil))
                } label: {
                    Image(systemName: "folder.badge.plus")
                        .font(.system(size: 13))
                        .foregroundStyle(DesignTokens.Colors.textSecondary)
                        .frame(width: 26, height: 22)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("New Folder")
                .accessibilityLabel("New Folder")
            }
            .padding(.leading, DesignTokens.Spacing.md)
            .padding(.trailing, DesignTokens.Spacing.xs)
            .padding(.vertical, DesignTokens.Spacing.xs)

            ScrollView {
                VStack(spacing: 2) {
                    if hasFavorites {
                        sidebarRow(.favorites)
                    }
                    sidebarRow(.defaultFolder)
                    ForEach(folders) { folder in
                        sidebarRow(.folder(id: folder.id))
                    }
                }
                .padding(.horizontal, DesignTokens.Spacing.xs)
                .padding(.bottom, DesignTokens.Spacing.sm)
                .frame(maxWidth: .infinity, alignment: .top)
            }
            // A right click in the empty space below the folders
            .contextMenu {
                Button("New Folder...") { askFolderName(.create(movingProfileID: nil)) }
            }
        }
        .frame(width: Self.sidebarWidth)
        .frame(maxHeight: .infinity, alignment: .top)
        // Opaque, so the sidebar looks the same over the list as beside it
        .background(Color(nsColor: .windowBackgroundColor))
        // A Divider is horizontal outside a stack, so draw the vertical line
        .overlay(alignment: .trailing) {
            Rectangle()
                .fill(Color(nsColor: .separatorColor))
                .frame(width: 1)
        }
    }

    private func displayName(of folder: LibraryFolder) -> String {
        switch folder {
        case .favorites: "Favorites"
        case .defaultFolder: "Default"
        case .folder(let id): settings.autoEQPresetFolders.first { $0.id == id }?.name ?? "Default"
        }
    }

    private func folderIcon(of folder: LibraryFolder, isSelected: Bool) -> String {
        switch folder {
        case .favorites: "star"
        case .defaultFolder: "tray"
        case .folder: isSelected ? "folder.fill" : "folder"
        }
    }

    /// The library profiles a folder lists.
    private func profiles(in folder: LibraryFolder) -> [AutoEQProfile] {
        let _ = libraryRevision
        switch folder {
        case .favorites:
            return []
        case .defaultFolder:
            let filed = Set(settings.autoEQPresetFolders.flatMap(\.profileIDs))
            return profileManager.localProfiles.filter { !filed.contains($0.id) }
        case .folder(let id):
            let ids = Set(settings.autoEQPresetFolders.first { $0.id == id }?.profileIDs ?? [])
            return profileManager.localProfiles.filter { ids.contains($0.id) }
        }
    }

    /// The favorites, also catalog profiles not downloaded, sorted by name.
    private var favoriteEntries: [AutoEQCatalogEntry] {
        settings.favoriteAutoEQProfileIDs
            .compactMap { libraryOrCatalogEntry($0) }
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    private func count(of folder: LibraryFolder) -> Int {
        folder == .favorites ? favoriteEntries.count : profiles(in: folder).count
    }

    /// A folder of the sidebar: a click lists it, a preset dropped on it moves there (on
    /// Favorites: is added to them), and a user folder's right-click menu renames or deletes it.
    private func sidebarRow(_ folder: LibraryFolder) -> some View {
        let isSelected = selectedFolder == folder
        let hoverID = "sidebar/\(folder.key)"
        let isHovered = hoveredID == hoverID
        let isDropTarget = dropTargetKey == folder.key
        let hasUnopened = folder != .favorites
            && profiles(in: folder).contains { settings.isAutoEQProfileUnopened(id: $0.id) }
        let folderCount = count(of: folder)

        return HStack(spacing: DesignTokens.Spacing.sm) {
            Image(systemName: folderIcon(of: folder, isSelected: isSelected))
                .font(.system(size: 12))
                .foregroundStyle(isSelected ? Color.accentColor : DesignTokens.Colors.textSecondary)
                .frame(width: 16)
            Text(displayName(of: folder))
                .font(.system(size: 12, weight: isSelected ? .semibold : .regular))
                .foregroundStyle(DesignTokens.Colors.textPrimary)
                .lineLimit(1)
            if hasUnopened {
                Circle()
                    .fill(Color.accentColor)
                    .frame(width: 6, height: 6)
                    .help("Holds presets not opened yet")
            }
            Spacer(minLength: 0)
            Text("\(folderCount)")
                .font(.system(size: 10))
                .foregroundStyle(DesignTokens.Colors.textTertiary)
        }
        .padding(.horizontal, DesignTokens.Spacing.sm)
        .frame(height: 28)
        .background(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(Color.accentColor.opacity(isDropTarget ? 0.28 : isSelected ? 0.14 : isHovered ? 0.08 : 0))
        )
        .contentShape(Rectangle())
        .onHover { hoveredID = $0 ? hoverID : (hoveredID == hoverID ? nil : hoveredID) }
        .onTapGesture { select(folder) }
        .dropDestination(for: String.self) { ids, _ in
            drop(ids, on: folder)
        } isTargeted: { isOn in
            dropTargetKey = isOn ? folder.key : (dropTargetKey == folder.key ? nil : dropTargetKey)
        }
        .accessibilityAddTraits(isSelected ? AccessibilityTraits([.isButton, .isSelected]) : .isButton)
        .accessibilityLabel("\(displayName(of: folder)), \(folderCount == 1 ? "1 preset" : "\(folderCount) presets")")
        .contextMenu {
            if case .folder(let id) = folder {
                Button("Rename...") { askFolderName(.rename(folderID: id)) }
                Button("Delete Folder") { deleteFolder(id) }
                Divider()
            }
            Button("New Folder...") { askFolderName(.create(movingProfileID: nil)) }
        }
    }

    /// Presets of the library dropped on a folder.
    private func drop(_ ids: [String], on folder: LibraryFolder) -> Bool {
        let local = ids.filter { profileManager.profile(for: $0)?.source.isLocal == true }
        guard !local.isEmpty else { return false }
        for id in local {
            switch folder {
            case .favorites: settings.favoriteAutoEQProfile(id: id)
            case .defaultFolder: settings.moveAutoEQProfile(id: id, toFolder: nil)
            case .folder(let folderID): settings.moveAutoEQProfile(id: id, toFolder: folderID)
            }
        }
        return true
    }

    /// Deletes the folder only: its presets go back to Default.
    private func deleteFolder(_ id: String) {
        if selectedFolder == .folder(id: id) { selectedFolderKey = LibraryFolder.defaultFolder.key }
        settings.deleteAutoEQPresetFolder(id: id)
    }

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

    /// Puts a preset just added in the folder listed, when it is one of the user's.
    private func fileInSelectedFolder(_ profileID: String) {
        if let folderID = selectedFolder.userFolderID {
            settings.moveAutoEQProfile(id: profileID, toFolder: folderID)
        }
    }

    /// For a preset's right-click menu: the folders it can be moved to, and the one it is in.
    private func folderMenu(for entry: AutoEQCatalogEntry) -> EQManagerPresetMenu.FolderMenu? {
        guard profileManager.profile(for: entry.id)?.source.isLocal == true else { return nil }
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
            TextField("Search my library...", text: $searchText)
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
            VStack(spacing: 0) {
                // Tells whether the list is scrolled down
                GeometryReader { geo in
                    Color.clear
                        .onChange(of: geo.frame(in: .named(Self.listSpace)).minY < -1) { _, isScrolled in
                            isListScrolled = isScrolled
                        }
                }
                .frame(height: 0)

                LazyVStack(alignment: .leading, spacing: 2) {
                    if debouncedQuery.isEmpty {
                        let folder = selectedFolder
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

                        // One list in the order picked: a template says so on its second line
                        let entries = sorted(folder == .favorites
                            ? favoriteEntries
                            : profiles(in: folder).map { libraryEntry($0) })
                        if hasShortcuts && !entries.isEmpty {
                            Divider()
                                .padding(.horizontal, DesignTokens.Spacing.sm)
                                .padding(.vertical, DesignTokens.Spacing.xs)
                        }
                        ForEach(entries) { row($0) }
                        if entries.isEmpty {
                            emptyMessage(emptyFolderMessage(folder))
                        }
                    } else if searchResult.entries.isEmpty {
                        emptyMessage("No presets found")
                    } else {
                        ForEach(sorted(searchResult.entries, isSearch: true)) { row($0) }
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
        }
        .coordinateSpace(.named(Self.listSpace))
        .frame(maxHeight: .infinity)
    }

    private static let listSpace = "EQManagerPresetChooser.list"

    /// The preset shown, listed first.
    private var shownEntry: AutoEQCatalogEntry? {
        guard onDeselect != nil, let id = selectedPresetID else { return nil }
        return libraryOrCatalogEntry(id)
    }

    private func libraryOrCatalogEntry(_ id: String) -> AutoEQCatalogEntry? {
        profileManager.entry(for: id) ?? profileManager.profile(for: id).map { libraryEntry($0) }
    }

    /// A library profile as a row.
    private func libraryEntry(_ profile: AutoEQProfile) -> AutoEQCatalogEntry {
        AutoEQCatalogEntry(id: profile.id, name: profile.name, measuredBy: profileManager.libraryLabel(of: profile), relativePath: "")
    }

    private func emptyMessage(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 11))
            .foregroundStyle(DesignTokens.Colors.textTertiary)
            .multilineTextAlignment(.center)
            .frame(maxWidth: .infinity)
            .padding(.vertical, DesignTokens.Spacing.lg)
            .padding(.horizontal, DesignTokens.Spacing.lg)
    }

    private func runSearch() {
        searchResult = profileManager.search(query: debouncedQuery, limit: 100, scope: .library)
    }

    private func emptyFolderMessage(_ folder: LibraryFolder) -> String {
        switch folder {
        case .favorites: "No favorites. Click the star of a preset to add it here."
        case .defaultFolder: "No presets here. Create one, import a file, or search the AutoEQ catalog."
        case .folder: "This folder is empty. Drag presets onto it in the sidebar, or move them here from their right-click menu."
        }
    }

    /// A preset; `hoverKey` sets a shortcut row apart from the same preset in the list.
    /// `onDeselect` adds a cross on hover to the preset shown. A preset of the library can be
    /// dragged onto a folder of the sidebar.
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
        let isLocal = profileManager.profile(for: entry.id)?.source.isLocal == true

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
        .draggable(entry.id) {
            Label(entry.name, systemImage: "slider.horizontal.3")
                .font(.system(size: 12))
                .padding(DesignTokens.Spacing.xs)
        }
        .help(isBase ? "The preset shown: choose another one to compare it with" : "")
        .accessibilityAddTraits(isSelected ? AccessibilityTraits([.isButton, .isSelected]) : .isButton)
        .overlay {
            EQManagerPresetMenu(
                title: entry.name,
                onExport: { export(entry) },
                onDelete: isDeletable(entry) ? { deleteCandidate = entry } : nil,
                folderMenu: isLocal ? folderMenu(for: entry) : nil
            )
        }
    }

    /// The preset shown keeps a tint, so it stands out without hovering.
    private func rowBackground(isSelected: Bool, isHovered: Bool) -> some View {
        RoundedRectangle(cornerRadius: 6, style: .continuous)
            .fill(Color.accentColor.opacity(isHovered ? 0.18 : isSelected ? 0.10 : 0))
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

    /// A new preset goes in the folder listed, when it is one of the user's.
    private func create() {
        guard !trimmedName.isEmpty else { return }
        if let profile = profileManager.createPreset(name: trimmedName, kind: newKind, engine: newEngine) {
            fileInSelectedFolder(profile.id)
            onChoose(profile)
        } else {
            errorMessage = "Could not save the preset"
        }
    }

    /// Reads the file first: a filter list then asks for its base rate, a graphic curve (in Hz)
    /// is imported at once and shows up in the list, marked as not opened yet. Importing opens
    /// nothing: the preset shown stays shown. The import goes in the folder listed, when it is
    /// one of the user's.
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
            onImportFilterList(EQManagerImportRequest(
                url: url, name: name, bandCount: parsed.filters.count, preampDB: parsed.preampDB,
                folderID: selectedFolder.userFolderID
            ))
            return
        }
        if let profile = profileManager.importProfile(from: url, name: name, baseRate: AutoEQBaseRate.lastImportRate) {
            settings.markAutoEQProfileUnopened(id: profile.id)
            fileInSelectedFolder(profile.id)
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
    /// The user's folder the import goes in
    var folderID: String? = nil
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
/// Export..., Move to Folder for the presets and templates of the library, then Delete... in
/// red for them.
struct EQManagerPresetMenu: NSViewRepresentable {
    /// Moving a preset between folders
    struct FolderMenu {
        /// ID and name of each folder, in the list's order
        let folders: [(id: String, name: String)]
        let currentFolderID: String?
        /// Nil moves the preset to Default, out of its folder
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
                // Default holds every preset not put in another folder
                let defaultItem = NSMenuItem(title: "Default", action: #selector(removeFromFolderChosen), keyEquivalent: "")
                defaultItem.target = self
                defaultItem.state = folderMenu.currentFolderID == nil ? .on : .off
                defaultItem.isEnabled = folderMenu.currentFolderID != nil
                submenu.addItem(defaultItem)
                if !folderMenu.folders.isEmpty { submenu.addItem(.separator()) }
                for folder in folderMenu.folders {
                    let item = NSMenuItem(title: folder.name, action: #selector(folderChosen(_:)), keyEquivalent: "")
                    item.target = self
                    item.representedObject = folder.id
                    // The folder it is in is checked, and choosing it again does nothing
                    item.state = folder.id == folderMenu.currentFolderID ? .on : .off
                    item.isEnabled = folder.id != folderMenu.currentFolderID
                    submenu.addItem(item)
                }
                submenu.addItem(.separator())
                let newFolder = NSMenuItem(title: "New Folder...", action: #selector(newFolderChosen), keyEquivalent: "")
                newFolder.target = self
                submenu.addItem(newFolder)
                moveItem.submenu = submenu
                menu.addItem(moveItem)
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
