import AppKit
import SwiftUI

@main struct NebulaApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    /// Not observed here: re-evaluating the scenes on every model change would also redraw
    /// the status item on every display. The views inside observe what they show.
    @State private var model = AppModel()
    var body: some Scene {
        Window("Nebula", id: "main") {
            MainView(model: model).onAppear { delegate.model = model; delegate.mainWindowAppeared() }
        }.defaultSize(width: 900, height: 680)
        .commands {
            CommandGroup(replacing: .newItem) { Button("导入网络…") { model.chooseImport() }.keyboardShortcut("o") }
            // Standard Settings… (⌘,): the configuration page holds the app-wide settings.
            CommandGroup(replacing: .appSettings) {
                Button("设置…") {
                    model.requestedPage = .configuration
                    delegate.openMainWindow?(); NSApp.activate(ignoringOtherApps: true)
                }.keyboardShortcut(",")
            }
            CommandGroup(replacing: .appTermination) { Button("断开并退出 Nebula") { Task { await model.quit() } }.keyboardShortcut("q") }
        }
        MenuBarExtra {
            MenuContent(model: model)
        } label: {
            // The status item lives for the whole app session, unlike the closable main window.
            MenuBarLabel(model: model) { delegate.openMainWindow = $0 }
        }.menuBarExtraStyle(.window)
    }
}

private struct MenuBarLabel: View {
    let model: AppModel
    let register: (@escaping () -> Void) -> Void
    @State private var state: MenuIconState
    @Environment(\.openWindow) private var openWindow
    init(model: AppModel, register: @escaping (@escaping () -> Void) -> Void) {
        self.model = model; self.register = register; _state = State(initialValue: model.menuIconState)
    }
    var body: some View {
        Image(nsImage: NebulaGlyph.image(size: 20, state: state))
            .accessibilityLabel(state.accessibility)
            .onAppear { let open = openWindow; register { open(id: "main") } }
            // Published before the change is applied, hence the hop to the next turn.
            .onReceive(model.objectWillChange.receive(on: DispatchQueue.main)) { state = model.menuIconState }
    }
}
