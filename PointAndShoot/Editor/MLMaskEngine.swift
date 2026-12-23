import CoreImage
import CoreML
import CryptoKit
import CoreVideo
import Darwin.Mach
import Foundation
import Observation
#if canImport(UIKit)
import UIKit
#endif

/// Emits structured `[perf] mlperf ...` lines into Diagnostics so log-collection scripts can
/// aggregate per-model latencies, memory footprints, and thermal/Low-Power-Mode impact over time.
enum MLMetrics {
    static func memoryFootprintMB() -> Int {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size) / 4
        let kr = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        guard kr == KERN_SUCCESS else { return 0 }
        return Int(info.phys_footprint / (1024 * 1024))
    }

    static var thermalLabel: String {
        switch ProcessInfo.processInfo.thermalState {
        case .nominal: "nominal"
        case .fair: "fair"
        case .serious: "serious"
        case .critical: "critical"
        @unknown default: "unknown"
        }
    }

    static func record(op: String, model: String, ms: Int, ok: Bool = true, extra: String = "") {
        let lpm = ProcessInfo.processInfo.isLowPowerModeEnabled ? 1 : 0
        let mem = memoryFootprintMB()
        let suffix = extra.isEmpty ? "" : " \(extra)"
        Diag.log(.perf, "mlperf op=\(op) model=\(model) ms=\(ms) ok=\(ok ? 1 : 0) thermal=\(thermalLabel) lpm=\(lpm) mem_mb=\(mem)\(suffix)")
    }
}

/// On-device CoreML segmentation & depth models downloaded on demand from Apple's official
/// Apache-2.0 HuggingFace repositories into `Application Support/MLModels/`.
enum MLModelID: String, CaseIterable, Identifiable, Sendable {
    case sam2Tiny
    case depthAnythingV2

    var id: String { rawValue }

    var title: String {
        switch self {
        case .sam2Tiny: "SAM 2.1 Tiny"
        case .depthAnythingV2: "Depth Anything V2"
        }
    }

    var subtitle: String {
        switch self {
        case .sam2Tiny: "Semantic Tap & Box object/surface segmentation (Meta/Apple CoreML)"
        case .depthAnythingV2: "Monocular AI depth map for Depth masks & edge barriers (Apple CoreML)"
        }
    }

    var sizeLabel: String {
        switch self {
        case .sam2Tiny: "~80 MB"
        case .depthAnythingV2: "~25 MB"
        }
    }

    /// Free disk headroom needed during download + CoreML compilation before temp cleanup.
    var requiredFreeBytes: Int64 {
        switch self {
        case .sam2Tiny: 260 * 1024 * 1024
        case .depthAnythingV2: 90 * 1024 * 1024
        }
    }

    var repoID: String {
        switch self {
        case .sam2Tiny: "apple/coreml-sam2.1-tiny"
        case .depthAnythingV2: "apple/coreml-depth-anything-v2-small"
        }
    }

    /// Package basenames (without `.mlpackage` / `.mlmodelc`).
    var packageNames: [String] {
        switch self {
        case .sam2Tiny:
            [
                "SAM2_1TinyImageEncoderFLOAT16",
                "SAM2_1TinyPromptEncoderFLOAT16",
                "SAM2_1TinyMaskDecoderFLOAT16",
            ]
        case .depthAnythingV2:
            ["DepthAnythingV2SmallF16P8"]
        }
    }

    /// Exact relative file paths inside each `.mlpackage` on HuggingFace.
    static let packageSubpaths = [
        "Manifest.json",
        "Data/com.apple.CoreML/model.mlmodel",
        "Data/com.apple.CoreML/weights/weight.bin",
    ]

    /// The repository commit every download comes from. `main` moves: a new upload there would
    /// silently change (or break) the masks of every later install. Change it together with
    /// `sha256` below.
    var revision: String {
        switch self {
        case .sam2Tiny: "39ae0a8a83e5e6cd196e804bf7cccc5f8171f306"
        case .depthAnythingV2: "cfef6f6f2a70783dedc0bfae40cecbc2052285d3"
        }
    }

    /// SHA-256 of every downloaded file at `revision`, by "<package>.mlpackage/<subpath>": the
    /// Git LFS ids Hugging Face lists for the model and weights, and the Manifest.json hashed
    /// from the file. A download that doesn't match is never compiled.
    static let sha256: [String: String] = [
        "SAM2_1TinyImageEncoderFLOAT16.mlpackage/Manifest.json": "dd72aa75e3f2f92d0653696bf4d8350d87690d92b116b34912fe640f2b116e08",
        "SAM2_1TinyImageEncoderFLOAT16.mlpackage/Data/com.apple.CoreML/model.mlmodel": "6cbc50301ee3ff4a9366083f9647e1f06762759542d8dd0fac394ebc3682cce7",
        "SAM2_1TinyImageEncoderFLOAT16.mlpackage/Data/com.apple.CoreML/weights/weight.bin": "eab96eb8ff35720c79eedc0cac2a4ef32d685f9c994c39736027078528c48a97",
        "SAM2_1TinyPromptEncoderFLOAT16.mlpackage/Manifest.json": "0c0f9b80f0445017dac52f81e93aeb50b9c2c9918708c882df4a65671fda2bd4",
        "SAM2_1TinyPromptEncoderFLOAT16.mlpackage/Data/com.apple.CoreML/model.mlmodel": "3a83c167d8bd63e80f86349a78c2ab0527ce97eca1f848a4ce57fe5351241fa3",
        "SAM2_1TinyPromptEncoderFLOAT16.mlpackage/Data/com.apple.CoreML/weights/weight.bin": "af466cf28ef8838f409c2bfd8cc0049b9efbf9db335d60a57dbfc5160af883f2",
        "SAM2_1TinyMaskDecoderFLOAT16.mlpackage/Manifest.json": "dc6121b61ac560498080d55f9d5fb293cdb305f942a85adb5b71dc8e9d14a8aa",
        "SAM2_1TinyMaskDecoderFLOAT16.mlpackage/Data/com.apple.CoreML/model.mlmodel": "4601f302d4c6936e15de3a22089c2afe1fa009ef703f82147ff829b4be677577",
        "SAM2_1TinyMaskDecoderFLOAT16.mlpackage/Data/com.apple.CoreML/weights/weight.bin": "f5a8635981199fa1199007ed6798c61a326288548b74553b3c2ddb932fcdc8de",
        "DepthAnythingV2SmallF16P8.mlpackage/Manifest.json": "5530317f2a7c4318b34efd9855694480a78122d8be89e703278b0f7b9337dbdc",
        "DepthAnythingV2SmallF16P8.mlpackage/Data/com.apple.CoreML/model.mlmodel": "da3f4c6a8be93a439b1bc56ba57074c09f270b3d28052d798bc106d1259e5a1d",
        "DepthAnythingV2SmallF16P8.mlpackage/Data/com.apple.CoreML/weights/weight.bin": "660a57cf7becfeac080a9bb02a263be59fd57b5c4d17ff8912833bc8b6edae04",
    ]

    /// The file's SHA-256 in lowercase hex, read in 1 MB pieces (the weights are up to 67 MB).
    static func sha256Hex(of url: URL) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        var hasher = SHA256()
        while let chunk = try? handle.read(upToCount: 1 << 20), !chunk.isEmpty {
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}

/// Thread-safe on-disk model registry for compiled `.mlmodelc` bundles.
enum MLModelStorage {
    private static let installedLock = NSLock()
    nonisolated(unsafe) private static var installedCache: [String: Bool] = [:]

