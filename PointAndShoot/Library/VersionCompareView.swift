import SwiftUI

/// Compare and manage persistent edit versions of one photo (`Main` plus any saved
/// `EditVersion`s), designed for 2, 3, 4+ edits: switch between multi-up **Compare** and
/// full-screen **Swipe**, branch new edits, tweak any version in the full editor, swap any
/// version into Main, delete with Undo, and export one or a selected batch of versions to
/// Photos, JPEG, an Album, or Share.
struct VersionCompareView: View {
    let shot: Shot
    let store: ShotStore
    let camera: CameraController

    @Environment(\.dismiss) private var dismiss
    @Environment(\.verticalSizeClass) private var verticalSizeClass

    enum Mode: String, CaseIterable, Identifiable {
        case compare = "Compare"
        case swipe = "Swipe"
        var id: String { rawValue }
    }

    /// Unified entry for Main + alternate versions.
    struct Entry: Identifiable, Equatable {
        enum Kind: Equatable {
            case main
            case version(EditVersion)
        }
        let id: String
        let kind: Kind
        let name: String
        let recipe: EditRecipe
        let revision: Int

        var isMain: Bool {
            if case .main = kind { return true }
            return false
        }

        var version: EditVersion? {
            if case .version(let v) = kind { return v }
            return nil
        }

        var lookSubtitle: String {
            Look.displayName(recipe.look) ?? "Original"
        }
    }

    /// Pending editor target (Main, an existing Version, or a new Version branched on save).
    struct EditorTarget: Identifiable {
        enum Kind {
            case main
            case version(EditVersion)
            case newVersion(baseRecipe: EditRecipe)
        }
        let id = UUID()
        let kind: Kind
    }

    @State private var mode: Mode = .compare
    @State private var activeID: String = "main"
    @State private var versions: [EditVersion] = []
    @State private var selecting = false
    @State private var selectedIDs: Set<String> = []
    @State private var editorTarget: EditorTarget?
    @State private var editPending = false
    @State private var showLookPicker = false
    @State private var albumExport: AlbumExportBox?
    @State private var renaming: EditVersion?
    @State private var renameText = ""
    @State private var share: ShareItem?
    @State private var working = false
    @State private var progress: BatchProgress?
    @State private var notice: (id: UUID, text: String, undoDelete: EditVersion?)?

    private var sideways: Bool { verticalSizeClass == .compact }
    private var liveShot: Shot { store.shot(shot.id) ?? shot }

    private var entries: [Entry] {
        let s = liveShot
        var list = [Entry(id: "main", kind: .main, name: "Main",
                          recipe: store.recipe(for: s.id), revision: s.revision)]
        for v in versions {
            list.append(Entry(id: v.id.uuidString, kind: .version(v), name: v.name,
                              recipe: v.recipe, revision: v.revision))
        }
        return list
    }

    private var activeEntry: Entry {
        entries.first { $0.id == activeID } ?? entries[0]
    }

    private var selectedEntries: [Entry] {
        entries.filter { selectedIDs.contains($0.id) }
    }

