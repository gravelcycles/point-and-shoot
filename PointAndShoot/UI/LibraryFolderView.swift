import SwiftUI
import UniformTypeIdentifiers

/// Shared folder-picking & migration coordinator used by both first-run setup (`IntroView`)
/// and Preferences (`LibraryFolderView`).
///
/// Picking any folder in Files (e.g. `On My iPhone` or `iCloud Drive`):
/// - If it already holds a Point & Shoot library (directly or in a `Point & Shoot Library`
///   subfolder), connects & restores immediately (or offers Restore vs Merge when local
///   photos also exist).
/// - Otherwise opens a compact setup sheet pre-filled with `"Point & Shoot Library"` so you
///   can create a dedicated subfolder in one tap (or use an already-empty folder directly).
@MainActor
@Observable
final class LibraryFolderCoordinator {
    struct PendingPick: Identifiable {
        let id = UUID()
        let bookmarkURL: URL
        let pickedName: String
        let summary: LibraryFolderSummary
        let localCount: Int
        let securityAccessHeld: Bool
    }

    var showPicker = false
    var busy = false
    var progress: BatchProgress?
    var message: String?
    var pendingPick: PendingPick?

    func beginPick() {
        guard !busy else { return }
        showPicker = true
    }

    func handlePicked(_ url: URL, camera: CameraController) {
        let name = url.lastPathComponent.isEmpty ? "Selected Folder" : url.lastPathComponent
        let location = LibraryLocation.shared
        if url.standardizedFileURL == location.activeRoot.standardizedFileURL {
            message = "Already using “\(name)”."
            return
        }
        let held = url.startAccessingSecurityScopedResource()
        busy = true
        Task {
            let summary = await Task.detached(priority: .userInitiated) {
                LibraryFolderSummary.inspect(at: url)
            }.value
            busy = false
            let localCount = ShotStore.shared.shots.count + ShotStore.shared.trash.count
            let pick = PendingPick(bookmarkURL: url, pickedName: name, summary: summary,
                                   localCount: localCount, securityAccessHeld: held)
            // Fresh install / empty local library + existing library detected → restore immediately.
            if localCount == 0 && summary.hasExistingData {
                connectExisting(pick, camera: camera)
            } else {
                pendingPick = pick
            }
        }
    }

    func cancelPending() {
        if let pick = pendingPick {
            release(pick)
            pendingPick = nil
        }
    }

    private func release(_ pick: PendingPick) {
        if pick.securityAccessHeld {
            pick.bookmarkURL.stopAccessingSecurityScopedResource()
        }
    }

    private func waitForInFlightProcessing() async {
        if !ShotStore.shared.developing.isEmpty {
            progress = BatchProgress(verb: "Finishing processing", done: 0, total: 1)
        }
        await ShotStore.shared.waitUntilIdle()
    }

    /// Connects to an existing library (directly or in `pick.summary.detectedSubpath`) and
    /// restores its settings, albums, tries, and photos.
    func connectExisting(_ pick: PendingPick, camera: CameraController) {
        pendingPick = nil
        busy = true
        Task {
            defer {
                release(pick)
                busy = false
                progress = nil
            }
            await waitForInFlightProcessing()
            do {
                let targetURL = try LibraryLocation.shared.activateExternalFolder(
                    pick.bookmarkURL, subpath: pick.summary.detectedSubpath
                )
                let restored = await Task.detached(priority: .userInitiated) {
                    PersistedSettingsStore.read(from: targetURL)
                }.value
                if let restored {
                    PersistedSettingsStore.applyToDefaults(restored)
                    camera.applyRestoredSettings(restored.camera)
                    ShotStore.shared.keepsNewPhotos = restored.camera.storeForever
                }
                await ShotStore.shared.switchDocumentsRoot(to: targetURL)
                let count = ShotStore.shared.shots.count
                let photosText = count == 1 ? "1 photo" : "\(count) photos"
                message = "Connected to “\(targetURL.lastPathComponent)”. Loaded \(photosText)\(restored != nil ? " and restored your settings" : "")."
            } catch {
                message = "Couldn't open “\(pick.pickedName)”: \(error.localizedDescription)"
            }
        }
    }