    /// Optional override used by offline benchmark/eval tests so pre-downloaded models in a
    /// local directory can be tested without duplicating 105 MB into the app container.
    nonisolated(unsafe) static var overrideModelsDirectory: URL? = nil {
        didSet { invalidateInstalledCache() }
    }

    static func invalidateInstalledCache() {
        installedLock.lock()
        installedCache.removeAll()
        installedLock.unlock()
    }

    static var baseDirectory: URL {
        if let override = overrideModelsDirectory { return override }
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return support.appendingPathComponent("MLModels", isDirectory: true)
    }

    static func modelDirectory(for id: MLModelID) -> URL {
        baseDirectory.appendingPathComponent(id.rawValue, isDirectory: true)
    }

    static func compiledURL(for id: MLModelID, package: String) -> URL {
        modelDirectory(for: id).appendingPathComponent("\(package).mlmodelc", isDirectory: true)
    }

    static func rawPackageURL(for id: MLModelID, package: String) -> URL {
        modelDirectory(for: id).appendingPathComponent("\(package).mlpackage", isDirectory: true)
    }

    static func isInstalled(_ id: MLModelID) -> Bool {
        let cacheKey = "\(baseDirectory.path)|\(id.rawValue)"
        installedLock.lock()
        if let hit = installedCache[cacheKey] {
            installedLock.unlock()
            return hit
        }
        installedLock.unlock()
        let fm = FileManager.default
        let installed = id.packageNames.allSatisfy { pkg in
            fm.fileExists(atPath: compiledURL(for: id, package: pkg).path)
                || fm.fileExists(atPath: rawPackageURL(for: id, package: pkg).path)
        }
        installedLock.lock()
        installedCache[cacheKey] = installed
        installedLock.unlock()
        return installed
    }

    /// Total bytes on disk for an installed model (0 if not installed).
    static func installedSizeBytes(_ id: MLModelID) -> Int64 {
        let dir = modelDirectory(for: id)
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(at: dir, includingPropertiesForKeys: [.fileSizeKey],
                                             options: [.skipsHiddenFiles]) else { return 0 }
        var total: Int64 = 0
        for case let url as URL in enumerator {
            if let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize {
                total += Int64(size)
            }
        }
        return total
    }

    static func excludeFromBackup(_ url: URL) {
        var mutable = url
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? mutable.setResourceValues(values)
    }

    static func availableDiskBytes() -> Int64? {
        let dir = baseDirectory.deletingLastPathComponent()
        let vals = try? dir.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey,
                                                     .volumeAvailableCapacityKey])
        if let important = vals?.volumeAvailableCapacityForImportantUsage, important > 0 { return important }
        if let cap = vals?.volumeAvailableCapacity, cap > 0 { return Int64(cap) }
        return nil
    }

    /// Returns a compiled `.mlmodelc` URL, compiling a raw `.mlpackage` in-place once if needed.
    static func ensureCompiledURL(for id: MLModelID, package: String) throws -> URL {
        let compiled = compiledURL(for: id, package: package)
        let fm = FileManager.default
        if fm.fileExists(atPath: compiled.path) { return compiled }
        let raw = rawPackageURL(for: id, package: package)
        guard fm.fileExists(atPath: raw.path) else {
            throw NSError(domain: "MLModelStorage", code: 404,
                          userInfo: [NSLocalizedDescriptionKey: "\(id.title) model files are not downloaded."])
        }
        let tempCompiled = try MLModel.compileModel(at: raw)
        try? fm.createDirectory(at: modelDirectory(for: id), withIntermediateDirectories: true)
        excludeFromBackup(baseDirectory)
        if fm.fileExists(atPath: compiled.path) { try? fm.removeItem(at: compiled) }
        try fm.moveItem(at: tempCompiled, to: compiled)
        return compiled
    }

    static func remove(_ id: MLModelID) {
        let dir = modelDirectory(for: id)
        try? FileManager.default.removeItem(at: dir)
        invalidateInstalledCache()
    }
}

// MARK: - On-Device Model Downloader & Status Manager

enum MLModelStatus: Equatable, Sendable {
    case notInstalled
    case downloading(Double)
    case compiling
    case ready
    case failed(String)

    var isReady: Bool { self == .ready }
    var isBusy: Bool {
        switch self {
        case .downloading, .compiling: true
        default: false
        }
    }
}

@MainActor
@Observable
final class MLModelManager {
    static let shared = MLModelManager()

    private(set) var statuses: [MLModelID: MLModelStatus] = [:]
    /// Actual on-disk size labels for installed models (e.g. `"81 MB"`).
    private(set) var installedSizes: [MLModelID: String] = [:]
    /// Last runtime inference/load error per model (cleared on next success or re-download).
    private(set) var runtimeErrors: [MLModelID: String] = [:]
    /// Short user-facing notice when an ML backend falls back at runtime (auto-dismissed by editor).
    private(set) var lastRuntimeNotice: (id: UUID, message: String)? = nil
    @ObservationIgnored private var activeTasks: [MLModelID: Task<Void, Never>] = [:]
    @ObservationIgnored private var memoryObserver: NSObjectProtocol?
    /// Bumped whenever a model finishes downloading or gets deleted so editors refresh masks.
    private(set) var revision = 0