    var body: some View {
        NavigationStack {
            ZStack {
                Color.black.ignoresSafeArea()

                if mode == .compare {
                    compareGrid
                } else {
                    swipePager
                }

                if let progress {
                    ProgressPill(progress: progress)
                        .frame(maxHeight: .infinity, alignment: .bottom)
                        .padding(.bottom, selecting ? 78 : 24)
                } else if let notice {
                    HStack(spacing: 12) {
                        Text(notice.text)
                            .font(.system(size: 13, weight: .semibold))
                        if let deleted = notice.undoDelete {
                            Button("Undo") {
                                store.restoreVersion(deleted, for: shot.id)
                                reloadVersions()
                                withAnimation { self.notice = nil }
                            }
                            .font(.system(size: 13, weight: .bold))
                            .foregroundStyle(Color.tan)
                            .accessibilityIdentifier("versions.undo")
                        }
                    }
                    .foregroundStyle(.white)
                    .padding(.horizontal, 16).padding(.vertical, 10)
                    .background(.ultraThinMaterial, in: Capsule())
                    .environment(\.colorScheme, .dark)
                    .frame(maxHeight: .infinity, alignment: .top)
                    .padding(.top, 12)
                    .transition(.opacity)
                }
            }
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { toolbar }
            .safeAreaInset(edge: .bottom) {
                if selecting {
                    selectionBar
                } else if mode == .swipe {
                    swipeBottomBar
                }
            }
            // One presentation per anchor view.
            .background {
                Color.clear.fullScreenCover(item: $editorTarget, onDismiss: {
                    if ScreenOrientation.screen == .editor { ScreenOrientation.screen = .viewer }
                    reloadVersions()
                }) { target in
                    editorView(for: target)
                }
                Color.clear.sheet(isPresented: $showLookPicker) {
                    LookPickerSheet(title: "New Version from Look") { look in
                        showLookPicker = false
                        addLookVersion(look)
                    }
                    .presentationDetents([.medium, .large])
                }
                Color.clear.sheet(item: $albumExport) { box in
                    AlbumPickerSheet(count: box.entries.count, defaultFormat: camera.settings.exportFormat) { target, format in
                        export(box.entries, to: target, format: format)
                    }
                    .presentationDetents([.medium, .large])
                }
                Color.clear.sheet(item: $share) { item in
                    ActivityView(items: item.urls)
                        .presentationDetents([.medium, .large])
                        .ignoresSafeArea()
                }
                Color.clear.alert("Rename Version", isPresented: Binding(
                    get: { renaming != nil },
                    set: { if !$0 { renaming = nil } }
                )) {
                    TextField("Name", text: $renameText)
                    Button("Save") {
                        if let v = renaming {
                            _ = store.updateVersion(v.id, for: shot.id, name: renameText)
                            reloadVersions()
                        }
                        renaming = nil
                    }
                    Button("Cancel", role: .cancel) { renaming = nil }
                }
            }
        }
        .tint(.tan)
        .preferredColorScheme(.dark)
        .onAppear { reloadVersions() }
    }

    // MARK: Toolbar

    @ToolbarContentBuilder
    private var toolbar: some ToolbarContent {
        ToolbarItem(placement: .topBarLeading) {
            if selecting {
                Button("Cancel") {
                    withAnimation(.snappy(duration: 0.2)) { selecting = false }
                    selectedIDs = []
                }
                .accessibilityIdentifier("versions.cancelSelect")
            } else {
                Button("Done") { dismiss() }
                    .fontWeight(.semibold)
                    .accessibilityIdentifier("versions.done")
            }
        }
        ToolbarItem(placement: .principal) {
            Picker("Mode", selection: $mode) {
                ForEach(Mode.allCases) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented)
            .frame(width: 170)
            .accessibilityIdentifier("versions.mode")
        }
        ToolbarItem(placement: .topBarTrailing) {
            if selecting {
                Button(selectedIDs.count == entries.count ? "Deselect All" : "Select All") {
                    selectedIDs = selectedIDs.count == entries.count ? [] : Set(entries.map(\.id))
                }
                .accessibilityIdentifier("versions.selectAll")
            } else {
                HStack(spacing: 12) {
                    if entries.count > 1 {
                        Button("Select") {
                            mode = .compare
                            withAnimation(.snappy(duration: 0.2)) { selecting = true }
                        }
                        .accessibilityIdentifier("versions.select")
                    }
                    Menu {
                        Button {
                            openEditor(.newVersion(baseRecipe: activeEntry.recipe))
                        } label: { Label("Edit New Copy…", systemImage: "slider.horizontal.3") }
                        .accessibilityIdentifier("versions.addCopy")
                        Button {
                            showLookPicker = true
                        } label: { Label("From Look…", systemImage: "camera.filters") }
                        .accessibilityIdentifier("versions.addLook")
                        if let copied = EditClipboard.recipe {
                            Button {
                                addVersion(from: copied.look(appliedTo: store.recipe(for: shot.id)))
                            } label: { Label("From Copied Grade", systemImage: "doc.on.clipboard") }
                            .accessibilityIdentifier("versions.addCopied")
                        }
                    } label: {
                        Image(systemName: "plus")
                            .font(.system(size: 16, weight: .semibold))
                            .frame(width: 34, height: 34)
                            .contentShape(Rectangle())
                    }
                    .disabled(working || editPending)
                    .accessibilityIdentifier("versions.add")
                    .accessibilityLabel("Add version")
                }
            }
        }
    }

    // MARK: Compare Grid (2, 3, 4+ versions)

