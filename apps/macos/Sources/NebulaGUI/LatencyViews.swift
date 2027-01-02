import SwiftUI
import NebulaClient

extension LatencyGrade {
    var color: Color {
        switch self { case .good: return Palette.accent; case .fair: return .orange; case .poor: return .red; case .silent: return .secondary }
    }
}

/// Line colour follows the latest reply, so one missed echo does not grey out
/// minutes of answered history; the value text shows the latest point itself.
func lineGrade(_ points: [LatencyPoint]) -> LatencyGrade {
    LatencyGrade.of(points.last(where: { $0.ms != nil })?.ms ?? nil)
}

func latencyText(_ ms: Double?) -> String {
    guard let ms else { return "无回复" }
    return ms < 10 ? String(format: "%.1f ms", ms) : String(format: "%.0f ms", ms)
}

extension LatencyReading {
    var text: String {
        switch self { case .pending: return "采样中"; case .unavailable: return "不可用"; case .measured(let point): return latencyText(point.ms) }
    }
    /// nil while there is no current measurement to grade.
    var color: Color? {
        if case .measured(let point) = self { return LatencyGrade.of(point.ms).color }
        return nil
    }
}

/// Fixed 60-slot timeline, newest at the right edge. Replies form the line with a
/// gradient fill; a missing reply breaks the line and marks the baseline.
struct LatencySparkline: View {
    let points: [LatencyPoint]
    var color: Color = Palette.accent
    var showsScale = false
    /// Detailed chart only: hovering shows the sample's time and value.
    var interactive = false
    @State private var hover: Int?
    var body: some View {
        GeometryReader { geometry in
            let size = geometry.size
            let top = max(points.compactMap(\.ms).max() ?? 1, 1)
            let step = size.width / CGFloat(LatencyHistory.capacity - 1)
            let start = CGFloat(LatencyHistory.capacity - points.count)
            let x = { (i: Int) in (start + CGFloat(i)) * step }
            let y = { (ms: Double) in size.height - 2 - CGFloat(ms / top) * (size.height - 4) }
            let runs = segments()
            ZStack(alignment: .topLeading) {
                ForEach(runs.indices, id: \.self) { r in
                    let run = runs[r]
                    Path { path in
                        path.move(to: CGPoint(x: x(run[0].0), y: size.height))
                        for (i, ms) in run { path.addLine(to: CGPoint(x: x(i), y: y(ms))) }
                        path.addLine(to: CGPoint(x: x(run[run.count - 1].0), y: size.height))
                        path.closeSubpath()
                    }.fill(LinearGradient(colors: [color.opacity(0.28), color.opacity(0.02)], startPoint: .top, endPoint: .bottom))
                    Path { path in
                        path.move(to: CGPoint(x: x(run[0].0), y: y(run[0].1)))
                        for (i, ms) in run.dropFirst() { path.addLine(to: CGPoint(x: x(i), y: y(ms))) }
                    }.stroke(color, style: StrokeStyle(lineWidth: 1.5, lineCap: .round, lineJoin: .round))
                    if run.count == 1 { Circle().fill(color).frame(width: 3, height: 3).position(x: x(run[0].0), y: y(run[0].1)) }
                }
                ForEach(points.indices.filter { points[$0].ms == nil }, id: \.self) { i in
                    Circle().fill(Color.secondary.opacity(0.6)).frame(width: 3, height: 3).position(x: x(i), y: size.height - 1.5)
                }
                if showsScale && !runs.isEmpty { // Without a reply there is no value to scale to.
                    Text(latencyText(top)).font(.system(size: 10, design: .monospaced)).foregroundStyle(.secondary)
                }
                if interactive, let i = hover, points.indices.contains(i) {
                    let point = points[i]
                    Rectangle().fill(Color.secondary.opacity(0.45)).frame(width: 1, height: size.height)
                        .position(x: x(i), y: size.height / 2)
                    Circle().fill(point.ms == nil ? Color.secondary : color).frame(width: 7, height: 7)
                        .overlay { Circle().stroke(Palette.canvas, lineWidth: 1.5) }
                        .position(x: x(i), y: point.ms.map(y) ?? size.height - 1.5)
                    hoverLabel(point)
                        .position(x: min(max(x(i), 80), size.width - 80), y: 11) // Kept inside the chart.
                }
            }
            .contentShape(Rectangle())
            .onContinuousHover { phase in
                guard interactive else { return }
                switch phase {
                case .active(let location):
                    let slot = Int((location.x / step).rounded()) - Int(start)
                    hover = points.indices.contains(slot) ? slot : nil
                case .ended:
                    hover = nil
                }
            }
        }
        .accessibilityHidden(true) // The text beside it carries the value.
    }
    private func hoverLabel(_ point: LatencyPoint) -> some View {
        Text("\(point.at?.formatted(date: .omitted, time: .standard) ?? "时间未知") · \(latencyText(point.ms))")
            .font(.system(size: 11, weight: .medium, design: .monospaced))
            .foregroundStyle(point.ms == nil ? Color.secondary : Color.primary)
            .padding(.horizontal, 7).padding(.vertical, 3)
            .background(Palette.canvas, in: RoundedRectangle(cornerRadius: 6))
            .overlay { RoundedRectangle(cornerRadius: 6).stroke(Color.primary.opacity(0.12), lineWidth: 1) }
            .fixedSize()
    }
    /// Consecutive replies, as (slot, ms) runs separated by missing replies.
    private func segments() -> [[(Int, Double)]] {
        var runs: [[(Int, Double)]] = [], current: [(Int, Double)] = []
        for (i, point) in points.enumerated() {
            if let ms = point.ms { current.append((i, ms)) } else if !current.isEmpty { runs.append(current); current = [] }
        }
        if !current.isEmpty { runs.append(current) }
        return runs
    }
}