    private init() {
        refreshStatuses()
        #if canImport(UIKit) && !APP_EXTENSION
        memoryObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification,
            object: nil,
            queue: .main
        ) { _ in
            EditPipeline.context.clearCaches()
            MLMaskRuntime.unloadAll(reason: "iOS memory warning")
            MaskEngine.handleMemoryWarning()
        }
        #endif
    }

    func status(for id: MLModelID) -> MLModelStatus {
        statuses[id] ?? (MLModelStorage.isInstalled(id) ? .ready : .notInstalled)
    }

    func refreshStatuses() {
        for id in MLModelID.allCases {
            if activeTasks[id] == nil {
                let installed = MLModelStorage.isInstalled(id)
                statuses[id] = installed ? .ready : .notInstalled
                if installed {
                    let bytes = MLModelStorage.installedSizeBytes(id)
                    installedSizes[id] = bytes > 0
                        ? ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
                        : id.sizeLabel
                } else {
                    installedSizes[id] = nil
                }
            }
        }
    }

    func recordRuntimeError(_ id: MLModelID, message: String) {
        runtimeErrors[id] = message
        lastRuntimeNotice = (UUID(), message)
    }

    func clearRuntimeError(_ id: MLModelID) {
        runtimeErrors[id] = nil
    }

    func dismissNotice() {
        lastRuntimeNotice = nil
    }

    func download(_ id: MLModelID) {
        guard activeTasks[id] == nil else { return }
        runtimeErrors[id] = nil

        if let free = MLModelStorage.availableDiskBytes(), free < id.requiredFreeBytes {
            let needMB = id.requiredFreeBytes / (1024 * 1024)
            let msg = "Not enough free storage (needs at least \(needMB) MB free to install \(id.title))."
            statuses[id] = .failed(msg)
            Diag.error(.editor, "ML model download blocked (low disk): \(msg)")
            return
        }

        statuses[id] = .downloading(0.01)
        activeTasks[id] = Task {
            do {
                try await Self.downloadAndCompile(id) { [weak self] progress in
                    Task { @MainActor in
                        self?.statuses[id] = .downloading(progress)
                    }
                } onCompiling: { [weak self] in
                    Task { @MainActor in
                        self?.statuses[id] = .compiling
                    }
                }
                MLMaskRuntime.unload(id)
                runtimeErrors[id] = nil
                statuses[id] = .ready
                refreshStatuses()
                revision &+= 1
                Diag.log(.editor, "ML model ready: \(id.title) (\(installedSizes[id] ?? id.sizeLabel))")
            } catch is CancellationError {
                statuses[id] = MLModelStorage.isInstalled(id) ? .ready : .notInstalled
            } catch {
                let friendly = Self.friendlyError(error, model: id)
                statuses[id] = .failed(friendly)
                Diag.error(.editor, "ML model download failed (\(id.title)): \(friendly)", error)
            }
            activeTasks[id] = nil
        }
    }

    func cancel(_ id: MLModelID) {
        activeTasks[id]?.cancel()
        activeTasks[id] = nil
        statuses[id] = MLModelStorage.isInstalled(id) ? .ready : .notInstalled
    }

    func delete(_ id: MLModelID) {
        cancel(id)
        MLMaskRuntime.unload(id)
        MLModelStorage.remove(id)
        runtimeErrors[id] = nil
        installedSizes[id] = nil
        statuses[id] = .notInstalled
        revision &+= 1
        Diag.log(.editor, "ML model removed: \(id.title)")
    }

    nonisolated private static func friendlyError(_ error: Error, model: MLModelID) -> String {
        if let urlErr = error as? URLError {
            switch urlErr.code {
            case .notConnectedToInternet, .networkConnectionLost, .dataNotAllowed:
                return "No internet connection. Connect to Wi-Fi or cellular and retry."
            case .timedOut:
                return "Download timed out. Check your connection and retry."
            case .cannotFindHost, .cannotConnectToHost, .dnsLookupFailed:
                return "Couldn't reach HuggingFace servers. Try again in a moment."
            default:
                break
            }
        }
        let ns = error as NSError
        if ns.domain == NSCocoaErrorDomain && ns.code == NSFileWriteOutOfSpaceError {
            return "iPhone storage is full — free up space and retry \(model.title)."
        }
        return error.localizedDescription
    }

    nonisolated private static func downloadAndCompile(
        _ id: MLModelID,
        onProgress: @escaping @Sendable (Double) -> Void,
        onCompiling: @escaping @Sendable () -> Void
    ) async throws {
        let fm = FileManager.default
        let staging = fm.temporaryDirectory.appendingPathComponent("ml-\(id.rawValue)-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: staging, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: staging) }

        var items: [(pkg: String, subpath: String, url: URL)] = []
        for pkg in id.packageNames {
            for sub in MLModelID.packageSubpaths {
                let urlStr = "https://huggingface.co/\(id.repoID)/resolve/\(id.revision)/\(pkg).mlpackage/\(sub)"
                guard let url = URL(string: urlStr) else { continue }
                items.append((pkg, sub, url))
            }
        }
        guard !items.isEmpty else { return }

        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 30
        config.timeoutIntervalForResource = 300
        config.waitsForConnectivity = false
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }

        let weights = items.map { $0.subpath.hasSuffix("weight.bin") ? 10.0 : 0.3 }
        let totalWeight = weights.reduce(0, +)
        var doneWeight = 0.0

        for (index, item) in items.enumerated() {
            try Task.checkCancellation()
            let dst = staging
                .appendingPathComponent("\(item.pkg).mlpackage", isDirectory: true)
                .appendingPathComponent(item.subpath)
            try fm.createDirectory(at: dst.deletingLastPathComponent(), withIntermediateDirectories: true)

            let fileWeight = weights[index]
            let (tmpURL, response) = try await downloadFile(session: session, url: item.url) { fraction in
                let overall = min(0.95, (doneWeight + fileWeight * fraction) / max(totalWeight, 1))
                onProgress(overall)
            }
            if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
                try? fm.removeItem(at: tmpURL)
                throw NSError(domain: "MLModelManager", code: http.statusCode,
                              userInfo: [NSLocalizedDescriptionKey: "Server returned HTTP \(http.statusCode) while fetching \(item.pkg)."])
            }
            // Exactly the file pinned for this model (also catches a truncated download), or
            // nothing: it's compiled and run on the phone next.
            let key = "\(item.pkg).mlpackage/\(item.subpath)"
            guard let expected = MLModelID.sha256[key], MLModelID.sha256Hex(of: tmpURL) == expected else {
                try? fm.removeItem(at: tmpURL)
                throw NSError(domain: "MLModelManager", code: 502,
                              userInfo: [NSLocalizedDescriptionKey: "Downloaded \(item.pkg) didn't match the expected file. Try again."])
            }
            if fm.fileExists(atPath: dst.path) { try? fm.removeItem(at: dst) }
            try fm.moveItem(at: tmpURL, to: dst)
            doneWeight += fileWeight
            onProgress(min(0.95, doneWeight / max(totalWeight, 1)))
        }

        // Compile ALL packages into staging first, then swap into Application Support atomically
        // so cancellation or low memory never leaves a half-installed corrupted model directory.
        onCompiling()
        let compiledStage = staging.appendingPathComponent("compiled", isDirectory: true)
        try fm.createDirectory(at: compiledStage, withIntermediateDirectories: true)

        for pkg in id.packageNames {
            try Task.checkCancellation()
            let pkgURL = staging.appendingPathComponent("\(pkg).mlpackage", isDirectory: true)
            let compiledTemp = try await MLModel.compileModel(at: pkgURL)
            let stagedTarget = compiledStage.appendingPathComponent("\(pkg).mlmodelc", isDirectory: true)
            if fm.fileExists(atPath: stagedTarget.path) { try? fm.removeItem(at: stagedTarget) }
            try fm.moveItem(at: compiledTemp, to: stagedTarget)
            // Immediately free the raw .mlpackage bytes before compiling the next package.
            try? fm.removeItem(at: pkgURL)
        }

        try fm.createDirectory(at: MLModelStorage.baseDirectory, withIntermediateDirectories: true)
        MLModelStorage.excludeFromBackup(MLModelStorage.baseDirectory)

        let finalDir = MLModelStorage.modelDirectory(for: id)
        if fm.fileExists(atPath: finalDir.path) {
            try fm.removeItem(at: finalDir)
        }
        try fm.moveItem(at: compiledStage, to: finalDir)
        MLModelStorage.excludeFromBackup(finalDir)
        MLModelStorage.invalidateInstalledCache()
    }

    nonisolated private static func downloadFile(
        session: URLSession,
        url: URL,
        onProgress: @escaping @Sendable (Double) -> Void
    ) async throws -> (URL, URLResponse) {
        final class Delegate: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
            let onProgress: @Sendable (Double) -> Void
            private let lock = NSLock()
            private var continuation: CheckedContinuation<(URL, URLResponse), Error>?
            private var downloadedURL: URL?

            init(onProgress: @escaping @Sendable (Double) -> Void) {
                self.onProgress = onProgress
            }

            func setContinuation(_ c: CheckedContinuation<(URL, URLResponse), Error>) {
                lock.lock(); continuation = c; lock.unlock()
            }

            private func takeContinuation() -> CheckedContinuation<(URL, URLResponse), Error>? {
                lock.lock()
                let c = continuation
                continuation = nil
                lock.unlock()
                return c
            }

            func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                            didWriteData bytesWritten: Int64, totalBytesWritten: Int64,
                            totalBytesExpectedToWrite: Int64) {
                if totalBytesExpectedToWrite > 0 {
                    onProgress(Double(totalBytesWritten) / Double(totalBytesExpectedToWrite))
                }
            }

            func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                            didFinishDownloadingTo location: URL) {
                let safe = FileManager.default.temporaryDirectory.appendingPathComponent("dl-\(UUID().uuidString)")
                do {
                    try FileManager.default.moveItem(at: location, to: safe)
                    lock.lock(); downloadedURL = safe; lock.unlock()
                } catch {
                    takeContinuation()?.resume(throwing: error)
                }
            }

            func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
                guard let cont = takeContinuation() else { return }
                lock.lock(); let url = downloadedURL; downloadedURL = nil; lock.unlock()
                if let error {
                    if let url { try? FileManager.default.removeItem(at: url) }
                    cont.resume(throwing: error)
                } else if let url, let resp = task.response {
                    cont.resume(returning: (url, resp))
                } else {
                    cont.resume(throwing: URLError(.cannotDecodeContentData))
                }
            }
        }

        let delegate = Delegate(onProgress: onProgress)
        let task = session.downloadTask(with: url)
        task.delegate = delegate
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { cont in
                delegate.setContinuation(cont)
                task.resume()
            }
        } onCancel: {
            task.cancel()
        }
    }
}

