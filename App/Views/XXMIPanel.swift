// SPDX-License-Identifier: GPL-3.0-only
// MacGacha — https://github.com/deruta74/MacGacha — see LICENSE and NOTICE (additional term under GPL section 7(b)).
import AppKit
import Launch
import ModSupport
import SwiftUI
import UniformTypeIdentifiers

/// The XXMI panel over the art, for the selected game only.
struct XXMISheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let gameID: String

    var body: some View {
        NavigationStack {
            XXMIPanel(gameID: gameID)
                .toolbar {
                    // The confirmation slot shows a single button on macOS, so Apply gets its own
                    // item; the trailing Done stays the default and sits right after it.
                    if model.canApplyModsToRunningGame(gameID: gameID) {
                        ToolbarItem {
                            Button("Apply Mods to Running Game") { model.applyModsToRunningGame(gameID: gameID) }
                                .disabled(model.isModSupportBusy(for: gameID))
                        }
                    }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Done") { dismiss() }
                    }
                }
        }
        .modifier(RuntimeFlowSheets(active: true))
        .frame(minWidth: 760, idealWidth: 820, minHeight: 520, idealHeight: 620)
    }
}

/// Manages the bundled XXMI compatibility package and the user's mod library.
/// Every supported game has its own package, settings and mod library; other
/// selections explain why they are unavailable.
struct XXMIPanel: View {
    @Environment(AppModel.self) private var model
    let gameID: String
    @State private var searchText = ""
    @AppStorage("xxmiModSortOrder") private var sortOrder: ModSortOrder = .nameAscending
    @State private var pendingRemoval: ManagedMod?
    @State private var confirmingRisk = false
    @State private var confirmingPrivateServerRisk = false
    @State private var dispatchURLDraft = ""
    @State private var isDropTargeted = false

    private var game: LauncherGame {
        LauncherGame.all.first { $0.id == gameID } ?? LauncherGame.all[0]
    }

