import XCTest

final class MasterDisplayCadenceTests: XCTestCase {
    private func slots(_ hz: Double, _ rate: Double, _ count: Int, skip: Set<Int> = []) -> [Int] {
        var cadence = MasterDisplayCadence()
        return (0..<count).filter { i in
            !skip.contains(i) && cadence.isDue(target: 1 + Double(i) / hz, period: 1 / hz, interval: 1 / rate, origin: 1)
        }
    }
    func testFractionalCadenceAndContinuousDeadlines() {
        XCTAssertEqual(slots(60, 30, 600), Array(stride(from: 0, to: 600, by: 2)))
        XCTAssertEqual(slots(60, 24, 600).count, 240)
        XCTAssertEqual(slots(120, 30, 1200).count, 300)
        XCTAssertEqual(slots(50, 30, 500).count, 300)
        XCTAssertEqual(slots(60, 60, 600).count, 600)
    }
    func testSamePhaseAfterDifferentStartsAndLongGaps() {
        let a = slots(60, 30, 600)
        let b = slots(60, 30, 600, skip: Set(0...32).union(65...111))
        XCTAssertEqual(a.filter { $0 >= 112 }, b.filter { $0 >= 112 })
        XCTAssertEqual(a.filter { $0 >= 34 && $0 < 65 }, b.filter { $0 >= 34 && $0 < 65 })
    }
    func testNoCatchupOnRepeatedOrOlderTarget() {
        var c = MasterDisplayCadence()
        for (target, expected) in [(1.0,true),(1.0,false),(0.9,false),(1.016,false),(2,true),(2.016,false)] {
            XCTAssertEqual(c.isDue(target: target, period: 1/60, interval: 1/30, origin: 1), expected)
        }
        c.reset()
        XCTAssertTrue(c.isDue(target: 2.016, period: 1/60, interval: 1/60, origin: 1))
    }
}

extension MasterDisplayCadenceTests {
    func testHalfRefreshBoundaryDoesNotAlternateBetweenOneAndThreeTicks() {
        var cadence = MasterDisplayCadence()
        let selected = (0..<600).filter { i in
            let delta = (i % 4 < 2 ? -0.00013 : 0.00013)
            return cadence.isDue(target: 100 + (Double(i) + 0.5) / 60 + delta,
                                 period: 1/60, interval: 1/30, origin: 100)
        }
        XCTAssertEqual(selected.count, 300)
        XCTAssertTrue(zip(selected, selected.dropFirst()).allSatisfy { $1 - $0 == 2 })
    }
    func testFractionalHardwareRateStillCorrectsDrift() {
        let frames = slots(59.94, 30, 5994)
        XCTAssertEqual(frames.count, 3000, accuracy: 1)
    }
}