// MARK: - CoreML Inference Runtime (SAM 2.1 Tiny & Depth Anything V2 Small)

enum MLMaskRuntime {
    /// Dedicated serial GCD queue for CoreML loading & encoding so heavy ML work NEVER blocks
    /// Swift Concurrency's cooperative thread pool (which `EditSession.load` / "Developing…" needs).
    static let queue = DispatchQueue(label: "io.github.gravelcycles.pointandshoot.ml", qos: .userInitiated)
    /// Dedicated CIContext for CoreML input pixel-buffer preparation (`cacheIntermediates: false`)
    /// so background ML work never contends with `EditPipeline.context` during live editing.
    private static let mlContext = CIContext(mtlDevice: EditPipeline.device, options: [
        .workingColorSpace: CGColorSpace(name: CGColorSpace.sRGB)!,
        .cacheIntermediates: false,
        .name: "ml.mask",
    ])

    private static let stateLock = NSLock()
    /// Serializes model loading so concurrent calls never double-allocate 80+ MB of weights.
    private static let samLoadLock = NSLock()
    private static let depthLoadLock = NSLock()
    private nonisolated(unsafe) static var samEncoder: MLModel?
    private nonisolated(unsafe) static var samPrompt: MLModel?
    private nonisolated(unsafe) static var samDecoder: MLModel?
    private nonisolated(unsafe) static var samDecoderWarmed = false
    private nonisolated(unsafe) static var depthModel: MLModel?

