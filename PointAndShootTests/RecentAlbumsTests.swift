import XCTest
@testable import PointAndShoot

/// The Save to Photos Album picker's Recent section.
final class RecentAlbumsTests: XCTestCase {
    private func album(_ id: String, daysAgo: Double?) -> PhotoLibrary.AlbumInfo {
        PhotoLibrary.AlbumInfo(id: id, title: id, count: 1,
                               newest: daysAgo.map { Date(timeIntervalSinceNow: -$0 * 86_400) })
    }

    func testAlbumsSavedToFromTheAppComeFirstThenNewestPhotos() {
        let albums = [album("Old", daysAgo: 300), album("Trip", daysAgo: 1), album("Dogs", daysAgo: 5),
                      album("Empty", daysAgo: nil), album("Film", daysAgo: 90)]
        let recent = PhotoLibrary.recentAlbums(albums, savedTo: ["Film", "Gone", "Trip"], limit: 4)
        // Saved-to first in the order used (a deleted album drops out), then newest photos,
        // without repeating one, and an empty album never counts as recent.
        XCTAssertEqual(recent.map(\.id), ["Film", "Trip", "Dogs", "Old"])
    }

    func testNoAlbumsMeansNoRecentSection() {
        XCTAssertTrue(PhotoLibrary.recentAlbums([], savedTo: ["Trip"]).isEmpty)
    }
}