    private var compareGrid: some View {
        let all = entries
        let colCount = VersionCompareLayout.columns(count: all.count, sideways: sideways)
        let columns = Array(repeating: GridItem(.flexible(), spacing: 8), count: colCount)
        return ScrollView {
            LazyVGrid(columns: columns, spacing: 8) {
                ForEach(all) { entry in
                    VersionCard(
                        shot: liveShot,
                        entry: entry,
                        store: store,
                        tall: all.count == 2 && !sideways,
                        selecting: selecting,
                        isSelected: selectedIDs.contains(entry.id),
                        onTap: {
                            if selecting {
                                if selectedIDs.contains(entry.id) { selectedIDs.remove(entry.id) }
                                else { selectedIDs.insert(entry.id) }
                                Haptics.selectionChanged()
                            } else {
                                activeID = entry.id
                                withAnimation(.snappy(duration: 0.2)) { mode = .swipe }
                            }
                        },
                        menu: { entryMenu(entry) }
                    )
                }
            }
            .padding(10)

            if all.count == 1 {
                VStack(spacing: 10) {
                    Text("No alternate versions yet")
                        .font(.subheadline.weight(.semibold))
                    Text("Tap + to branch another edit or try a different look side by side — without duplicating the RAW.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 28)
                    HStack(spacing: 12) {
                        Button {
                            openEditor(.newVersion(baseRecipe: all[0].recipe))
                        } label: {
                            Label("Edit Copy", systemImage: "slider.horizontal.3")
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundStyle(.black)
                                .padding(.horizontal, 14).frame(minHeight: 44)
                                .background(Color.tan, in: Capsule())
                                .contentShape(Capsule())
                        }
                        .buttonStyle(PressScaleStyle())
                        Button { showLookPicker = true } label: {
                            Label("Try Look", systemImage: "camera.filters")
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 14).frame(minHeight: 44)
                                .background(Color.white.opacity(0.14), in: Capsule())
                                .contentShape(Capsule())
                        }
                        .buttonStyle(PressScaleStyle())
                    }
                    .padding(.top, 4)
                }
                .padding(.top, 20)
            }
        }
    }

    // MARK: Swipe Pager

    private var swipePager: some View {
        TabView(selection: $activeID) {
            ForEach(entries) { entry in
                VersionImageView(shot: liveShot, entry: entry, store: store, maxSide: 1800)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .padding(.horizontal, 4)
                    .tag(entry.id)
            }
        }
        .tabViewStyle(.page(indexDisplayMode: .never))
    }