    static var isAnyModelLoaded: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return samEncoder != nil || samPrompt != nil || samDecoder != nil || depthModel != nil
    }

    static var isSAMDecoderWarmed: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return samDecoderWarmed
    }

    fileprivate static func markSAMDecoderWarmed() {
        stateLock.lock()
        samDecoderWarmed = true
        stateLock.unlock()
    }

    static func unload(_ id: MLModelID) {
        stateLock.lock()
        var doomed: [MLModel] = []
        switch id {
        case .sam2Tiny:
            if let e = samEncoder { doomed.append(e) }
            if let p = samPrompt { doomed.append(p) }
            if let d = samDecoder { doomed.append(d) }
            samEncoder = nil; samPrompt = nil; samDecoder = nil
            samDecoderWarmed = false
        case .depthAnythingV2:
            if let m = depthModel { doomed.append(m) }
            depthModel = nil
        }
        stateLock.unlock()
        // Drop MLModel references off the main thread: releasing an ANE-backed model triggers a
        // synchronous XPC unload call into `aned` that can block the UI / trigger 0x8BADF00D.
        if !doomed.isEmpty {
            DispatchQueue.global(qos: .utility).async { _ = doomed.count }
        }
    }

    /// Releases all loaded CoreML model weights from RAM asynchronously off the main thread
    /// (e.g. when closing the editor back to the Camera, or on memory warnings).
    static func unloadAll(reason: String = "editor closed") {
        stateLock.lock()
        var doomed: [MLModel] = []
        if let e = samEncoder { doomed.append(e) }
        if let p = samPrompt { doomed.append(p) }
        if let d = samDecoder { doomed.append(d) }
        if let m = depthModel { doomed.append(m) }
        samEncoder = nil; samPrompt = nil; samDecoder = nil; samDecoderWarmed = false; depthModel = nil
        stateLock.unlock()
        if !doomed.isEmpty {
            Diag.log(.editor, "unloading \(doomed.count) CoreML mask model(s) off-main (\(reason))")
            DispatchQueue.global(qos: .utility).async { _ = doomed.count }
        }
    }

    fileprivate static func reportRuntimeFailure(_ id: MLModelID, summary: String, error: Error? = nil) {
        if let error {
            Diag.error(.editor, "\(id.title): \(summary)", error)
        } else {
            Diag.error(.editor, "\(id.title): \(summary)")
        }
        Task { @MainActor in
            MLModelManager.shared.recordRuntimeError(id, message: summary)
        }
    }

    fileprivate static func reportRuntimeSuccess(_ id: MLModelID) {
        Task { @MainActor in
            if MLModelManager.shared.runtimeErrors[id] != nil {
                MLModelManager.shared.clearRuntimeError(id)
            }
        }
    }

    /// Loads (and caches) all 3 compiled SAM 2.1 Tiny models, serialized against duplicate loads.
    fileprivate static func loadSAM2() -> (encoder: MLModel, prompt: MLModel, decoder: MLModel)? {
        stateLock.lock()
        if let e = samEncoder, let p = samPrompt, let d = samDecoder {
            stateLock.unlock()
            return (e, p, d)
        }
        stateLock.unlock()

        samLoadLock.lock()
        defer { samLoadLock.unlock() }

        stateLock.lock()
        if let e = samEncoder, let p = samPrompt, let d = samDecoder {
            stateLock.unlock()
            return (e, p, d)
        }
        stateLock.unlock()

        guard MLModelStorage.isInstalled(.sam2Tiny) else { return nil }
        let start = Date()
        do {
            // Compute-unit routing verified on Apple Silicon & iPhone 12 Pro (A14):
            // - ImageEncoder MUST run on .cpuOnly (Apple AMX/BNNS):
            //     * .all / .cpuAndNeuralEngine hangs A14's `MILCompilerForANE` daemon indefinitely
            //       while AOT-compiling the 1024×1024 ViT graph.
            //     * .cpuAndGPU hits Metal's 32 KB threadgroup memory assertion in 1024×1024 SDPA.
            //     * .cpuOnly loads immediately (~0.4–1 s) with zero ANE compile and zero Metal crash.
            // - PromptEncoder & MaskDecoder are tiny and run on .cpuAndGPU (~15–40 ms) on device
            //   (falling back cleanly to .cpuOnly on Simulator).
            let encCfg = MLModelConfiguration()
            let decCfg = MLModelConfiguration()
            encCfg.computeUnits = .cpuOnly
            #if targetEnvironment(simulator)
            decCfg.computeUnits = .cpuOnly
            #else
            decCfg.computeUnits = .cpuAndGPU
            #endif
            let pkgs = MLModelID.sam2Tiny.packageNames
            let eURL = try MLModelStorage.ensureCompiledURL(for: .sam2Tiny, package: pkgs[0])
            let pURL = try MLModelStorage.ensureCompiledURL(for: .sam2Tiny, package: pkgs[1])
            let dURL = try MLModelStorage.ensureCompiledURL(for: .sam2Tiny, package: pkgs[2])
            let e = try MLModel(contentsOf: eURL, configuration: encCfg)
            let p = try MLModel(contentsOf: pURL, configuration: decCfg)
            let d = try MLModel(contentsOf: dURL, configuration: decCfg)

            stateLock.lock()
            samEncoder = e; samPrompt = p; samDecoder = d
            stateLock.unlock()
            let ms = Int(Date().timeIntervalSince(start) * 1000)
            Diag.log(.editor, String(format: "SAM 2.1 Tiny loaded in %ld ms (encoder=CPU/AMX, decoder=GPU)", ms))
            MLMetrics.record(op: "sam2_load", model: "SAM2.1Tiny", ms: ms, ok: true, extra: "cu=cpu_gpu")
            return (e, p, d)
        } catch {
            let ms = Int(Date().timeIntervalSince(start) * 1000)
            MLMetrics.record(op: "sam2_load", model: "SAM2.1Tiny", ms: ms, ok: false, extra: "cu=cpu_gpu")
            reportRuntimeFailure(.sam2Tiny,
                                 summary: "SAM 2.1 failed to load — using Classic Edge. Re-download in Mask Engines if this persists.",
                                 error: error)
            return nil
        }
    }

    /// Loads (and caches) compiled Depth Anything V2 Small, serialized against duplicate loads.
    fileprivate static func loadDepthAnything() -> MLModel? {
        stateLock.lock()
        if let m = depthModel {
            stateLock.unlock()
            return m
        }
        stateLock.unlock()

        depthLoadLock.lock()
        defer { depthLoadLock.unlock() }

        stateLock.lock()
        if let m = depthModel {
            stateLock.unlock()
            return m
        }
        stateLock.unlock()

        guard MLModelStorage.isInstalled(.depthAnythingV2) else { return nil }
        let start = Date()
        do {
            // Depth Anything V2 Small (DINOv2 ViT-Small, 518×392) MUST run on .cpuOnly (Apple AMX/BNNS):
            //   * .all hangs A14's MILCompilerForANE daemon under thermal/LPM load (also deadlocking
            //     CoreML's internal loader lock for SAM 2 and wedging BakeQueue on Save).
            //   * .cpuAndGPU runs ~90× slower (~12.7 s) on Metal ViT attention ops.
            //   * .cpuOnly loads cleanly and predicts in ~140–250 ms with zero ANE/GPU contention.
            let cfg = MLModelConfiguration()
            cfg.computeUnits = .cpuOnly
            let pkg = MLModelID.depthAnythingV2.packageNames[0]
            let url = try MLModelStorage.ensureCompiledURL(for: .depthAnythingV2, package: pkg)
            let m = try MLModel(contentsOf: url, configuration: cfg)
            stateLock.lock()
            depthModel = m
            stateLock.unlock()
            let ms = Int(Date().timeIntervalSince(start) * 1000)
            Diag.log(.editor, String(format: "Depth Anything V2 loaded in %ld ms (CPU/AMX)", ms))
            MLMetrics.record(op: "depth_load", model: "DepthAnythingV2", ms: ms, ok: true, extra: "cu=cpu")
            return m
        } catch {
            let ms = Int(Date().timeIntervalSince(start) * 1000)
            MLMetrics.record(op: "depth_load", model: "DepthAnythingV2", ms: ms, ok: false, extra: "cu=cpu")
            reportRuntimeFailure(.depthAnythingV2,
                                 summary: "Depth Anything V2 failed to load — re-download in Mask Engines if this persists.",
                                 error: error)
            return nil
        }
    }

    /// Renders `image` stretched cleanly to `width × height` in sRGB BGRA8 `CVPixelBuffer`.
    fileprivate static func makePixelBuffer(from image: CIImage, width: Int, height: Int) -> CVPixelBuffer? {
        let e = image.extent
        guard e.width > 1, e.height > 1, !e.isInfinite else { return nil }
        var buffer: CVPixelBuffer?
        let attrs: [CFString: Any] = [
            kCVPixelBufferCGImageCompatibilityKey: true,
            kCVPixelBufferCGBitmapContextCompatibilityKey: true,
            kCVPixelBufferMetalCompatibilityKey: true,
        ]
        guard CVPixelBufferCreate(kCFAllocatorDefault, width, height, kCVPixelFormatType_32BGRA,
                                  attrs as CFDictionary, &buffer) == kCVReturnSuccess,
              let pb = buffer else { return nil }
        let t = CGAffineTransform(translationX: -e.minX, y: -e.minY)
            .concatenating(CGAffineTransform(scaleX: CGFloat(width) / e.width, y: CGFloat(height) / e.height))
        let bounds = CGRect(x: 0, y: 0, width: width, height: height)
        let scaled = image.clampedToExtent().transformed(by: t).cropped(to: bounds)
        mlContext.render(scaled, to: pb, bounds: bounds,
                         colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!)
        return pb
    }

    /// Safely copies a 2D slice `[0, sliceIdx, 0..<h, 0..<w]` out of a 4D `MLMultiArray` using
    /// `MLShapedArray` (handles IOSurface-backed CoreML multi-arrays cleanly across Float16/Float32).
    fileprivate static func readSlice4D(_ array: MLMultiArray, slice: Int, h: Int, w: Int) -> [Float] {
        let count = h * w
        var out = [Float](repeating: 0, count: count)
        switch array.dataType {
        case .float16:
            let shaped = MLShapedArray<Float16>(array)
            let scalars = shaped[0, slice].scalars
            let n = min(count, scalars.count)
            for i in 0..<n { out[i] = Float(scalars[i]) }
        case .float32:
            let shaped = MLShapedArray<Float>(array)
            let scalars = shaped[0, slice].scalars
            let n = min(count, scalars.count)
            for i in 0..<n { out[i] = scalars[i] }
        case .double:
            let shaped = MLShapedArray<Double>(array)
            let scalars = shaped[0, slice].scalars
            let n = min(count, scalars.count)
            for i in 0..<n { out[i] = Float(scalars[i]) }
        default:
            for j in 0..<h {
                let row = j * w
                for i in 0..<w {
                    out[row + i] = array[[0, NSNumber(value: slice), NSNumber(value: j), NSNumber(value: i)]].floatValue
                }
            }
        }
        return out
    }

    /// Safely reads a single value from an `MLMultiArray` using `withUnsafeBytes`.
    fileprivate static func readFloat(_ array: MLMultiArray, indices: [Int]) -> Float {
        let strides = array.strides
        var offset = 0
        for (i, idx) in indices.enumerated() {
            offset += idx * strides[i].intValue
        }
        let dtype = array.dataType
        return array.withUnsafeBytes { rawBuf in
            guard let basePtr = rawBuf.baseAddress else { return 0 }
            switch dtype {
            case .float16:
                return Float(basePtr.assumingMemoryBound(to: Float16.self)[offset])
            case .float32:
                return basePtr.assumingMemoryBound(to: Float.self)[offset]
            case .double:
                return Float(basePtr.assumingMemoryBound(to: Double.self)[offset])
            case .int32:
                return Float(basePtr.assumingMemoryBound(to: Int32.self)[offset])
            @unknown default:
                return array[offset].floatValue
            }
        }
    }
}

// MARK: - Depth Anything V2 Runner