    var body: some View {
        Group {
            if AppModel.supportsModSupport(gameID: gameID) {
                supportedContent
            } else {
                ContentUnavailableView {
                    Label("XXMI is not available for this game", systemImage: "wrench")
                } description: {
                    Text("XXMI mod support is available for Global Honkai: Star Rail and Zenless Zone Zero on the D3DMetal runtime. It is not available for \(game.name), and this game will never be modified.")
                }
            }
        }
        .navigationTitle("XXMI")
        .task {
            guard AppModel.supportsModSupport(gameID: gameID) else { return }
            await model.refreshModSupport(gameID: gameID)
        }
        .task {
            guard AppModel.supportsPrivateServer(gameID: gameID) else { return }
            await model.refreshPrivateServerSettings(gameID: gameID)
            dispatchURLDraft = savedDispatchURL
        }
        .onChange(of: savedDispatchURL) { _, url in dispatchURLDraft = url }
        .task(id: model.launchState(for: gameID)) {
            await model.refreshModLiveApplyEligibility(gameID: gameID)
        }
        .confirmationDialog("Enable mod injection?", isPresented: $confirmingRisk) {
            Button("Enable Mods", role: .destructive) {
                model.setModSupportInjection(true, acknowledgingRisk: true, gameID: gameID)
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Mods inject code into the game. HoYoverse may treat this as cheating and permanently ban the account. Enable only if you accept that risk.")
        }
        .confirmationDialog("Enable experimental private server?", isPresented: $confirmingPrivateServerRisk) {
            Button("Enable Private Server", role: .destructive) {
                model.setPrivateServerEnabled(true, acknowledgingRisk: true, gameID: gameID)
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Private servers are experimental and break HoYoverse's terms. The game launches in an isolated Wine prefix, and its connections to official hosts through the session proxy are redirected or refused. Never use real HoYoverse account credentials with a private server.")
        }
        .sheet(item: $pendingRemoval) { mod in
            RemoveModSheet(mod: mod) { deletingFiles in
                model.removeModSupport(mod.id, deletingFiles: deletingFiles, gameID: gameID)
            }
        }
    }

    private var supportedContent: some View {
        Group {
            if model.modSupportSnapshot(for: gameID) == nil,
                model.modSupportViewState(for: gameID) == .loading {
                ProgressView("Checking XXMI…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if case .failed(let message) = model.modSupportViewState(for: gameID),
                model.modSupportSnapshot(for: gameID) == nil, !AppModel.supportsPrivateServer(gameID: gameID) {
                ContentUnavailableView {
                    Label("XXMI could not be checked", systemImage: "exclamationmark.triangle")
                } description: {
                    Text(message)
                } actions: {
                    Button("Try Again") { Task { await model.refreshModSupport(gameID: gameID) } }
                }
            } else {
                Form {
                    if case .failed(let message) = model.modSupportViewState(for: gameID),
                        model.modSupportSnapshot(for: gameID) == nil {
                        unavailableModsSection(message)
                        privateServerSection
                    } else {
                        packageSection
                        injectionSection
                        if model.canApplyModsToRunningGame(gameID: gameID) {
                            runningGameSection
                        }
                        if AppModel.supportsPrivateServer(gameID: gameID) {
                            privateServerSection
                        }
                        folderSection
                        modsSection
                    }
                }
                .formStyle(.grouped)
            }
        }
    }

    // MARK: - Package

    private var packageRelationNote: String? {
        switch model.modSupportPackageRelation(for: gameID) {
        case .bundledOlder:
            String(localized: "The installed package is newer than the one built into this app. To repair it, import the same package again.")
        case .unknownOrder:
            String(localized: "The installed package is not a regular release. Import a release package or use the built-in one.")
        default: nil
        }
    }

    private var packageSection: some View {
        Section {
            LabeledContent("Installed") {
                Text(model.modSupportInstalledVersion(for: gameID) ?? String(localized: "Not installed"))
                    .foregroundStyle(model.modSupportInstalledVersion(for: gameID) == nil ? .secondary : .primary)
                    .monospacedDigit()
            }
            LabeledContent("Available") {
                Text(model.modSupportAvailableVersion(for: gameID) ?? String(localized: "Built-in package unavailable"))
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
            if let activity = model.modSupportActivity(for: gameID) {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(activityLabel(activity))
                    Spacer()
                }
                .accessibilityElement(children: .combine)
                .accessibilityLabel(activityLabel(activity))
            }
            if let error = model.modSupportError(for: gameID) {
                Label(error, systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let note = packageRelationNote {
                Text(note)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: 8) {
                if model.modSupportSnapshot(for: gameID)?.isInstalled == true {
                    switch model.modSupportPackageRelation(for: gameID) {
                    case .same:
                        Button("Repair") { model.repairBundledModSupport(gameID: gameID) }
                    case .bundledNewer:
                        Button("Update") { model.updateBundledModSupport(gameID: gameID) }
                    case .bundledOlder, .unknownOrder:
                        // Never a silent downgrade: the button names the version it installs.
                        if let bundled = model.modSupportAvailableVersion(for: gameID) {
                            Button("Use Built-in \(bundled)") { model.repairBundledModSupport(gameID: gameID) }
                        }
                    case .notInstalled, .noBundledPackage:
                        EmptyView()
                    }
                } else {
                    Button("Install") { model.installBundledModSupport(gameID: gameID) }
                }
                Button("Import Package…") { choosePackage() }
                Spacer()
            }
            .disabled(model.isModSupportBusy(for: gameID))
        } header: {
            Text("Package")
        } footer: {
            Text("Installing the package does not turn injection on. A package imported from a folder replaces the built-in version only after every file is verified.")
        }
    }

    // MARK: - Injection

    private var injectionSection: some View {
        Section {
            Toggle("Inject XXMI on next launch", isOn: injectionBinding)
                .disabled(model.isModSupportBusy(for: gameID)
                    || (model.modSupportSnapshot(for: gameID)?.isInstalled != true
                        && model.modSupportSnapshot(for: gameID)?.injectionEnabled != true))
                .help("Mod injection applies to the next launch, not a running game")
            if model.modSupportSnapshot(for: gameID)?.injectionEnabled == true,
                model.modSupportSnapshot(for: gameID)?.isInstalled != true {
                Label("Injection is on, but the package is not installed. The game will not start until XXMI is installed or injection is turned off.",
                    systemImage: "exclamationmark.triangle.fill")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            if model.modSupportSnapshot(for: gameID)?.injectionEnabled == true,
                model.modSupportRuntimeIneligible(for: gameID) {
                Label("Mods work only with D3DMetal on Wine 11.20 with D3DMetal 4.0b3. Newer recommended Wine versions are not verified for mods, so the game will not start with injection on. Choose that version in Dependencies, or turn injection off.",
                    systemImage: "exclamationmark.triangle.fill")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            if model.modSupportNeedsRiskAcknowledgment(for: gameID) {
                Text("Turning injection on asks for a ban-risk acknowledgment first. Mods are off until you enable them.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        } header: {
            Text("Injection")
        } footer: {
            Text("Changes apply to the next launch. A running game keeps the mods it started with.")
        }
    }

    // MARK: - Running game

    /// Offered only while a session launched with injection is running. The
    /// update is a manual action; nothing watches the library or sends keys.
    /// Its button sits beside Done in the sheet toolbar (`PanelSheet`).
    private var runningGameSection: some View {
        Section {
            if model.showsModLiveApplyPrompt(gameID: gameID) {
                HStack(alignment: .top, spacing: 8) {
                    Label("Mods were copied to the running game. Switch to the game and press F10 (fn+F10 on a Mac keyboard) to reload them.",
                        systemImage: "keyboard")
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 8)
                    Button("Dismiss") { model.dismissModLiveApplyPrompt(gameID: gameID) }
                        .buttonStyle(.borderless)
                }
            }
        } header: {
            Text("Running Game")
        } footer: {
            Text("Copies your enabled mods into the running game. Nothing changes in game until you reload mods there; don't press F10 while MacGacha is applying. Editing the library alone only affects the next launch.")
        }
    }

    // MARK: - Private server

    private func unavailableModsSection(_ message: String) -> some View {
        Section {
            Label(message, systemImage: "exclamationmark.triangle.fill")
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Button("Try Again") { Task { await model.refreshModSupport(gameID: gameID) } }
        } header: {
            Text("XXMI could not be checked")
        }
    }

    private var savedDispatchURL: String { model.privateServerSettings(for: gameID).dispatchURL }

    private var privateServerSection: some View {
        let settings = model.privateServerSettings(for: gameID)
        let busy = model.isPrivateServerBusy(for: gameID)
        return Section {
            Toggle("Launch with private server", isOn: privateServerBinding)
                .disabled(busy)
            if let error = model.privateServerError(for: gameID) {
                Label(error, systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if model.isPrivateServerSettingsCorrupt(for: gameID) {
                Button("Reset Private Server Settings", role: .destructive) {
                    model.resetPrivateServerSettings(gameID: gameID)
                }
                .disabled(busy)
            }
            if settings.enabled, settings.patchDLLPath == nil {
                Label("No client patch DLL is selected. Current Honkai: Star Rail builds require a compatible patch DLL to replace the login RSA key.",
                    systemImage: "exclamationmark.triangle.fill")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if model.privateServerNeedsRiskAcknowledgment(for: gameID) {
                Text("Turning private server mode on asks for a risk acknowledgment first. Private server mode is off until you enable it.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            HStack(spacing: 8) {
                TextField("Dispatch URL", text: $dispatchURLDraft)
                    .onSubmit { applyDispatchURL(dispatchURLDraft) }
                Button("Apply") { applyDispatchURL(dispatchURLDraft) }
                    .disabled(busy || dispatchURLDraft == savedDispatchURL)
                if savedDispatchURL != PrivateServerSupport.defaultDispatchURL {
                    Button("Reset") { applyDispatchURL(PrivateServerSupport.defaultDispatchURL) }
                        .disabled(busy)
                }
            }
            privateServerPathRow("Local Server Folder", path: settings.serverDirectoryPath, placeholder: "Not set",
                busy: busy, choose: chooseServerFolder,
                clear: { model.setPrivateServerServerDirectory(nil, gameID: gameID) })
            privateServerPathRow("Client Patch DLL", path: settings.patchDLLPath, placeholder: "Not set",
                busy: busy, choose: choosePatchDLL,
                clear: { model.setPrivateServerPatchDLL(nil, gameID: gameID) })
            privateServerPathRow("Game Folder Override", path: settings.customGameDirectoryPath, placeholder: "Use installed game",
                busy: busy, choose: chooseGameFolderOverride,
                clear: { model.setPrivateServerCustomGameDirectory(nil, gameID: gameID) })
        } header: {
            Text("Private Server (Experimental)")
        } footer: {
            Text("Uses an isolated Wine prefix. Connections the game makes through the session proxy to official Star Rail and HoYoverse domains go to the dispatch address or are refused; asset downloads from autopatchos.starrails.com and autopatchcn.bhsr.com pass through. Leave Local Server Folder empty to connect to an already-running local or remote server. Changes apply to the next launch. Never enter real HoYoverse account credentials.")
        }
    }

    private func privateServerPathRow(_ title: LocalizedStringKey, path: String?, placeholder: LocalizedStringKey,
        busy: Bool, choose: @escaping () -> Void, clear: @escaping () -> Void) -> some View {
        LabeledContent(title) {
            HStack(spacing: 8) {
                Group {
                    if let path { Text(path) } else { Text(placeholder).foregroundStyle(.secondary) }
                }
                .lineLimit(1)
                .truncationMode(.middle)
                .textSelection(.enabled)
                Button("Choose…", action: choose)
                    .disabled(busy)
                    .accessibilityHint(Text(title))
                if path != nil {
                    Button("Clear", action: clear)
                        .disabled(busy)
                        .accessibilityHint(Text(title))
                }
            }
        }
    }

    // MARK: - Folder

    private var folderSection: some View {
        Section {
            LabeledContent("Mods Folder") {
                Text(model.modSupportModsDirectory(for: gameID)?.path ?? String(localized: "Not available"))
                    .foregroundStyle(model.modSupportModsDirectory(for: gameID) == nil ? .secondary : .primary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .textSelection(.enabled)
            }
            HStack(spacing: 8) {
                Button("Move Mods Folder…") { chooseModsFolderDestination() }
                    .disabled(model.isModSupportBusy(for: gameID))
                Spacer()
            }
        } header: {
            Text("Mods Folder")
        } footer: {
            Text("Moving the folder copies your imported mods to the new location and removes the old folder. Existing files are never overwritten.")
        }
    }

    // MARK: - Mods

    private var modsSection: some View {
        Section {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary).accessibilityHidden(true)
                TextField("Search Mods", text: $searchText)
                    .textFieldStyle(.plain)
                    .accessibilityLabel("Search Mods")
                Picker("Sort Mods", selection: $sortOrder) {
                    ForEach(ModSortOrder.allCases) { Text($0.title).tag($0) }
                }
                .pickerStyle(.menu)
                .labelsHidden()
                .fixedSize()
                .accessibilityLabel("Sort Mods")
            }
            dropZone
            if mods.isEmpty {
                Text(searchText.isEmpty
                    ? String(localized: "No mods are imported yet. Add a folder or ZIP archive to get started.")
                    : String(localized: "No mods match your search."))
                    .foregroundStyle(.secondary)
                    .font(.callout)
            } else {
                ForEach(mods) { mod in
                    ModRow(mod: mod, busy: model.isModSupportBusy(for: gameID),
                        onToggle: { model.setModSupportEnabled(mod.id, enabled: $0, gameID: gameID) },
                        onReveal: { model.revealModSupportMod(mod.id, gameID: gameID) },
                        onRemove: { pendingRemoval = mod })
                }
            }
        } header: {
            HStack {
                Text("Mods")
                Spacer()
                Button("Show Mods Folder") { model.revealModSupportFolder(gameID: gameID) }
                    .buttonStyle(.link)
                    .accessibilityLabel("Show Mods Folder in Finder")
                Button("Refresh") { model.rescanModSupportLibrary(gameID: gameID) }
                    .disabled(model.isModSupportBusy(for: gameID))
                if let ignored = model.modSupportSnapshot(for: gameID)?.ignoredFolders, !ignored.isEmpty {
                    Button("Restore Ignored (\(ignored.count))") { model.restoreIgnoredModSupport(gameID: gameID) }
                        .disabled(model.isModSupportBusy(for: gameID))
                        .help(ignored.joined(separator: "\n"))
                }
                Button("Import…") { chooseMod() }
                    .disabled(model.isModSupportBusy(for: gameID))
            }
        } footer: {
            Text("Enabled mods are copied into each new launch, so editing or removing them never changes a running game. Only mod folders and ZIP archives are accepted.")
        }
    }

    private var mods: [ManagedMod] {
        model.filteredModSupportMods(matching: searchText, gameID: gameID, sortedBy: sortOrder)
    }

    private var dropZone: some View {
        RoundedRectangle(cornerRadius: 10, style: .continuous)
            .fill(isDropTargeted ? Color.accentColor.opacity(0.12) : Color(nsColor: .quaternaryLabelColor).opacity(0.08))
            .overlay {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(isDropTargeted ? Color.accentColor : Color(nsColor: .separatorColor),
                        style: StrokeStyle(lineWidth: 1.5, dash: [6, 4]))
            }
            .overlay {
                Label(isDropTargeted ? String(localized: "Drop to import") : String(localized: "Drop a mod folder or ZIP here"),
                    systemImage: isDropTargeted ? "arrow.down.circle.fill" : "square.and.arrow.down")
                    .foregroundStyle(.secondary)
            }
            .frame(height: 56)
            .dropDestination(for: URL.self) { urls, _ in
                guard !model.isModSupportBusy(for: gameID), urls.count == 1,
                    let url = urls.first else { return false }
                model.importModSupport(from: url, gameID: gameID)
                return true
            } isTargeted: { isDropTargeted = $0 }
            .accessibilityElement(children: .combine)
            .accessibilityLabel("Import mods")
            .accessibilityHint("Drop a folder or ZIP archive to import a mod")
            .accessibilityValue(isDropTargeted ? String(localized: "Ready to import") : "")
    }

    // MARK: - Actions and labels

    private var injectionBinding: Binding<Bool> {
        Binding(
            get: { model.modSupportSnapshot(for: gameID)?.injectionEnabled ?? false },
            set: { enabled in
                guard !model.isModSupportBusy(for: gameID) else { return }
                if enabled, model.modSupportNeedsRiskAcknowledgment(for: gameID) {
                    confirmingRisk = true
                } else {
                    model.setModSupportInjection(enabled, acknowledgingRisk: false, gameID: gameID)
                }
            }
        )
    }

    private var privateServerBinding: Binding<Bool> {
        Binding(
            get: { model.privateServerEnabled(for: gameID) },
            set: { enabled in
                guard !model.isPrivateServerBusy(for: gameID) else { return }
                if enabled, model.privateServerNeedsRiskAcknowledgment(for: gameID) {
                    confirmingPrivateServerRisk = true
                } else {
                    model.setPrivateServerEnabled(enabled, acknowledgingRisk: false, gameID: gameID)
                }
            }
        )
    }

    /// Shows the normalized address once saved; a rejected one stays in the field.
    private func applyDispatchURL(_ url: String) {
        guard !model.isPrivateServerBusy(for: gameID) else { return }
        model.setPrivateServerDispatchURL(url, gameID: gameID)
        Task {
            _ = try? await model.flushPrivateServerSettings(for: gameID)
            if model.privateServerError(for: gameID) == nil { dispatchURLDraft = savedDispatchURL }
        }
    }

    private func activityLabel(_ activity: ModSupportActivity) -> String {
        switch activity {
        case .installing: String(localized: "Installing XXMI…")
        case .repairing: String(localized: "Repairing XXMI…")
        case .updating: String(localized: "Updating XXMI…")
        case .importing: String(localized: "Importing mod…")
        case .removing: String(localized: "Removing mod…")
        case .saving: String(localized: "Saving changes…")
        case .moving: String(localized: "Moving mods folder…")
        case .refreshing: String(localized: "Refreshing Mods…")
        case .applyingLive: String(localized: "Applying mods to the running game…")
        }
    }

    private func chooseMod() {
        let panel = NSOpenPanel()
        panel.title = String(localized: "Import Mod")
        panel.prompt = String(localized: "Import")
        panel.message = String(localized: "Choose a mod folder or ZIP archive.")
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [.folder] + [UTType(filenameExtension: "zip")].compactMap { $0 }
        if panel.runModal() == .OK, let url = panel.url { model.importModSupport(from: url, gameID: gameID) }
    }

    private func chooseModsFolderDestination() {
        let panel = NSOpenPanel()
        panel.title = String(localized: "Move Mods Folder")
        panel.prompt = String(localized: "Move Here")
        let folderName = ModSupportProfile.find(gameID: gameID)?.suggestedLibraryFolderName
            ?? "MacGacha-Mods"
        panel.message = String(localized: "Choose where to create the mods folder. \(folderName) is added inside it.")
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK, let parent = panel.url {
            let destination = parent.appendingPathComponent(folderName, isDirectory: true)
            model.moveModSupportDirectory(to: destination, gameID: gameID)
        }
    }

    private func chooseServerFolder() {
        if let url = choosePrivateServerItem(directory: true) {
            model.setPrivateServerServerDirectory(url, gameID: gameID)
        }
    }

    private func choosePatchDLL() {
        if let url = choosePrivateServerItem(directory: false) {
            model.setPrivateServerPatchDLL(url, gameID: gameID)
        }
    }

    private func chooseGameFolderOverride() {
        if let url = choosePrivateServerItem(directory: true) {
            model.setPrivateServerCustomGameDirectory(url, gameID: gameID)
        }
    }

    /// A directory, or a DLL file.
    private func choosePrivateServerItem(directory: Bool) -> URL? {
        let panel = NSOpenPanel()
        panel.prompt = String(localized: "Choose")
        panel.canChooseFiles = !directory
        panel.canChooseDirectories = directory
        panel.allowsMultipleSelection = false
        if !directory { panel.allowedContentTypes = [UTType(filenameExtension: "dll")].compactMap { $0 } }
        return panel.runModal() == .OK ? panel.url : nil
    }

    private func choosePackage() {
        let panel = NSOpenPanel()
        panel.title = String(localized: "Import XXMI Package")
        panel.prompt = String(localized: "Choose")
        panel.message = String(localized: "Choose the folder containing the XXMI package manifest and ZIP archive.")
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK, let url = panel.url {
            model.importModSupportPackage(from: url, gameID: gameID)
        }
    }
}

private struct ModRow: View {
    let mod: ManagedMod
    let busy: Bool
    let onToggle: @MainActor @Sendable (Bool) -> Void
    let onReveal: @MainActor @Sendable () -> Void
    let onRemove: @MainActor @Sendable () -> Void

    var body: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(mod.name).font(.body)
                Text("\(mod.fileCount) files", comment: "Number of files in an imported mod; the argument is a count")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
            Spacer(minLength: 12)
            Toggle("Enabled", isOn: Binding(get: { mod.enabled }, set: onToggle))
                .labelsHidden()
                .disabled(busy)
                .accessibilityLabel(Text("Enable \(mod.name)", comment: "Mod toggle; the argument is the mod's name"))
            Button(action: onReveal) {
                Image(systemName: "folder")
            }
            .buttonStyle(.borderless)
            .help("Show in Finder")
            .accessibilityLabel(Text("Show \(mod.name) in Finder", comment: "Reveal a mod folder; the argument is the mod's name"))
            Button(role: .destructive, action: onRemove) {
                Image(systemName: "trash")
            }
            .buttonStyle(.borderless)
            .disabled(busy)
            .help("Remove Mod")
            .accessibilityLabel(Text("Remove \(mod.name)", comment: "Remove a mod; the argument is the mod's name"))
        }
        .padding(.vertical, 2)
    }
}

/// Removing a mod either deletes its library folder or keeps it on disk and
/// stops MacGacha from picking it up again on Refresh.
private struct RemoveModSheet: View {
    @Environment(\.dismiss) private var dismiss
    let mod: ManagedMod
    let remove: (Bool) -> Void
    @State private var deletingFiles = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Remove \(mod.name)?", comment: "Mod removal confirmation; the argument is the mod's name")
                .font(.headline)
            Toggle("Delete mod files from disk too", isOn: $deletingFiles)
            Group {
                if deletingFiles {
                    Text("The mod's folder in your mods library is deleted. The original folder or ZIP you imported from is not changed.")
                } else {
                    Text("The mod's folder stays in your mods library, and MacGacha ignores it, even when you refresh. Use Restore Ignored to bring it back.")
                }
            }
            .font(.callout)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button(role: .destructive) {
                    remove(deletingFiles)
                    dismiss()
                } label: {
                    if deletingFiles { Text("Delete Mod") } else { Text("Remove Mod") }
                }
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 420)
    }
}