    private var swipeBottomBar: some View {
        let current = activeEntry
        return VStack(spacing: 10) {
            // Version pills for fast A ↔ B ↔ C ↔ D comparison.
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(entries) { entry in
                        let selected = entry.id == current.id
                        Button {
                            Haptics.selectionChanged()
                            withAnimation(.snappy(duration: 0.2)) { activeID = entry.id }
                        } label: {
                            HStack(spacing: 4) {
                                if entry.isMain {
                                    Image(systemName: "star.fill").font(.system(size: 9))
                                }
                                Text(entry.name)
                                    .font(.system(size: 13, weight: .semibold))
                                    .lineLimit(1)
                            }
                            .foregroundStyle(selected ? .black : .white)
                            .padding(.horizontal, 12).frame(minHeight: 36)
                            .background(selected ? Color.tan : Color.white.opacity(0.14), in: Capsule())
                            .frame(minHeight: 44)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("versions.pill.\(entry.id)")
                    }
                }
                .padding(.horizontal, 16)
            }

            HStack(spacing: 16) {
                Button {
                    openEditor(current.version.map { .version($0) } ?? .main)
                } label: {
                    Label("Edit", systemImage: "slider.horizontal.3")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 14).frame(minHeight: 44)
                        .background(Color.white.opacity(0.14), in: Capsule())
                        .contentShape(Capsule())
                }
                .buttonStyle(PressScaleStyle())
                .disabled(working || editPending)
                .accessibilityIdentifier("versions.edit")

                if let v = current.version {
                    Button { promote(v) } label: {
                        Label("Make Main", systemImage: "star")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(Color.tan)
                            .padding(.horizontal, 12).frame(minHeight: 44)
                            .background(Color.white.opacity(0.12), in: Capsule())
                            .contentShape(Capsule())
                    }
                    .buttonStyle(PressScaleStyle())
                    .disabled(working)
                    .accessibilityIdentifier("versions.makeMain")
                }

                Spacer()

                Menu {
                    entryMenu(current)
                } label: {
                    Image(systemName: "ellipsis")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(width: 40, height: 40)
                        .background(Color.white.opacity(0.14), in: Circle())
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .disabled(working)
                .accessibilityIdentifier("versions.entryMore")

                Button { export([current]) } label: {
                    Image(systemName: "square.and.arrow.down")
                        .font(.system(size: 16, weight: .bold))
                        .foregroundStyle(.black)
                        .frame(width: 44, height: 44)
                        .background(Color.tan, in: Circle())
                }
                .buttonStyle(PressScaleStyle())
                .contextMenu {
                    Button { export([current]) } label: { Label("Save to Photos", systemImage: "square.and.arrow.down") }
                    Button { export([current], format: .jpeg) } label: { Label("Save as JPEG", systemImage: "doc.richtext") }
                    Button { albumExport = AlbumExportBox(entries: [current]) } label: { Label("Save to Album…", systemImage: "rectangle.stack.badge.plus") }
                }
                .disabled(working)
                .accessibilityIdentifier("versions.export")
            }
            .padding(.horizontal, 16)
        }
        .padding(.vertical, 8)
        .background(.bar)
    }

    // MARK: Batch Selection Bar

    private var selectionBar: some View {
        HStack(spacing: 20) {
            Text(selectedIDs.count == 1 ? "1 edit" : "\(selectedIDs.count) edits")
                .font(.system(size: 13)).foregroundStyle(.secondary)
            Spacer()
            Button { export(selectedEntries) } label: { Image(systemName: "square.and.arrow.down") }
                .contextMenu {
                    Button { export(selectedEntries) } label: { Label("Save to Photos", systemImage: "square.and.arrow.down") }
                    Button { export(selectedEntries, format: .jpeg) } label: { Label("Save as JPEG", systemImage: "doc.richtext") }
                    Button { albumExport = AlbumExportBox(entries: selectedEntries) } label: { Label("Save to Album…", systemImage: "rectangle.stack.badge.plus") }
                }
                .accessibilityIdentifier("versions.batchExport")
            Button { albumExport = AlbumExportBox(entries: selectedEntries) } label: { Image(systemName: "rectangle.stack.badge.plus") }
                .accessibilityIdentifier("versions.batchAlbum")
            Button { shareEntries(selectedEntries) } label: { Image(systemName: "square.and.arrow.up") }
                .accessibilityIdentifier("versions.batchShare")
            Button(role: .destructive) { deleteSelectedVersions() } label: { Image(systemName: "trash") }
                .tint(.red)
                .disabled(!selectedEntries.contains { !$0.isMain })
                .accessibilityIdentifier("versions.batchDelete")
        }
        .font(.system(size: 19))
        .disabled(selectedIDs.isEmpty || working)
        .padding(.horizontal, 20).padding(.vertical, 12)
        .background(.bar)
    }

    // MARK: Per-Entry Menu & Actions

    @ViewBuilder
    private func entryMenu(_ entry: Entry) -> some View {
        Button {
            openEditor(entry.version.map { .version($0) } ?? .main)
        } label: { Label("Edit", systemImage: "slider.horizontal.3") }
        Button {
            openEditor(.newVersion(baseRecipe: entry.recipe))
        } label: { Label("Duplicate & Edit…", systemImage: "plus.square.on.square") }
        if let v = entry.version {
            Button { promote(v) } label: { Label("Make Main", systemImage: "star") }
            Button {
                renameText = v.name
                renaming = v
            } label: { Label("Rename…", systemImage: "pencil") }
        }
        Divider()
        Button { export([entry]) } label: { Label("Save to Photos", systemImage: "square.and.arrow.down") }
        Button { export([entry], format: .jpeg) } label: { Label("Save as JPEG", systemImage: "doc.richtext") }
        Button { albumExport = AlbumExportBox(entries: [entry]) } label: { Label("Save to Album…", systemImage: "rectangle.stack.badge.plus") }
        Button { shareEntries([entry]) } label: { Label("Share…", systemImage: "square.and.arrow.up") }
        Button {
            EditClipboard.recipe = entry.recipe
            flash("Grade copied")
        } label: { Label("Copy Grade", systemImage: "doc.on.doc") }
        if let v = entry.version {
            Divider()
            Button(role: .destructive) { delete(v) } label: { Label("Delete Version", systemImage: "trash") }
        }
    }

    @ViewBuilder
    private func editorView(for target: EditorTarget) -> some View {
        let onSetDefault: (EditRecipe) -> Void = { grade in
            camera.update {
                $0.defaultGrade = grade
                if grade.look == nil || Look.named(grade.look) != nil { $0.captureLook = grade.look }
            }
        }
        switch target.kind {
        case .main:
            EditorView(shot: liveShot, store: store, defaultGrade: camera.settings.savedDefaultGrade,
                       editBadge: "MAIN", onSetDefault: onSetDefault) { msg in
                flash(msg)
            }
        case .version(let v):
            EditorView(shot: liveShot, store: store, defaultGrade: camera.settings.savedDefaultGrade,
                       initialRecipe: v.recipe, editBadge: v.name.uppercased(),
                       onCommit: { updated in
                           store.updateVersion(v.id, for: shot.id, recipe: updated) != nil
                       },
                       onSetDefault: onSetDefault) { msg in
                flash(msg)
            }
        case .newVersion(let base):
            EditorView(shot: liveShot, store: store, defaultGrade: camera.settings.savedDefaultGrade,
                       initialRecipe: base, editBadge: "NEW VERSION", saveUnchanged: true,
                       onCommit: { created in
                           guard let saved = store.addVersion(for: shot.id, recipe: created) else { return false }
                           activeID = saved.id.uuidString
                           return true
                       },
                       onSetDefault: onSetDefault) { _ in
                flash("Version saved")
            }
        }
    }

    private func openEditor(_ target: EditorTarget.Kind) {
        guard editorTarget == nil, !editPending else { return }
        let turnFirst = ScreenOrientation.isSideways
        ScreenOrientation.screen = .editor
        guard turnFirst else {
            editorTarget = EditorTarget(kind: target)
            return
        }
        editPending = true
        DispatchQueue.main.asyncAfter(deadline: .now() + ScreenOrientation.turnUpright) {
            editPending = false
            guard ScreenOrientation.screen == .editor else { return }
            editorTarget = EditorTarget(kind: target)
        }
    }

    private func reloadVersions() {
        versions = store.versions(for: shot.id)
        if !entries.contains(where: { $0.id == activeID }) { activeID = "main" }
        selectedIDs.formIntersection(entries.map(\.id))
    }

    private func addLookVersion(_ look: Look) {
        let base = store.recipe(for: shot.id).withLook(look)
        addVersion(from: base, name: look.name)
    }

    private func addVersion(from recipe: EditRecipe, name: String? = nil) {
        guard let added = store.addVersion(for: shot.id, recipe: recipe, name: name) else {
            flash("Couldn't save version")
            return
        }
        Haptics.success()
        reloadVersions()
        activeID = added.id.uuidString
        flash("Added “\(added.name)”")
    }

    private func promote(_ v: EditVersion) {
        guard store.promoteVersionToMain(v.id, for: shot.id) else {
            flash("Couldn't update Main")
            return
        }
        Haptics.success()
        reloadVersions()
        activeID = "main"
        flash("Set as Main (old Main kept as version)")
    }

    private func delete(_ v: EditVersion) {
        guard let removed = store.deleteVersion(v.id, for: shot.id) else { return }
        Haptics.impact(.light)
        reloadVersions()
        flash("Deleted “\(removed.name)”", undoDelete: removed)
    }

    private func deleteSelectedVersions() {
        let toDelete = selectedEntries.compactMap(\.version)
        guard !toDelete.isEmpty else { return }
        for v in toDelete { _ = store.deleteVersion(v.id, for: shot.id) }
        Haptics.impact(.medium)
        selectedIDs = []
        selecting = false
        reloadVersions()
        flash(toDelete.count == 1 ? "Deleted 1 version" : "Deleted \(toDelete.count) versions")
    }

    private func export(_ list: [Entry], to album: PhotoLibrary.AlbumTarget? = nil, format: ShotExportFormat? = nil) {
        guard !list.isEmpty else { return }
        var options = ShotExporter.Options(camera.settings)
        if let format { options.format = format }
        let items = list.map { ShotExporter.Item(shot: liveShot, recipe: $0.recipe, label: $0.isMain ? nil : $0.name) }
        working = true
        Task {
            do {
                let n = try await ShotExporter.exportToPhotos(items, store: store, options: options, album: album) { done, total in
                    progress = BatchProgress(verb: "Exporting", done: done, total: total)
                }
                Haptics.success()
                let dest = album.map { "“\($0.title)”" } ?? "Photos"
                flash(n == 1 ? "Saved to \(dest)" : "\(n) saved to \(dest)")
                selecting = false
                selectedIDs = []
            } catch {
                flash("Couldn't save: \(error.localizedDescription)")
            }
            working = false
            progress = nil
        }
    }

    private func shareEntries(_ list: [Entry]) {
        guard !list.isEmpty else { return }
        let items = list.map { ShotExporter.Item(shot: liveShot, recipe: $0.recipe, label: $0.isMain ? nil : $0.name) }
        working = true
        Task {
            let urls = await ShotExporter.shareFiles(items, store: store, options: .init(camera.settings)) { done, total in
                progress = BatchProgress(verb: "Preparing", done: done, total: total)
            }
            working = false
            progress = nil
            if !urls.isEmpty { share = ShareItem(urls: urls) }
        }
    }

    private func flash(_ text: String, undoDelete: EditVersion? = nil) {
        let id = UUID()
        withAnimation { notice = (id, text, undoDelete) }
        Task {
            try? await Task.sleep(for: .seconds(undoDelete != nil ? 4 : 2.2))
            if notice?.id == id { withAnimation { notice = nil } }
        }
    }

    private struct AlbumExportBox: Identifiable {
        let id = UUID()
        let entries: [Entry]
    }
}