enum DepthAnythingRunner {
    /// Runs Depth Anything V2 Small on `image`, returning a percentile-normalized `width × height`
    /// depth grid (`0 = farthest background / sky`, `1 = closest foreground`), row-major from top.
    static func predict(from image: CIImage, width: Int, height: Int) -> [Float]? {
        guard let model = MLMaskRuntime.loadDepthAnything() else { return nil }
        let start = Date()
        let inputName = model.modelDescription.inputDescriptionsByName.keys.first ?? "image"
        let constraint = model.modelDescription.inputDescriptionsByName[inputName]?.imageConstraint
        let inW = constraint?.pixelsWide ?? 518
        let inH = constraint?.pixelsHigh ?? 392
        guard let pb = MLMaskRuntime.makePixelBuffer(from: image, width: inW, height: inH) else {
            MLMaskRuntime.reportRuntimeFailure(.depthAnythingV2, summary: "Couldn't prepare photo buffer for Depth AI.")
            return nil
        }

        do {
            let input = try MLDictionaryFeatureProvider(dictionary: [inputName: MLFeatureValue(pixelBuffer: pb)])
            let out = try model.prediction(from: input)
            let outName = model.modelDescription.outputDescriptionsByName.keys.first ?? "depth"
            guard let feat = out.featureValue(for: outName) else {
                MLMaskRuntime.reportRuntimeFailure(.depthAnythingV2, summary: "Depth Anything V2 returned an unexpected output.")
                return nil
            }

            let raw: [Float]
            if let depthPB = feat.imageBufferValue {
                if let direct = readDepthPixelBuffer(depthPB, dstW: width, dstH: height) {
                    raw = direct
                } else {
                    let ci = CIImage(cvPixelBuffer: depthPB, options: [.colorSpace: NSNull()])
                    guard let rendered = renderFloatChannel(ci, width: width, height: height) else { return nil }
                    raw = rendered
                }
            } else if let arr = feat.multiArrayValue {
                raw = resampleMultiArray(arr, dstW: width, dstH: height)
            } else {
                return nil
            }
            let normalized = normalizeDepth(raw, invert: false)
            MLMaskRuntime.reportRuntimeSuccess(.depthAnythingV2)
            let ms = Int(Date().timeIntervalSince(start) * 1000)
            Diag.log(.editor, String(format: "Depth Anything V2 predicted in %ld ms (%ld×%ld → %ld×%ld)",
                                     ms, inW, inH, width, height))
            MLMetrics.record(op: "depth_predict", model: "DepthAnythingV2", ms: ms, ok: true,
                             extra: "size=\(inW)x\(inH)->\(width)x\(height)")
            return normalized
        } catch {
            let ms = Int(Date().timeIntervalSince(start) * 1000)
            MLMetrics.record(op: "depth_predict", model: "DepthAnythingV2", ms: ms, ok: false)
            MLMaskRuntime.reportRuntimeFailure(.depthAnythingV2,
                                               summary: "Depth Anything V2 failed on this photo — try again or toggle off in Mask Engines.",
                                               error: error)
            return nil
        }
    }

    /// Percentile-normalizes raw depth/disparity values to `0…1` (`1 = near`, `0 = far`).
    static func normalizeDepth(_ raw: [Float], invert: Bool) -> [Float] {
        guard !raw.isEmpty else { return [] }
        var finite = raw.filter(\.isFinite)
        guard !finite.isEmpty else { return [Float](repeating: 0, count: raw.count) }
        finite.sort()
        let lo = finite[Int(Double(finite.count - 1) * 0.01)]
        let hi = finite[Int(Double(finite.count - 1) * 0.99)]
        let span = max(hi - lo, 1e-5)
        return raw.map { v in
            let safe = v.isFinite ? v : lo
            let n = min(max((safe - lo) / span, 0), 1)
            return invert ? (1 - n) : n
        }
    }

    private static func readDepthPixelBuffer(_ pb: CVPixelBuffer, dstW: Int, dstH: Int) -> [Float]? {
        CVPixelBufferLockBaseAddress(pb, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
        guard let ptr = CVPixelBufferGetBaseAddress(pb) else { return nil }
        let srcW = CVPixelBufferGetWidth(pb)
        let srcH = CVPixelBufferGetHeight(pb)
        let bpr = CVPixelBufferGetBytesPerRow(pb)
        guard srcW > 0, srcH > 0 else { return nil }
        let fmt = CVPixelBufferGetPixelFormatType(pb)
        var src = [Float](repeating: 0, count: srcW * srcH)
        switch fmt {
        case kCVPixelFormatType_OneComponent16Half, kCVPixelFormatType_DepthFloat16, kCVPixelFormatType_DisparityFloat16:
            for j in 0..<srcH {
                let row = ptr.advanced(by: j * bpr).assumingMemoryBound(to: Float16.self)
                let dstRow = j * srcW
                for i in 0..<srcW { src[dstRow + i] = Float(row[i]) }
            }
        case kCVPixelFormatType_OneComponent32Float, kCVPixelFormatType_DepthFloat32, kCVPixelFormatType_DisparityFloat32:
            for j in 0..<srcH {
                let row = ptr.advanced(by: j * bpr).assumingMemoryBound(to: Float.self)
                let dstRow = j * srcW
                for i in 0..<srcW { src[dstRow + i] = row[i] }
            }
        case kCVPixelFormatType_OneComponent8:
            for j in 0..<srcH {
                let row = ptr.advanced(by: j * bpr).assumingMemoryBound(to: UInt8.self)
                let dstRow = j * srcW
                for i in 0..<srcW { src[dstRow + i] = Float(row[i]) / 255.0 }
            }
        default:
            return nil
        }
        return (srcW == dstW && srcH == dstH) ? src : MaskEngine.bilinearUpsample(src, srcW: srcW, srcH: srcH, dstW: dstW, dstH: dstH)
    }

    private static func renderFloatChannel(_ image: CIImage, width: Int, height: Int) -> [Float]? {
        let me = image.extent
        guard me.width > 0, me.height > 0, !me.isInfinite else { return nil }
        let sx = CGFloat(width) / me.width, sy = CGFloat(height) / me.height
        let scaled = image.clampedToExtent()
            .transformed(by: CGAffineTransform(translationX: -me.minX, y: -me.minY)
                .concatenating(CGAffineTransform(scaleX: sx, y: sy)))
        let bounds = CGRect(x: 0, y: 0, width: width, height: height)
        var px = [Float](repeating: 0, count: width * height * 4)
        EditPipeline.context.render(scaled.cropped(to: bounds), toBitmap: &px, rowBytes: width * 16,
                                    bounds: bounds, format: .RGBAf, colorSpace: nil)
        var out = [Float](repeating: 0, count: width * height)
        for i in out.indices { out[i] = px[4 * i] }
        return out
    }

    private static func resampleMultiArray(_ arr: MLMultiArray, dstW: Int, dstH: Int) -> [Float] {
        let shape = arr.shape.map(\.intValue)
        guard shape.count >= 2 else { return [Float](repeating: 0, count: dstW * dstH) }
        let srcH = shape[shape.count - 2]
        let srcW = shape[shape.count - 1]
        var out = [Float](repeating: 0, count: dstW * dstH)
        let prefix = Array(repeating: 0, count: max(0, shape.count - 2))
        for j in 0..<dstH {
            let sy = min(srcH - 1, max(0, Int((Double(j) + 0.5) / Double(dstH) * Double(srcH))))
            let row = j * dstW
            for i in 0..<dstW {
                let sx = min(srcW - 1, max(0, Int((Double(i) + 0.5) / Double(dstW) * Double(srcW))))
                out[row + i] = MLMaskRuntime.readFloat(arr, indices: prefix + [sy, sx])
            }
        }
        return out
    }
}

// MARK: - SAM 2.1 Tiny Per-Shot Session

/// Lazily encodes a shot's `1024×1024` image embedding once (off the main thread via `prewarm`),
/// releases its source image reference immediately to save RAM, and answers interactive `Tap`,
/// `Swipe`, and `Box` prompts in ~15–35 ms on device.
final class SAM2Session: @unchecked Sendable {
    private struct PromptKey: Hashable {
        struct Item: Hashable {
            let x: Int
            let y: Int
            let label: Int32
        }
        let items: [Item]
        init(_ prompts: [(point: MaskPoint, label: Int32)]) {
            self.items = prompts.map {
                Item(x: Int(($0.point.x * 2000).rounded()),
                     y: Int(($0.point.y * 2000).rounded()),
                     label: $0.label)
            }
        }
    }

