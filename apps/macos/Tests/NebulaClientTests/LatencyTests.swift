import XCTest
@testable import NebulaClient

final class LatencyTests: XCTestCase {
    private func round(_ samples: [(String, String, Double?)]) -> LatencyRound {
        LatencyRound(observedAt: "2026-11-08T04:00:00Z", samples: samples.map { LatencySample(address: $0.0, status: $0.1, latencyMS: $0.2) })
    }

    func testDecodesBackendRound() throws {
        let data = Data(#"{"version":1,"id":"a","result":{"observedAt":"2026-11-08T04:00:00.1Z","complete":true,"samples":[{"address":"10.73.0.3","status":"reply","latencyMS":9.5},{"address":"10.73.0.4","status":"timeout"}]}}"#.utf8)
        let round = try Wire.decode(LatencyRound.self, from: data, requestID: "a")
        XCTAssertEqual(round.samples.map(\.status), ["reply", "timeout"])
        XCTAssertEqual(round.samples[0].latencyMS, 9.5)
        XCTAssertNil(round.samples[1].latencyMS)
    }

    func testStatsLossAndJitter() {
        var history = LatencyHistory()
        for ms in [10.0, 30.0, nil, 20.0] as [Double?] {
            history.record(round([("a", ms == nil ? "timeout" : "reply", ms)]), session: "s")
        }
        history.record(round([("a", "unavailable", nil), ("a", "waiting", nil)]), session: "s") // not points
        let stats = history.stats(for: "a")
        XCTAssertEqual(stats.samples, 4)
        XCTAssertEqual(stats.replies, 3)
        XCTAssertEqual(stats.minimum, 10)
        XCTAssertEqual(stats.average, 20)
        XCTAssertEqual(stats.maximum, 30)
        XCTAssertEqual(stats.jitter, 15) // |30-10| and |20-30| over consecutive replies
        XCTAssertEqual(stats.lossPercent, 25)
        XCTAssertNil(history.stats(for: "missing").lossPercent)
        XCTAssertNil(history.stats(for: "missing").jitter)
    }

    func testPointsKeepTheRoundTime() {
        var history = LatencyHistory()
        history.record(LatencyRound(observedAt: "2026-11-08T04:50:31.123456Z", samples: [LatencySample(address: "a", status: "reply", latencyMS: 9)]), session: "s")
        history.record(LatencyRound(observedAt: "2026-11-08T04:50:36Z", samples: [LatencySample(address: "a", status: "timeout", latencyMS: nil)]), session: "s")
        history.record(LatencyRound(observedAt: "not a time", samples: [LatencySample(address: "a", status: "reply", latencyMS: 8)]), session: "s")
        let points = history.points(for: "a")
        XCTAssertEqual(points[0].at?.timeIntervalSince1970 ?? 0, 1_794_113_431.123, accuracy: 0.001)
        XCTAssertEqual(points[1].at, Date(timeIntervalSince1970: 1_794_113_436))
        XCTAssertNil(points[2].at)
    }
    func testRingBufferKeepsLatestSixty() {
        var history = LatencyHistory()
        for i in 0..<75 { history.record(round([("a", "reply", Double(i))]), session: "s") }
        XCTAssertEqual(history.points(for: "a").count, LatencyHistory.capacity)
        XCTAssertEqual(history.points(for: "a").first?.ms, 15)
        XCTAssertEqual(history.points(for: "a").last?.ms, 74)
    }

    func testNewSessionClearsHistory() {
        var history = LatencyHistory()
        history.record(round([("a", "reply", 5)]), session: "first|t1")
        history.record(round([("b", "reply", 7)]), session: "first|t2") // reconnect
        XCTAssertTrue(history.points(for: "a").isEmpty)
        XCTAssertEqual(history.points(for: "b").count, 1)
        history.reset()
        XCTAssertTrue(history.isEmpty)
        XCTAssertNil(history.session)
    }

    /// #119: an address that cannot be probed is neither still sampling, nor lost, nor as good as before.
    func testUnavailableReadingIsNeitherPendingNorLoss() {
        var history = LatencyHistory()
        XCTAssertEqual(history.reading(for: "a"), .pending)
        history.record(round([("a", "unavailable", nil), ("b", "reply", 8)]), session: "s")
        XCTAssertEqual(history.reading(for: "a"), .unavailable)
        XCTAssertEqual(history.stats(for: "a").samples, 0)
        history.record(round([("a", "reply", 5), ("b", "unavailable", nil)]), session: "s")
        guard case .measured(let point) = history.reading(for: "a") else { return XCTFail("a reply ends the unavailable state") }
        XCTAssertEqual(point.ms, 5)
        let summary = history.summary(addresses: ["a", "b", "c"]) // b's earlier reply no longer counts
        XCTAssertEqual(summary.median, 5)
        XCTAssertEqual(summary.grades, [.good: 1])
        XCTAssertEqual(summary.unavailable, 1)
        XCTAssertEqual(history.points(for: "b").count, 1) // the chart keeps its history
        history.record(round([("b", "unmeasured", nil)]), session: "s")
        XCTAssertEqual(history.reading(for: "b"), .unavailable) // a round that never reached it changes nothing
        history.record(round([("c", "reply", 1)]), session: "reconnected")
        XCTAssertEqual(history.reading(for: "b"), .pending)
    }

    func testGradesAndSummary() {
        XCTAssertEqual(LatencyGrade.of(nil), .silent)
        XCTAssertEqual(LatencyGrade.of(49.9), .good)
        XCTAssertEqual(LatencyGrade.of(50), .fair)
        XCTAssertEqual(LatencyGrade.of(150), .poor)
        var history = LatencyHistory()
        history.record(round([("a", "reply", 8), ("b", "reply", 80), ("c", "timeout", nil), ("d", "reply", 300)]), session: "s")
        let summary = history.summary(addresses: ["a", "b", "c", "d", "never"])
        XCTAssertEqual(summary.median, 80)
        XCTAssertEqual(summary.grades, [.good: 1, .fair: 1, .silent: 1, .poor: 1])
        history.record(round([("a", "reply", 10)]), session: "s")
        XCTAssertEqual(history.summary(addresses: ["a", "b"]).median, 45) // even count: mean of the middle two
    }

    func testTargetsSkipPendingDeduplicateAndBound() throws {
        let peers = try JSONDecoder().decode([KnownPeer].self, from: Data(#"[{"name":"a","addresses":["10.0.0.2","10.0.0.3"],"pending":false},{"name":"p","addresses":["10.0.0.9"],"pending":true},{"name":"dup","addresses":["10.0.0.2"],"pending":false}]"#.utf8))
        XCTAssertEqual(LatencyTargets.of(peers), ["10.0.0.2", "10.0.0.3"])
        let many = (0..<5000).map { KnownPeer(name: "n\($0)", addresses: ["10.1.\($0 / 250).\($0 % 250 + 1)"], pending: false) }
        XCTAssertEqual(LatencyTargets.of(many).count, LatencyTargets.limit)
    }
}
