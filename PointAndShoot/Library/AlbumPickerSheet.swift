import SwiftUI
import UIKit

/// Picks an existing Photos album or creates a new one for saving rendered exports, with a
/// quick HEIF/JPEG toggle prefilled from Preferences. Reused across Viewer, Grid, Versions
/// Compare, and albums. Recent albums come first.
struct AlbumPickerSheet: View {
    let count: Int
    @State private var format: ShotExportFormat
    let onSave: (_ target: PhotoLibrary.AlbumTarget, _ format: ShotExportFormat) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var newName = ""
    @State private var albums: [PhotoLibrary.AlbumInfo] = []
    /// Albums last saved to from here, then those with your newest photos.
    @State private var recent: [PhotoLibrary.AlbumInfo] = []
    @State private var loading = true
    @State private var accessDenied = false
    @State private var loadError: String?
    @State private var picked = false

    init(count: Int, defaultFormat: ShotExportFormat,
         onSave: @escaping (_ target: PhotoLibrary.AlbumTarget, _ format: ShotExportFormat) -> Void) {
        self.count = count
        _format = State(initialValue: defaultFormat)
        self.onSave = onSave
    }

    private var trimmedNewName: String {
        newName.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Picker("Format", selection: $format) {
                        ForEach(ShotExportFormat.allCases) { Text($0.label).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    .accessibilityIdentifier("albumPicker.format")
                } header: {
                    Text(count == 1 ? "Save 1 photo as" : "Save \(count) photos as")
                }

                if !recent.isEmpty {
                    Section("Recent") {
                        ForEach(recent) { albumRow($0, id: "albumPicker.recent") }
                    }
                }

                if !accessDenied {
                    Section("New Album") {
                        HStack(spacing: 12) {
                            TextField("Album name", text: $newName)
                                .textInputAutocapitalization(.words)
                                .submitLabel(.done)
                                .onSubmit { createAndSave() }
                                .accessibilityIdentifier("albumPicker.newName")
                            Button("Create & Save") { createAndSave() }
                                .font(.system(size: 14, weight: .semibold))
                                .foregroundStyle((trimmedNewName.isEmpty || picked) ? Color.secondary : Color.tan)
                                .disabled(trimmedNewName.isEmpty || picked)
                                .frame(minHeight: 44)
                                .contentShape(Rectangle())
                                .accessibilityIdentifier("albumPicker.create")
                        }
                    }
                }

                Section(recent.isEmpty ? "Your Albums" : "All Albums") {
                    if loading {
                        HStack {
                            Spacer()
                            ProgressView().tint(.white)
                            Spacer()
                        }
                    } else if accessDenied {
                        VStack(alignment: .leading, spacing: 10) {
                            Text("Photos access is needed to list and save into albums.")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                            Button("Open Settings") {
                                if let url = URL(string: UIApplication.openSettingsURLString) {
                                    UIApplication.shared.open(url)
                                }
                            }
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(Color.tan)
                            .frame(minHeight: 44)
                            .contentShape(Rectangle())
                        }
                        .padding(.vertical, 4)
                    } else if let loadError {
                        Text(loadError)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    } else if albums.isEmpty {
                        Text("No albums in Photos yet — create one above.")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(albums) { albumRow($0, id: "albumPicker.album") }
                    }
                }
            }
            .navigationTitle("Save to Photos Album")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                        .accessibilityIdentifier("albumPicker.cancel")
                }
            }
            .task { await loadAlbums() }
        }
        .tint(.tan)
        .preferredColorScheme(.dark)
    }

    private func albumRow(_ album: PhotoLibrary.AlbumInfo, id: String) -> some View {
        Button {
            guard !picked else { return }
            picked = true
            Haptics.impact(.light)
            dismiss()
            onSave(.existing(id: album.id, title: album.title), format)
        } label: {
            HStack {
                Image(systemName: "rectangle.stack")
                    .foregroundStyle(Color.tan)
                    .frame(width: 24)
                Text(album.title)
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                Spacer()
                Text("\(album.count)")
                    .font(.footnote.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier(id)
    }

    private func createAndSave() {
        let name = trimmedNewName
        guard !picked, !name.isEmpty else { return }
        picked = true
        Haptics.impact(.light)
        dismiss()
        onSave(.create(title: name), format)
    }

    private func loadAlbums() async {
        loading = true
        accessDenied = false
        loadError = nil
        do {
            albums = try await PhotoLibrary.userAlbums()
            recent = PhotoLibrary.recentAlbums(albums, savedTo: PhotoLibrary.recentAlbumIDs)
        } catch PhotoLibraryError.notAuthorized {
            accessDenied = true
        } catch {
            loadError = error.localizedDescription
        }
        loading = false
    }
}