    private struct DecodedMaskSet {
        let mw: Int
        let mh: Int
        let candidates: [(idx: Int, score: Float, area: Float, logits: [Float])]
    }

    private let lock = NSLock()
    private let encodeLock = NSLock()
    private let predictLock = NSLock()
    private var sourceImage: CIImage?
    private var encodedFeatures: MLFeatureProvider?
    private var encodeFailed = false
    private var encodedScaleW: Float = 1024
    private var encodedScaleH: Float = 1024
    /// Caches raw 256×256 decoded candidate logits keyed by prompt points+labels so dragging
    /// Range (`tolerance`) or Tighten/Grow (`expand`) applies the scalar logitBias in <1 ms
    /// without re-running CoreML PromptEncoder + MaskDecoder (~80 ms/tick) on the main thread.
    private var decodedCache: [PromptKey: DecodedMaskSet] = [:]
    private var decodedCacheOrder: [PromptKey] = []

    init(sourceImage: CIImage) {
        self.sourceImage = sourceImage
    }

    var isEncoded: Bool {
        lock.lock()
        defer { lock.unlock() }
        return encodedFeatures != nil
    }

    /// True only once BOTH the 1024×1024 image embedding is encoded AND the Metal PromptEncoder
    /// + MaskDecoder shaders have been warmed up off the main thread.
    var isReady: Bool {
        isEncoded && MLMaskRuntime.isSAMDecoderWarmed
    }

    var hasFailed: Bool {
        lock.lock()
        defer { lock.unlock() }
        return encodeFailed
    }

    /// Pre-encodes the shot's `1024×1024` SAM 2.1 embedding and warms up the Metal prompt/mask
    /// decoder shaders synchronously (call on `MLMaskRuntime.queue`) so the first interactive
    /// decode never stalls the main thread compiling MPSGraph pipelines.
    /// Releases `sourceImage` as soon as encoding finishes.
    @discardableResult
    func prewarm() -> Bool {
        guard let models = MLMaskRuntime.loadSAM2() else { return false }
        guard ensureEncoded(encoder: models.encoder) != nil else { return false }
        if !MLMaskRuntime.isSAMDecoderWarmed {
            let warmed = predict(prompts: [(MaskPoint(x: 0.5, y: 0.5), 1)], expand: 0,
                                 width: 32, height: 32, allowBlockingEncode: true, isWarmup: true) != nil
            if warmed {
                MLMaskRuntime.markSAMDecoderWarmed()
            }
        }
        return isReady
    }

    /// Async wrapper running on `MLMaskRuntime.queue` so Swift Concurrency's cooperative thread
    /// pool is NEVER blocked during 1024×1024 SAM 2 encoding or Metal shader warmup.
    func prewarmAsync() async -> Bool {
        if isReady { return true }
        if hasFailed { return false }
        return await withCheckedContinuation { cont in
            MLMaskRuntime.queue.async { [weak self] in
                cont.resume(returning: self?.prewarm() ?? false)
            }
        }
    }

    private func ensureEncoded(encoder: MLModel) -> MLFeatureProvider? {
        lock.lock()
        if let f = encodedFeatures { lock.unlock(); return f }
        if encodeFailed { lock.unlock(); return nil }
        lock.unlock()

        encodeLock.lock()
        defer { encodeLock.unlock() }

        lock.lock()
        if let f = encodedFeatures { lock.unlock(); return f }
        if encodeFailed { lock.unlock(); return nil }
        guard let image = sourceImage else { lock.unlock(); return nil }
        lock.unlock()

        let start = Date()
        let inName = encoder.modelDescription.inputDescriptionsByName.keys.first ?? "image"
        let constraint = encoder.modelDescription.inputDescriptionsByName[inName]?.imageConstraint
        let sideW = constraint?.pixelsWide ?? 1024
        let sideH = constraint?.pixelsHigh ?? 1024
        guard let pb = MLMaskRuntime.makePixelBuffer(from: image, width: sideW, height: sideH) else {
            lock.lock(); encodeFailed = true; lock.unlock()
            MLMaskRuntime.reportRuntimeFailure(.sam2Tiny, summary: "Couldn't prepare photo buffer for SAM 2.1 — using Classic Edge.")
            return nil
        }
        do {
            let input = try MLDictionaryFeatureProvider(dictionary: [inName: MLFeatureValue(pixelBuffer: pb)])
            let out = try encoder.prediction(from: input)
            lock.lock()
            encodedFeatures = out
            encodedScaleW = Float(sideW)
            encodedScaleH = Float(sideH)
            // Drop reference to the source CIImage/RAW graph immediately to minimize RAM footprint.
            sourceImage = nil
            lock.unlock()
            MLMaskRuntime.reportRuntimeSuccess(.sam2Tiny)
            let ms = Int(Date().timeIntervalSince(start) * 1000)
            Diag.log(.editor, String(format: "SAM 2.1 image encoded in %ld ms (%ld×%ld)", ms, sideW, sideH))
            MLMetrics.record(op: "sam2_encode", model: "SAM2.1Tiny", ms: ms, ok: true, extra: "size=\(sideW)x\(sideH)")
            return out
        } catch {
            lock.lock(); encodeFailed = true; lock.unlock()
            let ms = Int(Date().timeIntervalSince(start) * 1000)
            MLMetrics.record(op: "sam2_encode", model: "SAM2.1Tiny", ms: ms, ok: false)
            MLMaskRuntime.reportRuntimeFailure(.sam2Tiny,
                                               summary: "SAM 2.1 couldn't encode this photo — using Classic Edge.",
                                               error: error)
            return nil
        }
    }

