import XCTest
@testable import PointAndShoot

/// A subject closer than the telephoto focuses: autofocus rests at the lens's nearest point.
final class NearFocusTests: XCTestCase {
    private let t0 = Date(timeIntervalSinceReferenceDate: 0)
    private func at(_ s: TimeInterval) -> Date { t0.addingTimeInterval(s) }

    func testRestingAtTheNearestPointIsTooCloseAfterAMoment() {
        var w = NearFocusWatch()
        XCTAssertNil(w.update(lensPosition: 0.4, now: at(0)))
        XCTAssertEqual(w.update(lensPosition: 0.0, now: at(0.1)), .reachedNearest)
        XCTAssertNil(w.update(lensPosition: 0.0, now: at(0.5)), "too soon: autofocus may be hunting")
        XCTAssertEqual(w.update(lensPosition: 0.01, now: at(0.8)), .tooClose)
        XCTAssertNil(w.update(lensPosition: 0.0, now: at(1.5)), "says so once")
        XCTAssertTrue(w.tooClose)
    }

    func testPassingThroughWhileHuntingIsNotTooClose() {
        var w = NearFocusWatch()
        XCTAssertEqual(w.update(lensPosition: 0.0, now: at(0)), .reachedNearest)
        XCTAssertNil(w.update(lensPosition: 0.5, now: at(0.2)))
        XCTAssertNil(w.update(lensPosition: 0.6, now: at(1.0)))
        XCTAssertFalse(w.tooClose)
    }

    func testJustAboveNearestKeepsItAndFarAwayClearsIt() {
        var w = NearFocusWatch()
        _ = w.update(lensPosition: 0.0, now: at(0))
        XCTAssertEqual(w.update(lensPosition: 0.0, now: at(0.7)), .tooClose)
        XCTAssertNil(w.update(lensPosition: 0.06, now: at(0.8)), "between nearest and away: no flicker")
        XCTAssertTrue(w.tooClose)
        XCTAssertEqual(w.update(lensPosition: 0.2, now: at(0.9)), .cleared)
        XCTAssertFalse(w.tooClose)
    }

    func testNotWatchingClearsIt() {
        var w = NearFocusWatch()
        _ = w.update(lensPosition: 0.0, now: at(0))
        _ = w.update(lensPosition: 0.0, now: at(1))
        XCTAssertEqual(w.update(lensPosition: nil, now: at(1.1)), .cleared, "manual focus or a lens switch")
        XCTAssertNil(w.update(lensPosition: nil, now: at(1.2)))
        XCTAssertEqual(w.update(lensPosition: 0.0, now: at(2)), .reachedNearest, "starts over")
    }

    func testBetweenNearestAndAwayDoesNotStartTheClock() {
        var w = NearFocusWatch()
        XCTAssertNil(w.update(lensPosition: 0.07, now: at(0)))
        XCTAssertNil(w.update(lensPosition: 0.07, now: at(2)))
        XCTAssertFalse(w.tooClose)
    }
}
