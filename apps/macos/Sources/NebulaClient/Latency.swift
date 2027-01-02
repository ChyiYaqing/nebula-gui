import Foundation

/// One `sample` round from the backend: one ICMP echo per active peer address.
public struct LatencySample: Decodable, Sendable, Equatable {
    public let address: String
    /// reply, timeout (no ICMP reply), unavailable (cannot be probed), waiting (round still open).
    public let status: String
    public let latencyMS: Double?
    public init(address: String, status: String, latencyMS: Double?) {
        self.address = address; self.status = status; self.latencyMS = latencyMS
    }
}
public struct LatencyRound: Decodable, Sendable, Equatable {
    public let observedAt: String
    /// False while echoes are still on their way; only a complete round is recorded.
    public let complete: Bool
    public let samples: [LatencySample]
    public init(observedAt: String, complete: Bool = true, samples: [LatencySample]) {
        self.observedAt = observedAt; self.complete = complete; self.samples = samples
    }
}

/// `ms == nil` means the echo got no reply. Rounds that could not measure are not points.
public struct LatencyPoint: Sendable, Equatable {
    public let ms: Double?
    /// When the backend finished the round; nil if its timestamp could not be parsed.
    public let at: Date?
    public init(ms: Double?, at: Date? = nil) { self.ms = ms; self.at = at }
}

/// Backend timestamps. Creating a formatter costs far more than using one, and views parse while rendering.
public enum Timestamp {
    private static let fractional: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()
    private static let plain = ISO8601DateFormatter()
    public static func date(_ text: String) -> Date? { fractional.date(from: text) ?? plain.date(from: text) }
}

/// Describes ICMP replies only; never whether a node is online.
public enum LatencyGrade: String, CaseIterable, Sendable {
    case good, fair, poor, silent
    public var title: String {
        switch self { case .good: return "良好"; case .fair: return "一般"; case .poor: return "较慢"; case .silent: return "无回复" }
    }
    public static func of(_ ms: Double?) -> LatencyGrade {
        guard let ms else { return .silent }
        return ms < 50 ? .good : ms < 150 ? .fair : .poor
    }
}

public struct LatencyStats: Sendable, Equatable {
    public let samples: Int
    public let replies: Int
    public let minimum: Double?
    public let average: Double?
    public let maximum: Double?
    /// Mean absolute difference between consecutive replies.
    public let jitter: Double?
    public var lossPercent: Int? { samples > 0 ? Int((Double(samples - replies) / Double(samples) * 100).rounded()) : nil }
}

/// What the latest round says about one address.
public enum LatencyReading: Sendable, Equatable {
    case pending // No round has covered it yet.
    case unavailable // The latest round could not probe it; earlier points say nothing about now (#119).
    case measured(LatencyPoint)
}

/// In-memory history of one connection session; never persisted or exported.
public struct LatencyHistory: Sendable, Equatable {
    public static let capacity = 60
    public private(set) var session: String?
    public private(set) var series: [String: [LatencyPoint]] = [:]
    private var unavailable: Set<String> = []
    public init() {}

    public var isEmpty: Bool { series.isEmpty }
    public mutating func reset() { session = nil; series = [:]; unavailable = [] }

    /// A round from another session (reconnect, network switch) starts a new history.
    public mutating func record(_ round: LatencyRound, session: String) {
        if session != self.session { reset(); self.session = session }
        let at = Timestamp.date(round.observedAt)
        for sample in round.samples {
            let point: LatencyPoint
            switch sample.status {
            case "reply": point = LatencyPoint(ms: sample.latencyMS, at: at)
            case "timeout": point = LatencyPoint(ms: nil, at: at)
            case "unavailable": unavailable.insert(sample.address); continue // Not a lost reply.
            default: continue
            }
            unavailable.remove(sample.address)
            var points = series[sample.address, default: []]
            points.append(point)
            if points.count > Self.capacity { points.removeFirst(points.count - Self.capacity) }
            series[sample.address] = points
        }
    }

    public func points(for address: String) -> [LatencyPoint] { series[address] ?? [] }
    public func reading(for address: String) -> LatencyReading {
        if unavailable.contains(address) { return .unavailable }
        return series[address]?.last.map(LatencyReading.measured) ?? .pending
    }

    public func stats(for address: String) -> LatencyStats {
        let points = points(for: address)
        let replies = points.compactMap(\.ms)
        var jitter: Double?
        if replies.count > 1 {
            jitter = zip(replies, replies.dropFirst()).map { abs($1 - $0) }.reduce(0, +) / Double(replies.count - 1)
        }
        return LatencyStats(samples: points.count, replies: replies.count, minimum: replies.min(),
            average: replies.isEmpty ? nil : replies.reduce(0, +) / Double(replies.count),
            maximum: replies.max(), jitter: jitter)
    }

    /// Latest reading per address, graded; the median of the latest replies is the headline.
    public func summary(addresses: [String]) -> (median: Double?, grades: [LatencyGrade: Int], unavailable: Int) {
        var grades: [LatencyGrade: Int] = [:]
        var replies: [Double] = []
        var unavailable = 0
        for address in addresses {
            let reading = reading(for: address)
            if reading == .unavailable { unavailable += 1 }
            guard case .measured(let point) = reading else { continue }
            grades[LatencyGrade.of(point.ms), default: 0] += 1
            if let ms = point.ms { replies.append(ms) }
        }
        replies.sort()
        let median: Double? = replies.isEmpty ? nil
            : replies.count % 2 == 1 ? replies[replies.count / 2]
            : (replies[replies.count / 2 - 1] + replies[replies.count / 2]) / 2
        return (median, grades, unavailable)
    }
}

/// Active (non-pending) peer addresses to sample, unique and bounded like the backend.
public enum LatencyTargets {
    /// The backend's bound on one request.
    public static let limit = 4096
    public static func of(_ peers: [KnownPeer]) -> [String] {
        var seen = Set<String>(), out: [String] = []
        for peer in peers where !peer.pending {
            for address in peer.addresses where seen.insert(address).inserted {
                out.append(address)
                if out.count == limit { return out }
            }
        }
        return out
    }
}