    /// Creates/uses `subpath` (or the picked folder directly if `subpath == nil`), safely
    /// moving the current library into it when `moveCurrent` is true.
    func activateNew(_ pick: PendingPick, subpath: String?, moveCurrent: Bool) {
        pendingPick = nil
        busy = true
        Task {
            defer {
                release(pick)
                busy = false
                progress = nil
            }
            let location = LibraryLocation.shared
            let sourceRoot = location.activeRoot
            let cleanOldSandbox = !location.isExternal
            let cleanSubpath = subpath.map(LibraryLocation.sanitizedFolderName).flatMap { $0.isEmpty ? nil : $0 }
            let destinationURL = cleanSubpath.map {
                pick.bookmarkURL.appendingPathComponent($0, isDirectory: true)
            } ?? pick.bookmarkURL

            if destinationURL.standardizedFileURL == sourceRoot.standardizedFileURL {
                message = "Already using “\(destinationURL.lastPathComponent)”."
                return
            }

            await waitForInFlightProcessing()
            let currentSettings = PersistedSettingsStore.snapshot()
            do {
                try FileManager.default.createDirectory(at: destinationURL, withIntermediateDirectories: true)
                var movedFiles = 0
                if moveCurrent && pick.localCount > 0 {
                    _ = await Task.detached(priority: .userInitiated) {
                        PersistedSettingsStore.writeSync(currentSettings, to: sourceRoot)
                    }.value
                    let res = try await Task.detached(priority: .userInitiated) {
                        try LibraryTransfer.transfer(from: sourceRoot, to: destinationURL,
                                                     mode: .move(cleanSource: cleanOldSandbox)) { done, total in
                            Task { @MainActor in
                                self.progress = BatchProgress(verb: "Moving", done: done, total: total)
                            }
                        }
                    }.value
                    movedFiles = res.copiedFiles
                } else {
                    _ = await Task.detached(priority: .userInitiated) {
                        PersistedSettingsStore.writeSync(currentSettings, to: destinationURL)
                    }.value
                }

                let active = try location.activateExternalFolder(pick.bookmarkURL, subpath: cleanSubpath)
                await ShotStore.shared.switchDocumentsRoot(to: active)
                if moveCurrent && pick.localCount > 0 {
                    let count = ShotStore.shared.shots.count
                    message = "Moved library to “\(active.lastPathComponent)” (\(count) photo\(count == 1 ? "" : "s"), \(movedFiles) file\(movedFiles == 1 ? "" : "s") verified). Deleting the app won't erase this folder."
                } else {
                    message = "Library folder set to “\(active.lastPathComponent)”. Deleting Point & Shoot won't erase this folder."
                }
            } catch {
                message = "Couldn't set up “\(destinationURL.lastPathComponent)” (your original files weren't touched): \(error.localizedDescription)"
            }
        }
    }

    /// Merges current local photos/albums non-destructively into an existing library folder.
    func mergeIntoExisting(_ pick: PendingPick, camera: CameraController) {
        pendingPick = nil
        busy = true
        Task {
            defer {
                release(pick)
                busy = false
                progress = nil
            }
            let location = LibraryLocation.shared
            let sourceRoot = location.activeRoot
            let targetURL = pick.summary.detectedSubpath.map {
                pick.bookmarkURL.appendingPathComponent($0, isDirectory: true)
            } ?? pick.bookmarkURL
            await waitForInFlightProcessing()
            do {
                let res = try await Task.detached(priority: .userInitiated) {
                    try LibraryTransfer.transfer(from: sourceRoot, to: targetURL, mode: .merge) { done, total in
                        Task { @MainActor in
                            self.progress = BatchProgress(verb: "Merging", done: done, total: total)
                        }
                    }
                }.value
                let active = try location.activateExternalFolder(pick.bookmarkURL, subpath: pick.summary.detectedSubpath)
                let restored = await Task.detached(priority: .userInitiated) {
                    PersistedSettingsStore.read(from: active)
                }.value
                if let restored {
                    PersistedSettingsStore.applyToDefaults(restored)
                    camera.applyRestoredSettings(restored.camera)
                    ShotStore.shared.keepsNewPhotos = restored.camera.storeForever
                }
                await ShotStore.shared.switchDocumentsRoot(to: active)
                let count = ShotStore.shared.shots.count
                message = "Merged into “\(active.lastPathComponent)” (\(res.copiedFiles) new file\(res.copiedFiles == 1 ? "" : "s") added; \(count) photo\(count == 1 ? "" : "s") total)."
            } catch {
                message = "Couldn't merge into “\(targetURL.lastPathComponent)”: \(error.localizedDescription)"
            }
        }
    }

