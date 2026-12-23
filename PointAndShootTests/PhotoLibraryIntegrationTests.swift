import CoreImage
import ImageIO
import Photos
import UIKit
import UniformTypeIdentifiers
import XCTest
@testable import PointAndShoot

/// Against the simulator's real Photos library: saving, RAW pairs, the Zero develop and
/// baking a filter. These are the paths that failed on device ("Couldn't save … 3300",
/// a filtered shot showing unfiltered).
///
/// Needs Photos access for the app: CI grants it with `xcrun simctl privacy … grant photos`.
/// Locally, without access, the tests skip; in CI (TEST_RUNNER_CI=1) they fail instead.
final class PhotoLibraryIntegrationTests: XCTestCase {
    override func setUp() async throws {
        let status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        if status != .authorized {
            let inCI = ProcessInfo.processInfo.environment["CI"] != nil
            if inCI { XCTFail("Photos access not granted to the app in CI (status \(status.rawValue))") }
            throw XCTSkip("Photos access not granted; run: xcrun simctl privacy booted grant photos <bundle id>")
        }
    }

    /// The iOS Simulator can't decode RAW (CIRAWFilter gives an empty image, native size
    /// 0×0), so RAW *develop* is only testable on a device. Saving RAW pairs still works here.
    private func skipUnlessRAWDecodes() throws {
        let raw = CIRAWFilter(imageData: TestDNG.make(bayer: true), identifierHint: "com.adobe.raw-image")
        try XCTSkipIf(raw == nil || raw?.nativeSize == .zero,
                      "RAW decoding isn't available in the iOS Simulator; the develop is device-only")
    }

    private func jpeg(width: Int = 64, height: Int = 48) -> Data {
        UIGraphicsImageRenderer(size: CGSize(width: width, height: height), format: {
            let f = UIGraphicsImageRendererFormat(); f.scale = 1; return f
        }()).image { ctx in
            UIColor.orange.setFill(); ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
            UIColor.blue.setFill(); ctx.fill(CGRect(x: 0, y: 0, width: width / 2, height: height / 2))
        }.jpegData(compressionQuality: 0.9)!
    }

    private func asset(_ id: String?, file: StaticString = #filePath, line: UInt = #line) throws -> PHAsset {
        let id = try XCTUnwrap(id, "save returned no asset id", file: file, line: line)
        return try XCTUnwrap(PHAsset.fetchAssets(withLocalIdentifiers: [id], options: nil).firstObject,
                             "saved asset not found", file: file, line: line)
    }

    func testSavePhotoCreatesAnAsset() async throws {
        let id = try await PhotoLibrary.savePhoto(primary: jpeg(), rawCompanion: nil)
        let a = try asset(id)
        XCTAssertEqual(a.mediaType, .image)
        XCTAssertFalse(PhotoLibrary.hasRAW(a))
    }

    func testTestDNGsAreValidRAWs() throws {
        try skipUnlessRAWDecodes()
        for bayer in [true, false] {
            let raw = try XCTUnwrap(CIRAWFilter(imageData: TestDNG.make(bayer: bayer), identifierHint: "com.adobe.raw-image"),
                                    "CIRAWFilter can't read the generated \(bayer ? "Bayer" : "linear") DNG")
            XCTAssertEqual(raw.nativeSize, CGSize(width: 64, height: 48))
        }
    }

    /// The device failure: Photos refused the RAW companion when it was added as Data.
    func testRAWPairSavesAsOneAssetWithARAWResource() async throws {
        let id = try await PhotoLibrary.savePhoto(primary: jpeg(), rawCompanion: TestDNG.make())
        let a = try asset(id)
        let types = PHAssetResource.assetResources(for: a).map(\.type)
        XCTAssertTrue(types.contains(.photo), "resources: \(types.map(\.rawValue))")
        XCTAssertTrue(types.contains(.alternatePhoto), "The DNG wasn't paired: \(types.map(\.rawValue))")
        let utis = PHAssetResource.assetResources(for: a).map(\.uniformTypeIdentifier)
        XCTAssertTrue(PhotoLibrary.hasRAW(a), "RAW not recognised; resource types: \(utis)")
    }

