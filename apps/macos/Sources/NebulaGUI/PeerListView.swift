import SwiftUI
import NebulaClient

struct PeerListView: View {
    let peers: [KnownPeer]
    /// nil while this network is not connected.
    var latency: LatencyMonitor?
    let copy: (String) -> Void
    @State private var query = ""
    @State private var filter: PeerFilter = .all
    private var matching: [KnownPeer] { PeerQuery.matching(peers, text: query, filter: filter) }
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("本机已知节点").font(.subheadline.weight(.medium))
                Spacer()
                Text("\(peers.count) 条记录").foregroundStyle(.secondary)
            }
            Text("来源于本机隧道记录，活动或待握手均不代表远端在线。").foregroundStyle(.secondary)
            if !peers.isEmpty {
                TextField("搜索设备名或地址", text: $query).textFieldStyle(.roundedBorder)
                    .accessibilityLabel("搜索已知节点")
                Picker("隧道记录筛选", selection: $filter) {
                    ForEach(PeerFilter.allCases) { item in Text(item.title).tag(item) }
                }.pickerStyle(.segmented)
            }
            let results = matching
            if results.isEmpty {
                Text(peers.isEmpty ? "当前没有隧道记录。这不代表其他设备离线。" : "没有匹配的节点，试试其他名称或地址。")
                    .foregroundStyle(.secondary).padding(.vertical, 8)
                if !peers.isEmpty {
                    Button("清除搜索和筛选") { query = ""; filter = .all }
                }
            } else {
              // Lazy: only the rows on screen exist, so the length of the list costs nothing.
              LazyVStack(alignment: .leading, spacing: 12) {
                ForEach(results) { peer in
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(alignment: .top) {
                            Text(peer.name.isEmpty ? "未知名称" : peer.name).fontWeight(.medium).lineLimit(2)
                            Spacer()
                            Text(peer.pending ? "待握手" : "活动隧道").foregroundStyle(.secondary)
                        }
                        ForEach(peer.addresses, id: \.self) { address in
                          VStack(alignment: .leading, spacing: 4) {
                            HStack(spacing: 8) {
                                Text(address).monospaced().textSelection(.enabled).lineLimit(1).truncationMode(.middle)
                                    .frame(maxWidth: .infinity, alignment: .leading).help(address)
                                if let latency, !peer.pending { LatencyCell(monitor: latency, address: address) }
                                CopyAddressButton(address: address, label: "复制节点地址 \(address)") { copy(address) }
                            }
                            if let latency, !peer.pending { ExpandedLatency(monitor: latency, address: address) }
                          }
                        }
                    }.padding(.vertical, 6)
                    Divider()
                }
              }
                HStack {
                    Text("\(results.count) 条匹配记录").foregroundStyle(.secondary)
                    Spacer()
                    if !query.isEmpty || filter != .all { Button("清除筛选") { query = ""; filter = .all } }
                }
            }
        }.font(.caption)
        .onChange(of: query) { value in if value.count > 256 { query = String(value.prefix(256)) } }
    }
}

/// Latest value and a five-minute sparkline; the chevron opens the detailed chart.
private struct LatencyCell: View {
    @ObservedObject var monitor: LatencyMonitor
    let address: String
    var body: some View {
        let points = monitor.history.points(for: address)
        let reading = monitor.history.reading(for: address)
        let open = monitor.expanded.contains(address)
        Button {
            if open { monitor.expanded.remove(address) } else { monitor.expanded.insert(address) }
        } label: {
            HStack(spacing: 8) {
                Text(reading.text)
                    .font(.system(size: 11, weight: .medium, design: .monospaced))
                    .foregroundStyle(reading.color ?? Color.secondary)
                    .frame(width: 58, alignment: .trailing)
                LatencySparkline(points: points, color: lineGrade(points).color).frame(width: 120, height: 26)
                Image(systemName: open ? "chevron.up" : "chevron.down").foregroundStyle(.secondary).frame(width: 12)
            }.frame(minHeight: 40)
        }
        .buttonStyle(PressStyle())
        .help(open ? "收起延迟详情" : "查看延迟详情")
        .accessibilityLabel("\(address) 延迟 \(reading.text)，\(open ? "收起" : "展开")详情")
    }
}

private struct ExpandedLatency: View {
    @ObservedObject var monitor: LatencyMonitor
    let address: String
    var body: some View {
        if monitor.expanded.contains(address) {
            LatencyDetail(points: monitor.history.points(for: address), stats: monitor.history.stats(for: address))
        }
    }
}