    /// Recovery-only fallback when an external folder can no longer be reached (deleted/unplugged).
    func recoverToAppFolder() {
        busy = true
        Task {
            defer {
                busy = false
                progress = nil
            }
            await waitForInFlightProcessing()
            let defaultRoot = LibraryLocation.defaultDocumentsRoot
            LibraryLocation.shared.resetToDefaultFolder()
            await ShotStore.shared.switchDocumentsRoot(to: defaultRoot)
            let current = PersistedSettingsStore.snapshot()
            _ = await Task.detached(priority: .userInitiated) {
                PersistedSettingsStore.writeSync(current, to: defaultRoot)
            }.value
            message = "Using the App Folder. You can reconnect or choose a new persistent folder any time."
        }
    }
}

/// Confirmation & folder-naming sheet presented right after picking a folder in Files.
/// Pre-fills `"Point & Shoot Library"` so users can pick `On My iPhone` or `iCloud Drive`
/// directly without having to create a subfolder by hand in Files first.
struct LibraryFolderPickSheet: View {
    let pick: LibraryFolderCoordinator.PendingPick
    let camera: CameraController
    let coordinator: LibraryFolderCoordinator

    @State private var folderName = LibraryLocation.suggestedFolderName

    private var cleanName: String {
        LibraryLocation.sanitizedFolderName(folderName)
    }

    private var existingName: String {
        pick.summary.detectedSubpath ?? pick.pickedName
    }

    var body: some View {
        NavigationStack {
            Form {
                if pick.summary.hasExistingData {
                    existingLibrarySection
                } else {
                    newFolderSection
                }
            }
            .navigationTitle(pick.summary.hasExistingData ? "Existing Library Found" : "Library Folder")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { coordinator.cancelPending() }
                        .accessibilityIdentifier("libraryFolder.cancel")
                }
            }
        }
        .tint(.tan)
        .preferredColorScheme(.dark)
    }

    @ViewBuilder
    private var existingLibrarySection: some View {
        let found = pick.summary.shotCount == 1 ? "1 photo" : "\(pick.summary.shotCount) photos"
        let local = pick.localCount == 1 ? "1 current photo" : "\(pick.localCount) current photos"
        Section {
            VStack(alignment: .leading, spacing: 6) {
                Label(existingName, systemImage: "folder.fill")
                    .font(.headline)
                    .foregroundStyle(Color.tan)
                Text("Found \(found) along with saved edits, albums, and settings.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            .padding(.vertical, 4)
        }
        Section {
            Button {
                coordinator.connectExisting(pick, camera: camera)
            } label: {
                Text("Use “\(existingName)” (Restore)")
                    .fontWeight(.semibold)
                    .foregroundStyle(Color.tan)
            }
            .settingsRow()
            .accessibilityIdentifier("libraryFolder.restore")

            Button {
                coordinator.mergeIntoExisting(pick, camera: camera)
            } label: {
                Text("Merge \(local) Into “\(existingName)”")
            }
            .settingsRow()
            .accessibilityIdentifier("libraryFolder.merge")
        } footer: {
            Text("Merging copies your current photos and albums into “\(existingName)” without overwriting any existing photos there.")
        }
    }

    @ViewBuilder
    private var newFolderSection: some View {
        let moving = pick.localCount > 0
        let photoLabel = pick.localCount == 1 ? "1 photo" : "\(pick.localCount) photos"
        Section {
            TextField("Folder name", text: $folderName)
                .textInputAutocapitalization(.words)
                .autocorrectionDisabled()
                .accessibilityIdentifier("libraryFolder.nameField")
        } header: {
            Text("Create Folder Inside “\(pick.pickedName)”")
        } footer: {
            Text(moving
                 ? "Creates this folder inside “\(pick.pickedName)”, copies \(photoLabel) plus your edits, albums, tries, favorites, and settings into it, verifies every file, then switches to it."
                 : "Creates a dedicated folder inside “\(pick.pickedName)” for your RAWs, edits, albums, tries, favorites, and settings.")
        }

        Section {
            Button {
                coordinator.activateNew(pick, subpath: cleanName, moveCurrent: moving)
            } label: {
                Text(moving ? "Create & Move to “\(cleanName)”" : "Create “\(cleanName)”")
                    .fontWeight(.semibold)
                    .foregroundStyle(cleanName.isEmpty ? Color.secondary : Color.tan)
            }
            .disabled(cleanName.isEmpty)
            .settingsRow()
            .accessibilityIdentifier("libraryFolder.createAndUse")

            if pick.summary.isEmpty {
                Button {
                    coordinator.activateNew(pick, subpath: nil, moveCurrent: moving)
                } label: {
                    Text(moving ? "Move Directly Into “\(pick.pickedName)”" : "Use “\(pick.pickedName)” Directly")
                }
                .settingsRow()
                .accessibilityIdentifier("libraryFolder.useDirectly")
            }
        } footer: {
            Text("Deleting Point & Shoot leaves folders outside the app untouched — after reinstalling, pick this folder to restore everything.")
        }
    }
}

/// Attaches the shared `.fileImporter`, folder-naming sheet, and status alert on separate
/// `Color.clear` anchors (honoring iOS 26's one-presentation-per-view rule).
struct LibraryFolderPresentationAnchors: View {
    @Bindable var coordinator: LibraryFolderCoordinator
    let camera: CameraController

    var body: some View {
        ZStack {
            Color.clear.fileImporter(isPresented: $coordinator.showPicker, allowedContentTypes: [.folder]) { result in
                guard case .success(let url) = result else { return }
                coordinator.handlePicked(url, camera: camera)
            }
            Color.clear.sheet(item: $coordinator.pendingPick) { pick in
                LibraryFolderPickSheet(pick: pick, camera: camera, coordinator: coordinator)
                    .presentationDetents([.medium, .large])
            }
            Color.clear.alert("Library Folder", isPresented: Binding(
                get: { coordinator.message != nil },
                set: { if !$0 { coordinator.message = nil } }
            )) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(coordinator.message ?? "")
            }
        }
    }
}