    /// Import RAW: the system picker hands over only a pair's JPEG/HEIF, so the RAW half comes
    /// from the library (the owner's 5× RAW+JPEG from Photos imported as "not RAW").
    func testImportFindsTheRAWHalfOfAPair() async throws {
        let dng = TestDNG.make()
        let saved = try await PhotoLibrary.savePhoto(primary: jpeg(), rawCompanion: dng)
        let id = try XCTUnwrap(saved)
        guard case .found(let data, let ext, _) = await ShotArchive.libraryRAW(assetID: id) else {
            return XCTFail("the RAW half of the pair wasn't found")
        }
        XCTAssertEqual(data, dng)
        XCTAssertEqual(ext, "dng")
    }

    func testImportSkipsAPhotoWithoutARAW() async throws {
        let saved = try await PhotoLibrary.savePhoto(primary: jpeg(), rawCompanion: nil)
        let id = try XCTUnwrap(saved)
        let found = await ShotArchive.libraryRAW(assetID: id)
        XCTAssertEqual(found, .missing)
    }

    /// Archive RAW: the DNG lands in Photos typed as a RAW with a camera-style name, so RAW
    /// importers (Chromagraph's "Import RAW", our own) find it. Saved as untyped bytes,
    /// Chromagraph reported "Import failed".
    func testArchivedRAWIsTypedAsARAW() async throws {
        let when = Date(timeIntervalSince1970: 1_800_000_000)
        let id: String?
        do {
            id = try await PhotoLibrary.saveRAW(TestDNG.make(bayer: true), name: "PS_test", created: when)
        } catch {
            // The simulator can't decode RAW; if its Photos refuses a RAW-only asset for
            // that reason, only the device can check this.
            try skipUnlessRAWDecodes()
            throw error
        }
        let a = try asset(id)
        let resources = PHAssetResource.assetResources(for: a)
        let photo = try XCTUnwrap(resources.first { $0.type == .photo }, "no photo resource: \(resources.map(\.type.rawValue))")
        XCTAssertTrue(UTType(photo.uniformTypeIdentifier)?.conforms(to: .rawImage) == true,
                      "Photos typed the archived DNG as \(photo.uniformTypeIdentifier), not a RAW")
        XCTAssertEqual(photo.originalFilename, "PS_test.DNG")
        XCTAssertTrue(PhotoLibrary.hasRAW(a))
        XCTAssertEqual(a.creationDate?.timeIntervalSince1970 ?? 0, when.timeIntervalSince1970, accuracy: 1)
    }

    /// Pinpoints which step of the Zero develop fails, for each kind of DNG.
    func testZeroDevelopStepByStep() throws {
        try skipUnlessRAWDecodes()
        for bayer in [true, false] {
            let kind = bayer ? "Bayer" : "linear"
            let dng = TestDNG.make(bayer: bayer)
            let raw = try XCTUnwrap(CIRAWFilter(imageData: dng, identifierHint: "com.adobe.raw-image"), "\(kind): not decodable")
            XCTAssertNotNil(raw.outputImage, "\(kind): no image before configuring")
            ZeroDeveloper.configureNeutral(raw)
            XCTAssertNotNil(raw.outputImage, "\(kind): configureNeutral killed the image")
            raw.orientation = .up
            let image = try XCTUnwrap(raw.outputImage, "\(kind): orientation .up killed the image")
            XCTAssertEqual(raw.nativeSize, CGSize(width: 64, height: 48), "\(kind): native size")
            XCTAssertNotNil(ZeroDeveloper.developImage(dng: dng),
                            "\(kind): developImage failed; output extent was \(image.extent), native \(raw.nativeSize)")
        }
    }