private struct VersionCard<MenuContent: View>: View {
    let shot: Shot
    let entry: VersionCompareView.Entry
    let store: ShotStore
    let tall: Bool
    let selecting: Bool
    let isSelected: Bool
    let onTap: () -> Void
    @ViewBuilder let menu: () -> MenuContent

    var body: some View {
        VStack(spacing: 0) {
            ZStack(alignment: .topTrailing) {
                VersionImageView(shot: shot, entry: entry, store: store, maxSide: tall ? 1400 : 900)
                    .frame(maxWidth: .infinity)
                    .frame(height: tall ? 290 : 210)
                    .clipped()
                    .background(Color(white: 0.1))

                if selecting {
                    Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                        .font(.system(size: 22, weight: .semibold))
                        .symbolRenderingMode(.palette)
                        .foregroundStyle(isSelected ? Color.black : Color.white,
                                         isSelected ? Color.tan : Color.black.opacity(0.45))
                        .padding(8)
                }
            }
            .contentShape(Rectangle())
            .onTapGesture(perform: onTap)

            HStack(spacing: 6) {
                VStack(alignment: .leading, spacing: 1) {
                    HStack(spacing: 4) {
                        if entry.isMain {
                            Image(systemName: "star.fill")
                                .font(.system(size: 9))
                                .foregroundStyle(Color.tan)
                        }
                        Text(entry.name)
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(.white)
                            .lineLimit(1)
                    }
                    Text(entry.lookSubtitle)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 4)
                if !selecting {
                    Menu {
                        menu()
                    } label: {
                        Image(systemName: "ellipsis")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(.white.opacity(0.85))
                            .frame(width: 36, height: 36)
                            .contentShape(Rectangle())
                    }
                }
            }
            .padding(.horizontal, 10).padding(.vertical, 6)
            .background(Color(white: 0.12))
        }
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .stroke(isSelected ? Color.tan : Color.white.opacity(0.1), lineWidth: isSelected ? 2 : 1)
        )
        .accessibilityIdentifier("versions.card.\(entry.id)")
    }
}

private struct VersionImageView: View {
    let shot: Shot
    let entry: VersionCompareView.Entry
    let store: ShotStore
    let maxSide: CGFloat

    @State private var image: UIImage?
    @State private var loadedKey: String?

    private var cacheKey: String { "\(shot.id.uuidString)-\(entry.id)-\(entry.revision)" }

    var body: some View {
        ZStack {
            if let image {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFit()
            } else {
                ProgressView().tint(.white)
            }
        }
        .task(id: cacheKey) {
            if loadedKey == cacheKey, image != nil { return }
            switch entry.kind {
            case .main:
                if let cached = store.cachedImage(shot, .preview) {
                    image = cached
                    loadedKey = cacheKey
                } else if let loaded = await store.image(shot, .preview) {
                    image = loaded
                    loadedKey = cacheKey
                }
            case .version(let v):
                if let cached = store.cachedVersionPreview(shotID: shot.id, versionID: v.id, revision: v.revision) {
                    image = cached
                    loadedKey = cacheKey
                } else if let loaded = await store.versionPreview(shot: shot, version: v, maxSide: maxSide) {
                    image = loaded
                    loadedKey = cacheKey
                }
            }
        }
    }
}