/// Dedicated Preferences sub-screen for configuring the persistent library folder.
/// Once an external folder is chosen, there is intentionally no easy "Use App Folder" button
/// to avoid accidentally reverting to volatile app-sandbox storage.
struct LibraryFolderView: View {
    let camera: CameraController
    private var libraryLocation: LibraryLocation { LibraryLocation.shared }
    @State private var coordinator = LibraryFolderCoordinator()
    @State private var confirmRecoverToApp = false

    var body: some View {
        Form {
            if let unavailable = libraryLocation.unavailableFolderName {
                Section {
                    HStack(alignment: .top, spacing: 10) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                            .padding(.top, 2)
                        Text("“\(unavailable)” couldn't be reached. Reconnect it below, or choose a new folder.")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                    .padding(.vertical, 2)
                    Button("Use App Folder Instead", role: .destructive) {
                        confirmRecoverToApp = true
                    }
                    .disabled(coordinator.busy)
                    .settingsRow()
                }
            }

            Section {
                HStack(spacing: 12) {
                    Image(systemName: libraryLocation.isExternal ? "folder.fill" : "iphone")
                        .font(.system(size: 18, weight: .semibold))
                        .foregroundStyle(libraryLocation.isExternal ? Color.tan : .secondary)
                        .frame(width: 28)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(libraryLocation.isExternal ? libraryLocation.displayName : "App Folder")
                            .font(.body.weight(.semibold))
                        Text(libraryLocation.isExternal
                             ? "Persistent folder — survives deleting the app"
                             : "On My iPhone → Point & Shoot (wiped if app is deleted)")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(.vertical, 4)

                Button {
                    coordinator.beginPick()
                } label: {
                    HStack {
                        Text(libraryLocation.isExternal ? "Change Library Folder…" : "Choose Persistent Folder…")
                            .foregroundStyle(Color.tan)
                        Spacer()
                        if coordinator.busy {
                            ProgressView()
                        } else {
                            Image(systemName: "folder.badge.plus")
                                .foregroundStyle(Color.tan)
                        }
                    }
                }
                .disabled(coordinator.busy)
                .settingsRow()
                .accessibilityIdentifier("libraryFolder.choose")

                if let p = coordinator.progress {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(p.text).font(.footnote).monospacedDigit().foregroundStyle(.secondary)
                        if p.total > 1 {
                            ProgressView(value: Double(p.done), total: Double(p.total)).tint(.tan)
                        }
                    }
                }
            } header: {
                Text("Current Storage")
            } footer: {
                Text("Pick On My iPhone, iCloud Drive, or an existing folder. Point & Shoot suggests creating a “\(LibraryLocation.suggestedFolderName)” folder automatically and keeps your RAWs, edits, versions, albums, tries, favorites, and settings inside it.")
            }
        }
        .navigationTitle("Library Folder")
        .navigationBarTitleDisplayMode(.inline)
        .background {
            LibraryFolderPresentationAnchors(coordinator: coordinator, camera: camera)
            Color.clear.confirmationDialog(
                "Switch back to App Folder?",
                isPresented: $confirmRecoverToApp,
                titleVisibility: .visible
            ) {
                Button("Use App Folder", role: .destructive) { coordinator.recoverToAppFolder() }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("Only use this if your previous folder was permanently deleted. Photos in the App Folder are erased if you delete Point & Shoot.")
            }
        }
        .tint(.tan)
        .preferredColorScheme(.dark)
    }
}