struct LatencyDetail: View {
    let points: [LatencyPoint]
    let stats: LatencyStats
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            LatencySparkline(points: points, color: lineGrade(points).color, showsScale: true, interactive: true)
                .frame(height: 96)
                .background(alignment: .bottom) { Divider() }
            HStack(spacing: 18) {
                metric("最低", stats.minimum.map(latencyText) ?? "—")
                metric("平均", stats.average.map(latencyText) ?? "—")
                metric("最高", stats.maximum.map(latencyText) ?? "—")
                metric("抖动", stats.jitter.map(latencyText) ?? "—")
                metric("丢包", stats.lossPercent.map { "\($0)%" } ?? "—")
                metric("样本", "\(stats.samples)")
            }
            Text("最近 \(LatencyHistory.capacity) 次采样（约 5 分钟），只统计 ICMP 回复，鼠标悬停可查看每次采样的时间和数值。未回复可能是节点禁止 ICMP，不代表远端离线。")
                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
        .padding(12).background(Palette.surface, in: RoundedRectangle(cornerRadius: Palette.small))
    }
    private func metric(_ title: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).foregroundStyle(.secondary)
            Text(value).font(.system(size: 12, weight: .medium, design: .monospaced))
        }.accessibilityElement(children: .combine)
    }
}

/// Headline: median of each active address's latest reply, plus a grade breakdown.
struct LatencySummaryCard: View {
    @ObservedObject var monitor: LatencyMonitor
    let addresses: [String]
    var body: some View {
        let summary = monitor.history.summary(addresses: addresses)
        let total = summary.grades.values.reduce(0, +)
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                SectionTitle(title: "节点延迟", symbol: "chart.xyaxis.line")
                Spacer()
                Text("每 5 秒采样 · 活动隧道 \(addresses.count) 个地址").foregroundStyle(.secondary)
            }
            if addresses.isEmpty {
                Text("当前没有活动隧道，暂无可监测的节点。待握手的节点不会被探测，以免触发握手。").foregroundStyle(.secondary)
            } else if total == 0 && summary.unavailable > 0 {
                Text("暂时无法探测这些地址：它们不在本机证书的网段内，或系统未能发出 ICMP 探测。这不代表节点离线。")
                    .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            } else if total == 0 {
                HStack(spacing: 6) { ProgressView().controlSize(.small); Text("正在采样…").foregroundStyle(.secondary) }
            } else {
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    Text(summary.median.map(latencyText) ?? "无回复")
                        .font(.system(size: 28, weight: .medium, design: .monospaced))
                    let grade = LatencyGrade.of(summary.median)
                    Text(grade.title).font(.system(size: 11, weight: .semibold))
                        .padding(.horizontal, 8).padding(.vertical, 3)
                        .foregroundStyle(grade.color).background(grade.color.opacity(0.14), in: Capsule())
                    Text("中位延迟").foregroundStyle(.secondary)
                }
                GeometryReader { geometry in
                    HStack(spacing: 2) {
                        ForEach(LatencyGrade.allCases, id: \.self) { grade in
                            if let count = summary.grades[grade], count > 0 {
                                grade.color.opacity(grade == .silent ? 0.35 : 0.85)
                                    .frame(width: max(4, (geometry.size.width - 6) * CGFloat(count) / CGFloat(total)))
                            }
                        }
                    }.clipShape(Capsule())
                }.frame(height: 8)
                HStack(spacing: 14) {
                    ForEach(LatencyGrade.allCases, id: \.self) { grade in
                        HStack(spacing: 5) {
                            Circle().fill(grade.color).frame(width: 7, height: 7)
                            Text("\(grade.title) \(summary.grades[grade] ?? 0)")
                        }.accessibilityElement(children: .combine)
                    }
                    if summary.unavailable > 0 { Text("无法探测 \(summary.unavailable)") }
                    Spacer()
                }.foregroundStyle(.secondary)
                Text("良好 <50 ms，一般 <150 ms，较慢 ≥150 ms。只描述 ICMP 回复，不代表节点在线或离线。")
                    .foregroundStyle(.secondary)
            }
        }.font(.caption).nebulaSurface()
    }
}
