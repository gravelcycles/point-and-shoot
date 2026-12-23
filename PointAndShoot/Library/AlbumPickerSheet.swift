import SwiftUI
import UIKit

/// Picks an existing Photos album or creates a new one for saving rendered exports, with a
/// quick HEIF/JPEG toggle prefilled from Preferences. Reused across Viewer, Grid, Versions
/// Compare, and Batch Try-Grade.
struct AlbumPickerSheet: View {
    let count: Int
    @State private var format: ShotExportFormat
    let onSave: (_ target: PhotoLibrary.AlbumTarget, _ format: ShotExportFormat) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var newName = ""
    @State private var albums: [PhotoLibrary.AlbumInfo] = []
    @State private var loading = true
    @State private var accessDenied = false
    @State private var loadError: String?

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

                Section("New Album") {
                    HStack(spacing: 12) {
                        TextField("Album name", text: $newName)
                            .textInputAutocapitalization(.words)
                            .submitLabel(.done)
                            .onSubmit { createAndSave() }
                            .accessibilityIdentifier("albumPicker.newName")
                        Button("Create & Save") { createAndSave() }
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(trimmedNewName.isEmpty ? Color.secondary : Color.tan)
                            .disabled(trimmedNewName.isEmpty)
                            .frame(minHeight: 44)
                            .contentShape(Rectangle())
                            .accessibilityIdentifier("albumPicker.create")
                    }
                }

                Section("Your Albums") {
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
                        ForEach(albums) { album in
                            Button {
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
                            .accessibilityIdentifier("albumPicker.album")
                        }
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

    private func createAndSave() {
        let name = trimmedNewName
        guard !name.isEmpty else { return }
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
        } catch PhotoLibraryError.notAuthorized {
            accessDenied = true
        } catch {
            loadError = error.localizedDescription
        }
        loading = false
    }
}
