import UIKit

/// A photo being imported that's already in the library (the same file or pixels), held in a temporary file until the
/// "Add duplicates?" answer at the end of the import (default: don't add).
struct HeldDuplicate: Equatable, Sendable {
    let file: URL
    let fileExtension: String
    let captured: Date
}

/// A RAW's pixels, sampled: their length and 16 KB at the start, middle and end. Two files
/// with the same pixels match even when their metadata (location, dates, an editor's tags)
/// was rewritten and the file grew or shrank.
struct PixelFingerprint: Equatable {
    let bytes: Int
    let samples: [Data]

    init?(_ data: Data, chunk: Int = 16 * 1024) {
        guard let ranges = DNGPatcher.mainImageRanges(in: data) else { return nil }
        bytes = ranges.reduce(0) { $0 + $1.count }
        let n = min(chunk, bytes)
        // Positions in the pixel stream (all tiles end to end), mapped back into the file.
        samples = Set([0, bytes / 2 - n / 2, bytes - n].map { max(0, $0) }).sorted().map { at in
            var out = Data()
            var skip = at, need = n
            for range in ranges where need > 0 {
                if skip >= range.count { skip -= range.count; continue }
                let take = min(need, range.count - skip)
                let from = data.startIndex + range.lowerBound + skip
                out.append(data[from..<(from + take)])
                need -= take
                skip = 0
            }
            return out
        }
    }
}

extension ShotStore {
    /// The library photo `data` is a copy of. Looked for among photos taken within 2 s of
    /// `captured` or with an original of exactly the same size (cheap: no file is read for
    /// the rest). A match is the same file (start, middle and end bytes), or the same pixels
    /// under different metadata (`PixelFingerprint`). Files are memory-mapped, so a check
    /// reads only the pages it compares.
    func duplicate(of data: Data, captured: Date?) -> Shot? {
        let size = data.count
        var incoming: PixelFingerprint??
        return shots.first { shot in
            let url = originalURL(for: shot)
            let sameSize = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) == size
            let sameTime = captured.map { abs(shot.captured.timeIntervalSince($0)) < 2 } ?? false
            guard sameSize || sameTime,
                  let file = try? Data(contentsOf: url, options: .alwaysMapped) else { return false }
            if sameSize, Self.sampleRanges(size: size).allSatisfy({ file.subdata(in: $0) == data.subdata(in: $0) }) {
                return true
            }
            if incoming == nil { incoming = .some(PixelFingerprint(data)) }
            guard let mine = incoming ?? nil, let theirs = PixelFingerprint(file) else { return false }
            return mine == theirs
        }
    }

    /// Start, middle and end slices of a file of `size` bytes (one range for a small file).
    nonisolated static func sampleRanges(size: Int, chunk: Int = 64 * 1024) -> [Range<Int>] {
        guard size > 3 * chunk else { return [0..<size] }
        let mid = size / 2 - chunk / 2
        return [0..<chunk, mid..<(mid + chunk), (size - chunk)..<size]
    }
}

@MainActor
enum ImportDuplicates {
    private static var folder: URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("ImportDuplicates", isDirectory: true)
    }

    private static func heldURL(_ fileExtension: String) -> URL {
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder.appendingPathComponent("\(UUID().uuidString).\(fileExtension)")
    }

    static func hold(data: Data, fileExtension: String, captured: Date) -> HeldDuplicate? {
        let url = heldURL(fileExtension)
        do { try data.write(to: url) } catch { return nil }
        return HeldDuplicate(file: url, fileExtension: fileExtension, captured: captured)
    }

    static func hold(moving file: URL, captured: Date) -> HeldDuplicate? {
        let ext = file.pathExtension.lowercased()
        let url = heldURL(ext)
        do { try FileManager.default.moveItem(at: file, to: url) } catch { return nil }
        return HeldDuplicate(file: url, fileExtension: ext, captured: captured)
    }

    /// Asks "Add duplicates?" over whatever is on screen (`summary` says what the import did),
    /// then adds them or throws them away. Returns how many were added.
    @discardableResult
    static func resolve(_ held: [HeldDuplicate], summary: String? = nil,
                        store: ShotStore, grade: EditRecipe) async -> Int {
        guard !held.isEmpty else { return 0 }
        let add = await ask(count: held.count, summary: summary)
        var added = 0
        if add { added = await self.add(held, store: store, grade: grade) }
        for item in held { try? FileManager.default.removeItem(at: item.file) }
        Diag.log(.importer, "duplicates: \(held.count) found, \(add ? "added \(added)" : "not added")")
        return added
    }

    static func add(_ held: [HeldDuplicate], store: ShotStore, grade: EditRecipe) async -> Int {
        var added = 0
        for item in held {
            guard let data = try? Data(contentsOf: item.file, options: .mappedIfSafe) else { continue }
            do {
                try await store.add(original: data, fileExtension: item.fileExtension, kind: .imported,
                                    capturePreview: nil, recipe: grade, captured: item.captured)
                added += 1
            } catch {
                Diag.error(.importer, "couldn't add a duplicate", error)
            }
        }
        return added
    }

    static func message(count: Int, summary: String?) -> String {
        let line = count == 1 ? "1 photo is already in Point & Shoot."
                              : "\(count) photos are already in Point & Shoot."
        return [summary, line].compactMap { $0 }.joined(separator: "\n\n")
    }

    private static func ask(count: Int, summary: String?) async -> Bool {
        guard !TestHooks.isUnitTestHost, let top = topViewController(), !(top is UIAlertController) else { return false }
        return await withCheckedContinuation { cont in
            let alert = UIAlertController(title: count == 1 ? "Add Duplicate?" : "Add Duplicates?",
                                          message: message(count: count, summary: summary), preferredStyle: .alert)
            alert.addAction(UIAlertAction(title: count == 1 ? "Add It" : "Add Them", style: .default) { _ in
                cont.resume(returning: true)
            })
            let no = UIAlertAction(title: "Don't Add", style: .cancel) { _ in cont.resume(returning: false) }
            alert.addAction(no)
            alert.preferredAction = no
            alert.view.accessibilityIdentifier = "import.duplicates"
            top.present(alert, animated: true)
        }
    }

    private static func topViewController() -> UIViewController? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let scene = scenes.first { $0.activationState == .foregroundActive } ?? scenes.first
        var top = scene?.windows.first(where: \.isKeyWindow)?.rootViewController ?? scene?.windows.first?.rootViewController
        while let next = top?.presentedViewController, !next.isBeingDismissed { top = next }
        return top
    }
}
