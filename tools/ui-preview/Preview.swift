import AppKit
import SwiftUI
import NebulaClient

/// Development-only executable: no production transport, store, observer or helper.
@MainActor final class PreviewBackend: AppBackend {
    var calls = 0
    func send<T: Decodable & Sendable>(_ request: BackendRequest, as type: T.Type) async throws -> T {
        calls += 1
        throw BackendProblem(code: "backend_unavailable", message: "合成预览不连接后台")
    }
    func recover() async throws -> ConnectionStatus { throw BackendProblem(code: "preview_only", message: "合成预览") }
    func completeAuthorizedRemoval() async throws {}
    func shutdown(permanently: Bool) async throws {}
}

/// Synthetic release for the `update` scenario; never contacts the network or replaces the App.
@MainActor struct PreviewUpdater: SoftwareUpdating {
    let offer: Bool
    var currentVersion: ReleaseVersion? { ReleaseVersion("0.1.0-rc1") }
    var canInstallUpdates: Bool { true }
    func latest(after current: ReleaseVersion) async throws -> AvailableUpdate? {
        guard offer else { return nil }
        let page = URL(string: "https://github.com/ChyiYaqing/nebula-gui/releases/tag/v0.1.0-rc2")!
        return AvailableUpdate(version: ReleaseVersion("0.1.0-rc2")!, page: page, archive: page, signature: page, archiveSize: 1)
    }
    func prepare(_ update: AvailableUpdate) async throws -> URL { throw BackendProblem(code: "preview_only", message: "合成预览不下载或安装更新。") }
    func discard(_ staged: URL) {}
    func install(_ staged: URL) throws { throw BackendProblem(code: "preview_only", message: "合成预览不下载或安装更新。") }
    func restart() {}
    func openPage(_ update: AvailableUpdate) {}
}