    /// Predicts a `0…1` float mask at `width × height` for normalized prompt points/boxes.
    /// Pass `allowBlockingEncode: false` from main-thread preview paths so un-encoded shots or
    /// cold Metal decoders never freeze the UI (the editor pre-warms both in the background and
    /// swaps SAM 2 in automatically).
    func predict(prompts: [(point: MaskPoint, label: Int32)], expand: Double,
                 width: Int, height: Int, allowBlockingEncode: Bool = true,
                 isWarmup: Bool = false) -> [Float]? {
        guard !prompts.isEmpty else { return nil }
        let promptKey = PromptKey(prompts)

        // Fast path: if these exact prompts were already decoded on this shot, reuse their
        // 3 candidate logit maps directly (0 ms CoreML!) so dragging Range / Tighten-Grow stays 60 FPS.
        if !isWarmup {
            predictLock.lock()
            let cached = decodedCache[promptKey]
            predictLock.unlock()
            if let cached {
                return Self.materialize(cached, expand: expand, width: width, height: height)
            }
        }

        if !allowBlockingEncode && !isReady { return nil }
        guard let models = MLMaskRuntime.loadSAM2() else { return nil }
        guard let encOut = ensureEncoded(encoder: models.encoder) else { return nil }

        predictLock.lock()
        defer { predictLock.unlock() }

        if !isWarmup, let cached = decodedCache[promptKey] {
            return Self.materialize(cached, expand: expand, width: width, height: height)
        }

        let start = Date()
        lock.lock()
        let scaleW = encodedScaleW
        let scaleH = encodedScaleH
        lock.unlock()

        do {
            let count = prompts.count
            let ptsArr = try MLMultiArray(shape: [1, NSNumber(value: count), 2], dataType: .float32)
            let lblArr = try MLMultiArray(shape: [1, NSNumber(value: count)], dataType: .int32)
            ptsArr.withUnsafeMutableBytes { rawBuf, _ in
                guard let base = rawBuf.baseAddress else { return }
                let pPtr = base.assumingMemoryBound(to: Float.self)
                for (i, item) in prompts.enumerated() {
                    pPtr[2 * i]     = min(max(Float(item.point.x) * scaleW, 0), scaleW - 1)
                    pPtr[2 * i + 1] = min(max(Float(item.point.y) * scaleH, 0), scaleH - 1)
                }
            }
            lblArr.withUnsafeMutableBytes { rawBuf, _ in
                guard let base = rawBuf.baseAddress else { return }
                let lPtr = base.assumingMemoryBound(to: Int32.self)
                for (i, item) in prompts.enumerated() {
                    lPtr[i] = item.label
                }
            }

            let promptInput = try MLDictionaryFeatureProvider(dictionary: [
                "points": MLFeatureValue(multiArray: ptsArr),
                "labels": MLFeatureValue(multiArray: lblArr),
            ])
            let promptOut = try models.prompt.prediction(from: promptInput)

            func pickFeature(_ provider: MLFeatureProvider, names: [String]) -> MLFeatureValue? {
                for n in names {
                    if let v = provider.featureValue(for: n) { return v }
                }
                return nil
            }
            let decInputs = models.decoder.modelDescription.inputDescriptionsByName.keys
            var decDict: [String: MLFeatureValue] = [:]
            for key in decInputs {
                switch key {
                case "image_embedding":
                    if let v = pickFeature(encOut, names: ["image_embedding", "image_embeddings"]) { decDict[key] = v }
                case "feats_s0":
                    if let v = pickFeature(encOut, names: ["feats_s0"]) { decDict[key] = v }
                case "feats_s1":
                    if let v = pickFeature(encOut, names: ["feats_s1"]) { decDict[key] = v }
                case "sparse_embedding", "sparse_embeddings":
                    if let v = pickFeature(promptOut, names: ["sparse_embeddings", "sparse_embedding"]) { decDict[key] = v }
                case "dense_embedding", "dense_embeddings":
                    if let v = pickFeature(promptOut, names: ["dense_embeddings", "dense_embedding"]) { decDict[key] = v }
                default:
                    break
                }
            }

            let decOut = try models.decoder.prediction(from: MLDictionaryFeatureProvider(dictionary: decDict))
            guard let masksArr = pickFeature(decOut, names: ["low_res_masks", "masks"])?.multiArrayValue,
                  let scoresArr = pickFeature(decOut, names: ["scores", "iou_predictions"])?.multiArrayValue
            else {
                MLMaskRuntime.reportRuntimeFailure(.sam2Tiny, summary: "SAM 2.1 returned an unexpected mask format — using Classic Edge.")
                return nil
            }

            let shape = masksArr.shape.map(\.intValue)
            guard shape.count == 4 else { return nil }
            let numMasks = shape[1], mh = shape[2], mw = shape[3]
            guard numMasks >= 1, mh > 0, mw > 0 else { return nil }

            var candidates: [(idx: Int, score: Float, area: Float, logits: [Float])] = []
            for m in 0..<numMasks {
                let score = scoresArr.shape.count == 2
                    ? MLMaskRuntime.readFloat(scoresArr, indices: [0, m])
                    : MLMaskRuntime.readFloat(scoresArr, indices: [m])
                let logits = MLMaskRuntime.readSlice4D(masksArr, slice: m, h: mh, w: mw)
                var pos = 0
                for v in logits where v > 0 { pos += 1 }
                candidates.append((m, score, Float(pos) / Float(max(logits.count, 1)), logits))
            }

            let decoded = DecodedMaskSet(mw: mw, mh: mh, candidates: candidates)
            if !isWarmup {
                decodedCache[promptKey] = decoded
                decodedCacheOrder.append(promptKey)
                if decodedCacheOrder.count > 12 {
                    let evicted = decodedCacheOrder.removeFirst()
                    decodedCache.removeValue(forKey: evicted)
                }
            }

            let (chosenIdx, upsampled) = Self.materializeWithChoice(decoded, expand: expand, width: width, height: height)
            MLMaskRuntime.markSAMDecoderWarmed()
            MLMaskRuntime.reportRuntimeSuccess(.sam2Tiny)
            let ms = Int(Date().timeIntervalSince(start) * 1000)
            if isWarmup {
                Diag.log(.editor, String(format: "SAM 2.1 decoder warmed in %ld ms", ms))
                MLMetrics.record(op: "sam2_warmup", model: "SAM2.1Tiny", ms: ms, ok: true)
            } else {
                Diag.log(.editor, String(format: "SAM 2.1 decoded in %ld ms (cand %d, score %.2f, area %.1f%%, prompts %d)",
                                         ms, chosenIdx, candidates[chosenIdx].score, candidates[chosenIdx].area * 100, prompts.count))
                MLMetrics.record(op: "sam2_decode", model: "SAM2.1Tiny", ms: ms, ok: true,
                                 extra: String(format: "prompts=%d score=%.2f", prompts.count, candidates[chosenIdx].score))
            }
            return upsampled
        } catch {
            let ms = Int(Date().timeIntervalSince(start) * 1000)
            MLMetrics.record(op: isWarmup ? "sam2_warmup" : "sam2_decode", model: "SAM2.1Tiny", ms: ms, ok: false)
            MLMaskRuntime.reportRuntimeFailure(.sam2Tiny,
                                               summary: "SAM 2.1 failed to decode this selection — using Classic Edge.",
                                               error: error)
            return nil
        }
    }

    private static func materialize(_ set: DecodedMaskSet, expand: Double, width: Int, height: Int) -> [Float] {
        materializeWithChoice(set, expand: expand, width: width, height: height).mask
    }

    private static func materializeWithChoice(_ set: DecodedMaskSet, expand: Double, width: Int, height: Int) -> (idx: Int, mask: [Float]) {
        let candidates = set.candidates
        let bestScore = candidates.max(by: { $0.score < $1.score })?.idx ?? 0
        let chosenIdx: Int
        let clampedExpand = min(max(expand, -1), 1)
        let confident = candidates.filter { $0.score >= 0.48 }
        if clampedExpand <= -0.42, let tight = confident.min(by: { $0.area < $1.area }) {
            chosenIdx = tight.idx
        } else if clampedExpand >= 0.42, let broad = confident.max(by: { $0.area < $1.area }) {
            chosenIdx = broad.idx
        } else {
            chosenIdx = bestScore
        }

        let logitBias = Float(-clampedExpand) * 1.45
        let chosenLogits = candidates[chosenIdx].logits
        let mw = set.mw, mh = set.mh
        var lowRes = [Float](repeating: 0, count: mw * mh)
        for i in 0..<lowRes.count {
            let logit = chosenLogits[i] - logitBias
            // Steeper sigmoid (2.2 vs 1.35) preserves crisp architectural/subject boundaries
            // instead of smearing a wide grey halo across edges before RGB guided refinement.
            lowRes[i] = 1.0 / (1.0 + exp(-logit * 2.2))
        }
        return (chosenIdx, MaskEngine.bilinearUpsample(lowRes, srcW: mw, srcH: mh, dstW: width, dstH: height))
    }
}
