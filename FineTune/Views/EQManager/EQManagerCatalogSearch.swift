// FineTune/Views/EQManager/EQManagerCatalogSearch.swift
import SwiftUI

/// Sheet over the preset chooser: searches the AutoEQ catalog. A click on a headphone chooses
/// its profile, as a preset of the library would be; the arrow downloads it to the library as
/// a template, marked as not opened yet, in the folder the chooser lists when it is one of the
/// user's.
@MainActor
struct EQManagerCatalogSearch: View {
    @Bindable var settings: SettingsManager
    let profileManager: AutoEQProfileManager
    /// The user's folder a download goes in
    let targetFolderID: String?
    let onChoose: (AutoEQCatalogEntry) -> Void
    let onExport: (AutoEQCatalogEntry) -> Void
    let onClose: () -> Void

    @State private var searchText = ""
    @State private var debouncedQuery = ""
    @State private var debounceTask: Task<Void, Never>?
    @State private var searchResult = AutoEQSearchResult(entries: [], totalCount: 0)
    @State private var hoveredID: String?
    @State private var downloadingID: String?
    /// Bumped after a download so rows re-read the library.
    @State private var libraryRevision = 0
    @State private var errorMessage: String?
    @FocusState private var isSearchFocused: Bool

    var body: some View {
        VStack(spacing: 0) {
            Text("Search the AutoEQ Catalog")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(DesignTokens.Colors.textPrimary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, DesignTokens.Spacing.lg)
                .padding(.top, DesignTokens.Spacing.lg)
                .padding(.bottom, DesignTokens.Spacing.sm)

            searchField
                .padding(.horizontal, DesignTokens.Spacing.lg)
                .padding(.bottom, DesignTokens.Spacing.sm)

            Divider()

            ScrollView {
                LazyVStack(alignment: .leading, spacing: 2) {
                    if debouncedQuery.isEmpty {
                        message(hint)
                    } else if searchResult.entries.isEmpty {
                        message("No headphones found")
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

            if let errorMessage {
                Text(errorMessage)
                    .font(.system(size: 11))
                    .foregroundStyle(.red.opacity(0.9))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, DesignTokens.Spacing.lg)
                    .padding(.top, DesignTokens.Spacing.xs)
            }

            Divider()

            HStack {
                Spacer()
                Button("Done", action: onClose)
                    .keyboardShortcut(.cancelAction)
            }
            .padding(DesignTokens.Spacing.md)
        }
        .frame(width: 560, height: 480)
        .onAppear { isSearchFocused = true }
        .onChange(of: searchText) { _, newValue in
            debounceTask?.cancel()
            debounceTask = Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(150))
                guard !Task.isCancelled else { return }
                debouncedQuery = newValue
            }
        }
        .onChange(of: debouncedQuery) { _, query in
            searchResult = profileManager.search(query: query, limit: 100, scope: .catalog)
        }
    }

    private var searchField: some View {
        HStack(spacing: DesignTokens.Spacing.sm) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 12))
                .foregroundStyle(DesignTokens.Colors.textTertiary)
            TextField("Headphone or IEM name...", text: $searchText)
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

    private var hint: String {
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

    private func message(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 11))
            .foregroundStyle(DesignTokens.Colors.textTertiary)
            .multilineTextAlignment(.center)
            .frame(maxWidth: .infinity)
            .padding(.vertical, DesignTokens.Spacing.lg)
    }

    private func row(_ entry: AutoEQCatalogEntry) -> some View {
        let isHovered = hoveredID == entry.id
        let _ = libraryRevision
        return HStack(spacing: DesignTokens.Spacing.sm) {
            VStack(alignment: .leading, spacing: 1) {
                Text(entry.name)
                    .font(.system(size: 12))
                    .foregroundStyle(DesignTokens.Colors.textPrimary)
                    .lineLimit(1)
                if !entry.measuredBy.isEmpty {
                    Text(entry.measuredBy)
                        .font(.system(size: 10))
                        .foregroundStyle(DesignTokens.Colors.textTertiary)
                        .lineLimit(1)
                }
            }
            Spacer()
            downloadControl(for: entry)
        }
        .padding(.horizontal, DesignTokens.Spacing.sm)
        .frame(height: 34)
        .background(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(Color.accentColor.opacity(isHovered ? 0.18 : 0))
        )
        .contentShape(Rectangle())
        .onHover { hoveredID = $0 ? entry.id : (hoveredID == entry.id ? nil : hoveredID) }
        .onTapGesture { onChoose(entry) }
        .accessibilityAddTraits(.isButton)
        .overlay {
            EQManagerPresetMenu(title: entry.name, onExport: { onExport(entry) }, onDelete: nil)
        }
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

    private func download(_ entry: AutoEQCatalogEntry) {
        guard downloadingID == nil else { return }
        errorMessage = nil
        downloadingID = entry.id
        // Already in the library: downloading it again changes nothing, and adds no dot
        let isNew = profileManager.libraryCopy(of: entry) == nil
        Task { @MainActor in
            if let copy = await profileManager.downloadToLibrary(entry) {
                if isNew {
                    settings.markAutoEQProfileUnopened(id: copy.id)
                    if let targetFolderID {
                        settings.moveAutoEQProfile(id: copy.id, toFolder: targetFolderID)
                    }
                }
            } else {
                errorMessage = "Could not download \(entry.name)"
            }
            downloadingID = nil
            libraryRevision += 1
        }
    }
}