@main struct UIPreview {
    /// CPU cost of one latency round and of one peer change, per visible surface. Synthetic data, no backend.
    @MainActor static func measure(_ model: AppModel, rounds: Int, peers count: Int) {
        let peers = (0..<count).map { i in try! JSONDecoder().decode(KnownPeer.self, from: Data(#"{"name":"node-\#(i)","addresses":["192.0.\#(i / 250).\#(i % 250 + 1)"],"pending":false}"#.utf8)) }
        model.status = ConnectionStatus(state: "started", profileID: model.selectedID, error: nil, peers: peers, startedAt: "2026-11-05T02:00:00Z")
        func settle() { for _ in 0..<4 { RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.02)) } }
        func cpu() -> Double { Double(clock_gettime_nsec_np(CLOCK_PROCESS_CPUTIME_ID)) / 1e6 }
        // "menu" is the open panel by itself; the pages are measured with the panel closed.
        for page in [WorkspacePage.overview, .nodes, nil] {
            let name = page?.rawValue ?? "menu"
            func host(_ view: some View, _ size: NSSize) -> NSWindow {
                let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.titled], backing: .buffered, defer: false)
                window.isReleasedWhenClosed = false; window.contentView = NSHostingView(rootView: view); window.orderBack(nil); return window
            }
            let window = page.map { host(MainView(model: model, page: $0), NSSize(width: 900, height: 680)) }
                ?? host(MenuContent(model: model), NSSize(width: 340, height: 680))
            for _ in 0..<10 { settle() }
            func each(_ label: String, _ change: (Int) -> Void) {
                var costs: [Double] = []
                for i in 0..<rounds { let start = cpu(); change(i); settle(); costs.append(cpu() - start) }
                costs.sort()
                print("\(name) peers=\(count) \(label): median \(String(format: "%.2f", costs[costs.count / 2])) ms, p95 \(String(format: "%.2f", costs[costs.count * 95 / 100])) ms")
            }
            each("idle loop") { _ in }
            each("latency round") { i in
                let samples = peers.prefix(64).enumerated().map { n, peer in LatencySample(address: peer.addresses[0], status: "reply", latencyMS: Double(10 + (i * 7 + n) % 40)) }
                model.latency.record(LatencyRound(observedAt: "2026-11-05T02:05:00Z", samples: samples), session: "measure")
            }
            each("one node joins or leaves") { i in
                model.status = ConnectionStatus(state: "started", profileID: model.selectedID, error: nil, peers: i % 2 == 0 ? Array(peers.dropLast()) : peers, startedAt: "2026-11-05T02:00:00Z")
            }
            window.orderOut(nil); window.contentView = nil
        }
    }
    @MainActor static func main() throws {
        let args = CommandLine.arguments
        func option(_ name: String, fallback: String = "") -> String {
            guard let i = args.firstIndex(of: name), i + 1 < args.count else { return fallback }
            return args[i + 1]
        }
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let dark = option("--appearance") == "dark"
        app.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        let backend = PreviewBackend()
        let model = AppModel(client: backend, wait: { _ in try await Task.sleep(nanoseconds: 600_000_000_000) },
                             updater: PreviewUpdater(offer: option("--scenario") == "update" || args.contains("--verify-isolation")))
        let first = try JSONDecoder().decode(NetworkProfile.self, from: Data(#"{"id":"preview-first","name":"研发网络 · 合成预览","device":"preview-mac","networks":["192.0.2.10/24"],"fingerprint":"a012b345c678d901e234f567a890b123c456d789e012f345a678b901c234d567e890","expiresAt":"2030-01-01T00:00:00Z","importedAt":"2026-01-01T00:00:00Z","version":"preview","digest":"preview"}"#.utf8))
        let second = try JSONDecoder().decode(NetworkProfile.self, from: Data(#"{"id":"preview-second","name":"家庭网络 · 合成预览","device":"preview-mac","networks":["198.51.100.10/24"],"fingerprint":"preview","expiresAt":"2030-01-01T00:00:00Z","importedAt":"2026-01-01T00:00:00Z","version":"preview","digest":"preview"}"#.utf8))
        model.profiles = [first, second]; model.selectedID = first.id
        model.authorization = try JSONDecoder().decode(AuthorizationState.self, from: Data(#"{"available":true}"#.utf8))
        let scenario = option("--scenario", fallback: "connected")
        let snapshot = option("--snapshot")
        let peers = try JSONDecoder().decode([KnownPeer].self, from: Data(#"[{"name":"开发主机","addresses":["192.0.2.12"],"pending":false},{"name":"文件服务器","addresses":["192.0.2.20"],"pending":false},{"name":"等待握手的测试节点","addresses":["192.0.2.30"],"pending":true}]"#.utf8))
        Task { @MainActor in
            if args.contains("--verify-isolation") {
                do {
                    try await AuthorizationRunner.execute(AuthorizationPlan.uninstall())
                    fatalError("Preview allowed a system operation")
                } catch let problem as BackendProblem {
                    precondition(problem.code == "preview_only")
                } catch { fatalError("Unexpected isolation error: \(error)") }
                await model.manageAuthorization(removing: true)
                precondition(model.problem?.code == "preview_only" && !model.busy && backend.calls == 0)
                model.problem = nil
                await model.setNotifications(true)
                precondition(model.problem == nil && model.notificationText == "合成预览不修改系统通知或偏好设置。" && !model.notificationsEnabled)
                await model.setNotifications(false)
                precondition(!model.notificationsEnabled && backend.calls == 0)
                await model.sendTestNotification()
                precondition(model.problem == nil && model.notificationText == "合成预览不发送系统通知。" && !model.notificationsBusy && backend.calls == 0)
                model.setLaunchAtLogin(true)
                precondition(model.loginItemState == .unavailable && model.loginItemNotice != nil && backend.calls == 0)
                await model.checkForUpdates(); await model.installUpdate()
                precondition(model.updateState == .failed("合成预览不下载或安装更新。", model.availableUpdate) && backend.calls == 0)
                print("PASS preview isolation: authorization runner, uninstall flow, notifications, test notification, login item and software update rejected; no backend calls")
                app.stop(nil)
                app.postEvent(NSEvent.otherEvent(with: .applicationDefined, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil, subtype: 0, data1: 0, data2: 0)!, atStart: false)
                return
            }
            if ["connected", "other", "busy", "unavailable"].contains(scenario) {
                model.status = ConnectionStatus(state: "started", profileID: first.id, error: nil, peers: peers, startedAt: "2026-11-05T02:00:00Z")
                if scenario == "other" { model.selectedID = second.id }
                if scenario == "busy" { model.busy = true; model.connectionBusy = true }
                // Synthetic, documentation-range addresses only.
                model.events = try! JSONDecoder().decode([ConnectionEvent].self, from: Data(#"[{"time":"2026-11-05T02:00:00Z","code":"profile_imported"},{"time":"2026-11-05T02:00:03Z","code":"tunnel_started"},{"time":"2026-11-05T02:10:00Z","code":"node_probe_finished"}]"#.utf8))
                model.kernelLogs = try! JSONDecoder().decode(KernelLogPage.self, from: Data(#"{"available":true,"entries":[{"seq":1,"time":"2026-11-05T02:00:02Z","level":"info","message":"Main HostMap created","fields":[{"key":"networks","value":"[192.0.2.10/24]"}]},{"seq":2,"time":"2026-11-05T02:00:03Z","level":"info","message":"Nebula interface is active","fields":[{"key":"interface","value":"utun7"},{"key":"networks","value":"[192.0.2.10/24]"},{"key":"version","value":"合成预览"}]},{"seq":3,"time":"2026-11-05T02:00:05Z","level":"info","message":"Handshake message received","fields":[{"key":"certName","value":"开发主机"},{"key":"vpnAddrs","value":"[192.0.2.12]"},{"key":"udpAddr","value":"198.51.100.20:4242"},{"key":"handshake.stage","value":"2"}],"hidden":1},{"seq":4,"time":"2026-11-05T02:00:20Z","level":"warn","message":"Handshake timed out","fields":[{"key":"vpnAddrs","value":"[192.0.2.30]"},{"key":"initiatorIndex","value":"1234567"}]},{"seq":5,"time":"2026-11-05T02:01:00Z","level":"error","message":"Failed to send handshake message","fields":[{"key":"error","value":"合成错误：network is unreachable"}],"hidden":2}]}"#.utf8))
            }
            if scenario.hasPrefix("monitor") {
                // Synthetic five-minute history: a steady node, a jittery one with losses, a slow one.
                let monitored = try! JSONDecoder().decode([KnownPeer].self, from: Data(#"[{"name":"开发主机","addresses":["192.0.2.12"],"pending":false},{"name":"文件服务器","addresses":["192.0.2.20"],"pending":false},{"name":"海外中继","addresses":["192.0.2.40"],"pending":false},{"name":"等待握手的测试节点","addresses":["192.0.2.30"],"pending":true}]"#.utf8))
                model.status = ConnectionStatus(state: "started", profileID: first.id, error: nil, peers: monitored, startedAt: "2026-11-05T02:00:00Z")
                for i in 0..<60 {
                    let steady = 9 + 1.5 * sin(Double(i) / 4)
                    let jitter: Double? = i % 13 == 7 ? nil : 38 + 22 * sin(Double(i) / 2.5) + Double(i % 5) * 3
                    let slow = 185 + 25 * cos(Double(i) / 6)
                    func sample(_ a: String, _ ms: Double?) -> LatencySample { LatencySample(address: a, status: ms == nil ? "timeout" : "reply", latencyMS: ms) }
                    model.latency.record(LatencyRound(observedAt: "2026-11-05T02:05:00Z", samples: [sample("192.0.2.12", steady), sample("192.0.2.20", jitter), sample("192.0.2.40", slow)]), session: "preview")
                }
                model.latency.expanded = ["192.0.2.20"]
                if scenario == "monitor-unavailable" || scenario == "monitor-blocked" {
                    let blocked = scenario == "monitor-blocked" ? ["192.0.2.12", "192.0.2.20", "192.0.2.40"] : ["192.0.2.20"]
                    if scenario == "monitor-blocked" { model.latency.reset() }
                    model.latency.record(LatencyRound(observedAt: "2026-11-05T02:05:05Z", samples: blocked.map { LatencySample(address: $0, status: "unavailable", latencyMS: nil) }), session: "preview")
                }
            }
            if scenario == "logs-upgrade" {
                model.status = ConnectionStatus(state: "started", profileID: first.id, error: nil, peers: peers, startedAt: "2026-11-05T02:00:00Z")
                model.authorization = try! JSONDecoder().decode(AuthorizationState.self, from: Data(#"{"available":true,"helperRelease":"0.3.1","updateRequired":true}"#.utf8))
                model.kernelLogs = try! JSONDecoder().decode(KernelLogPage.self, from: Data(#"{"available":true,"entries":[]}"#.utf8))
            }
            if scenario == "newer-helper" {
                model.authorization = try! JSONDecoder().decode(AuthorizationState.self, from: Data(#"{"available":true,"helperRelease":"9.9.9","updateRequired":true,"helperNewer":true}"#.utf8))
                model.upgradingAuthorization = args.contains("--review")
            }
            if scenario == "damaged" {
                var broken = second; broken.damaged = BackendProblem(code: "corrupt_store", message: "配置摘要损坏。")
                model.profiles = [first, broken]; model.selectedID = args.contains("--menu") ? first.id : broken.id
                model.status = ConnectionStatus(state: "started", profileID: first.id, error: nil, peers: peers, startedAt: "2026-11-05T02:00:00Z")
            }
            if scenario == "update" { await model.checkForUpdates() }
            if scenario == "empty" { model.profiles = []; model.selectedID = nil }
            if scenario == "missing" || scenario == "unavailable" { model.authorization = .missing }
            if scenario == "failed" || scenario == "failed-other" {
                let error = BackendProblem(code: "cleanup_incomplete", message: "合成错误：连接清理尚未确认，请重试。")
                model.status = ConnectionStatus(state: "failed", profileID: first.id, error: error, peers: [])
                model.problem = error
            }
            if scenario == "recovering" || scenario == "recovering-other" { await model.connectSelected() }
            if scenario.hasSuffix("-other") { model.selectedID = second.id }
            if let rounds = Int(option("--measure")) {
                // From the run loop, not this task: a task occupies the main queue, so nothing the views dispatch would run.
                let count = Int(option("--peers")) ?? 3
                RunLoop.main.perform { MainActor.assumeIsolated { measure(model, rounds: rounds, peers: count); exit(0) } }
                return
            }
            let baselineCalls = backend.calls
            let page = WorkspacePage(rawValue: option("--page", fallback: "overview")) ?? .overview
            let root: AnyView
            if args.contains("--menu") { root = AnyView(MenuContent(model: model)) }
            else if args.contains("--review") { root = AnyView(AuthorizationReviewView(model: model)) }
            else { root = AnyView(MainView(model: model, page: page)) }
            let view = NSHostingView(rootView: root
                .environment(\.colorScheme, dark ? .dark : .light)
                .transaction { if args.contains("--disable-animations") { $0.disablesAnimations = true } })
            let width = args.contains("--menu") ? 356 : max(760, Double(option("--width", fallback: "900")) ?? 900)
            let height = max(args.contains("--menu") ? 400 : 570, Double(option("--height", fallback: args.contains("--menu") ? "680" : "720")) ?? 720)
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: width, height: height),
                styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
            window.title = "Nebula UI Preview · 合成数据 · 不连接"
            window.contentView = view
            window.setContentSize(NSSize(width: width, height: height)); window.center()
            window.isReleasedWhenClosed = false
            if snapshot.isEmpty && !args.contains("--background") { window.makeKeyAndOrderFront(nil); app.activate(ignoringOtherApps: true) }
            else { window.orderBack(nil) }
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
                view.layoutSubtreeIfNeeded()
                guard backend.calls == baselineCalls else { fatalError("Rendering sent a backend request") }
                if !snapshot.isEmpty {
                    guard let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { fatalError("No preview bitmap") }
                    view.cacheDisplay(in: view.bounds, to: bitmap)
                    guard let png = bitmap.representation(using: .png, properties: [:]) else { fatalError("No preview PNG") }
                    do { try png.write(to: URL(fileURLWithPath: snapshot)) }
                    catch { fatalError("Cannot save preview: \(error)") }
                    print("PASS isolated preview: \(scenario) / \(page.rawValue) / \(dark ? "dark" : "light") / \(Int(width)) — no render requests")
                    window.orderOut(nil)
                    app.stop(nil)
                    app.postEvent(NSEvent.otherEvent(with: .applicationDefined, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil, subtype: 0, data1: 0, data2: 0)!, atStart: false)
                }
                withExtendedLifetime(window) {}
            }
        }
        app.run()
    }
}