    /// The camera's Bayer RAW (what Zero and Print develop) keeps sensor pixels + its tag.
    func testZeroDevelopKeepsSensorPixelsAndTheOrientationTag() throws {
        try skipUnlessRAWDecodes()
        for orientation: UInt16 in [1, 6] {
            let dng = TestDNG.make(orientation: orientation, bayer: true)
            let developed = try XCTUnwrap(ZeroDeveloper.developImage(dng: dng), "orientation \(orientation): the develop produced no image")
            XCTAssertEqual(developed.image.extent.size, CGSize(width: 64, height: 48), "sensor pixels, not rotated")
            let data = try XCTUnwrap(ZeroDeveloper.develop(dng: dng, asHEIF: false), "orientation \(orientation): encoding the develop failed")
            let src = try XCTUnwrap(CGImageSourceCreateWithData(data as CFData, nil))
            let props = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [String: Any])
            XCTAssertEqual(props[kCGImagePropertyPixelWidth as String] as? Int, 64, "orientation \(orientation)")
            XCTAssertEqual(props[kCGImagePropertyPixelHeight as String] as? Int, 48, "orientation \(orientation)")
            XCTAssertEqual(props[kCGImagePropertyOrientation as String] as? Int, Int(orientation),
                           "The develop must carry the DNG's orientation, not bake it in")
        }
    }

    func testZeroDevelopPairsWithItsDNG() async throws {
        try skipUnlessRAWDecodes()
        let dng = TestDNG.make(orientation: 6, bayer: true)
        let developed = try XCTUnwrap(ZeroDeveloper.develop(dng: dng, asHEIF: true), "HEIF develop failed")
        let id = try await PhotoLibrary.savePhoto(primary: developed, rawCompanion: dng)
        let types = PHAssetResource.assetResources(for: try asset(id)).map(\.type)
        XCTAssertTrue(types.contains(.alternatePhoto), "Zero develop + DNG wasn't saved as a pair")
    }

    private func bake(_ look: Look) async throws {
        let lookID = look.id
        let id = try await PhotoLibrary.savePhoto(primary: jpeg(width: 320, height: 240), rawCompanion: nil)
        try await RecipeBaker.apply(look.recipe, toAssetWithID: try XCTUnwrap(id))
        let a = try asset(id)
        XCTAssertTrue(a.hasAdjustments, "\(lookID): the baked look didn't land on the asset")

        let options = PHContentEditingInputRequestOptions()
        options.canHandleAdjustmentData = { $0.formatIdentifier == EditRecipe.formatID }
        let input: PHContentEditingInput? = await withCheckedContinuation { cont in
            a.requestContentEditingInput(with: options) { input, _ in cont.resume(returning: input) }
        }
        let data = try XCTUnwrap(input?.adjustmentData?.data, "\(lookID): no adjustment data")
        XCTAssertEqual(EditRecipe.decodeSaved(data)?.look, lookID, "\(lookID): the saved recipe doesn't reopen")
    }

    func testBakingALookEditsTheAssetAndReopens() async throws {
        try await bake(try XCTUnwrap(Look.named("noir")))
    }

    func testBakingPrintWithoutRAWStillWorks() async throws {
        // Print is retired from the pickers; its recipe still bakes (older photos).
        try await bake(Look.printLook)
    }

    /// Save to Album: creates a new album in Photos, saves two photos into it, then saves a
    /// third into the existing album and verifies all three land there.
    func testSavePhotosToNewAndExistingAlbum() async throws {
        let title = "PS-Test-\(UUID().uuidString.prefix(8))"
        let created = try await PhotoLibrary.resolveAlbum(.create(title: title))
        let first = try await PhotoLibrary.saveCopy(data: jpeg(), toAlbum: created)
        let second = try await PhotoLibrary.saveCopy(data: jpeg(), toAlbum: created)
        XCTAssertNotNil(first)
        XCTAssertNotNil(second)

        let albums = try await PhotoLibrary.userAlbums()
        let listed = try XCTUnwrap(albums.first { $0.id == created.localIdentifier },
                                   "newly created album not listed in userAlbums")
        XCTAssertEqual(listed.title, title)
        XCTAssertEqual(listed.count, 2)

        let existing = try await PhotoLibrary.resolveAlbum(.existing(id: listed.id, title: listed.title))
        let third = try await PhotoLibrary.saveCopy(data: jpeg(), toAlbum: existing)
        XCTAssertNotNil(third)
        XCTAssertEqual(PHAsset.fetchAssets(in: existing, options: nil).count, 3)

        // Creating again with the same title reuses the album instead of duplicating it.
        let reused = try await PhotoLibrary.resolveAlbum(.create(title: "  \(title)  "))
        XCTAssertEqual(reused.localIdentifier, created.localIdentifier)
    }
}
