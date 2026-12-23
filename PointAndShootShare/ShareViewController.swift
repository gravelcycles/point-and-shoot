import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// "Point & Shoot" in the share sheet of Photos or Files: copies each shared RAW into the
/// App Group inbox, which the app imports the next time it comes to the front. Photos sends
/// the RAW only with Options → All Photos Data on (otherwise it sends the JPEG/HEIF).
@objc(ShareViewController)
final class ShareViewController: UIViewController {
    private let model = ShareModel()

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .clear
        let host = UIHostingController(rootView: ShareCard(model: model) { [weak self] in self?.finish() })
        host.view.backgroundColor = .clear
        addChild(host)
        host.view.frame = view.bounds
        host.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(host.view)
        host.didMove(toParent: self)

        let providers = (extensionContext?.inputItems as? [NSExtensionItem] ?? [])
            .flatMap { $0.attachments ?? [] }
        Task { @MainActor in
            let result = await ShareReceiver.save(providers) { done in self.model.state = .saving(done, providers.count) }
            model.state = .done(result)
            if result.saved > 0, result.failed == 0 {
                try? await Task.sleep(for: .seconds(1.6))
                finish()
            }
        }
    }

    private func finish() {
        extensionContext?.completeRequest(returningItems: nil)
    }
}

@MainActor @Observable
final class ShareModel {
    enum State { case saving(Int, Int), done(ShareReceiver.Result) }
    var state: State = .saving(0, 0)
}

enum ShareReceiver {
    struct Result: Equatable {
        var saved = 0
        var notRAW = 0
        var failed = 0
    }

    /// Copies every RAW among `providers` into the inbox. A RAW+JPEG pair shared with All
    /// Photos Data arrives as two files: the RAW is kept and the JPEG ignored.
    static func save(_ providers: [NSItemProvider], progress: @MainActor (Int) -> Void) async -> Result {
        var result = Result()
        guard let inbox = ShareInbox.folder else {
            result.failed = max(providers.count, 1)
            return result
        }
        try? FileManager.default.createDirectory(at: inbox, withIntermediateDirectories: true)
        for (index, provider) in providers.enumerated() {
            await progress(index)
            if let type = provider.registeredTypeIdentifiers.first(where: ShareInbox.isRAW(typeIdentifier:)) {
                if await copy(provider, type: type, into: inbox) { result.saved += 1 } else { result.failed += 1 }
            } else if provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier),
                      let url = await fileURL(provider), ShareInbox.isRAW(fileName: url.lastPathComponent) {
                if place(url, named: ShareInbox.inboxName(suggested: url.lastPathComponent, typeIdentifier: nil),
                         in: inbox) { result.saved += 1 } else { result.failed += 1 }
            } else {
                result.notRAW += 1
            }
        }
        return result
    }

    private static func copy(_ provider: NSItemProvider, type: String, into inbox: URL) async -> Bool {
        let name = ShareInbox.inboxName(suggested: provider.suggestedName, typeIdentifier: type)
        return await withCheckedContinuation { cont in
            _ = provider.loadFileRepresentation(forTypeIdentifier: type) { url, _ in
                // The file exists only during this callback.
                cont.resume(returning: url.map { place($0, named: name, in: inbox) } ?? false)
            }
        }
    }

    private static func fileURL(_ provider: NSItemProvider) async -> URL? {
        await withCheckedContinuation { cont in
            provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier) { item, _ in
                cont.resume(returning: (item as? URL) ?? (item as? Data).flatMap { URL(dataRepresentation: $0, relativeTo: nil) })
            }
        }
    }

    /// Copies under a hidden name, then renames, so the app never imports a half-written file.
    private static func place(_ source: URL, named name: String, in inbox: URL) -> Bool {
        let access = source.startAccessingSecurityScopedResource()
        defer { if access { source.stopAccessingSecurityScopedResource() } }
        let partial = inbox.appendingPathComponent("." + name)
        do {
            try? FileManager.default.removeItem(at: partial)
            try FileManager.default.copyItem(at: source, to: partial)
            try FileManager.default.moveItem(at: partial, to: inbox.appendingPathComponent(name))
            return true
        } catch {
            try? FileManager.default.removeItem(at: partial)
            return false
        }
    }
}

private struct ShareCard: View {
    let model: ShareModel
    let done: () -> Void

    var body: some View {
        VStack(spacing: 14) {
            switch model.state {
            case .saving(let count, let total):
                ProgressView().tint(.white)
                Text(total > 1 ? "Adding \(count + 1) of \(total)…" : "Adding…")
                    .font(.headline)
            case .done(let r):
                Image(systemName: r.saved > 0 ? "checkmark.circle.fill" : "exclamationmark.circle")
                    .font(.system(size: 36))
                    .foregroundStyle(r.saved > 0 ? Color(red: 0.84, green: 0.69, blue: 0.48) : .white)
                Text(title(r)).font(.headline).multilineTextAlignment(.center)
                if let detail = detail(r) {
                    Text(detail).font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.center)
                }
                Button("Done", action: done)
                    .font(.headline)
                    .frame(maxWidth: .infinity, minHeight: 44)
                    .contentShape(Rectangle())
                    .accessibilityIdentifier("share.done")
            }
        }
        .padding(24)
        .frame(maxWidth: 340)
        .background(.black.opacity(0.92), in: RoundedRectangle(cornerRadius: 22))
        .foregroundStyle(.white)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.black.opacity(0.35).ignoresSafeArea())
        .preferredColorScheme(.dark)
    }

    private func title(_ r: ShareReceiver.Result) -> String {
        if r.saved > 0 { return r.saved == 1 ? "Added 1 RAW" : "Added \(r.saved) RAWs" }
        return r.failed > 0 ? "Couldn't add that" : "No RAW came through"
    }

    private func detail(_ r: ShareReceiver.Result) -> String? {
        if r.saved > 0 {
            return r.failed > 0 ? "\(r.failed) couldn't be read. The rest are in Point & Shoot."
                                : "They'll be in Point & Shoot when you open it."
        }
        if r.failed > 0 { return "The file couldn't be read. Try sharing it again." }
        return "In Photos, tap Options at the top of the share sheet, turn on All Photos Data, then share again."
    }
}
