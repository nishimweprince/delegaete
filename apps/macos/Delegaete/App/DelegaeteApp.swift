import AppKit
import SwiftUI

// Use the SwiftUI property wrapper when the SDK also declares a State macro.
typealias ViewState<Value> = SwiftUI.State<Value>

@main
struct DelegaeteApp: App {
    @ViewState private var model = AppModel()

    var body: some Scene {
        WindowGroup("Delegaete", id: "main") {
            MainView(model: model)
                .frame(minWidth: 800, minHeight: 560)
                .task { await model.boot() }
                .onReceive(NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)) { _ in
                    model.releaseHotkeys()
                }
        }
        .defaultSize(width: 1050, height: 710)
        .commands {
            CommandMenu("Session") {
                Button("Ask Latest Remote Turn") { Task { await model.askLatest() } }
                    .disabled(model.status?.state != .active && model.status?.state != .paused)
                Button("Capture Full Display") { Task { await model.captureSnapshot() } }
                    .disabled(!model.canCaptureSnapshot)
                Button("Cancel Generation") { Task { await model.cancel() } }
                    .disabled(model.activeAnswer == nil)
                Divider()
                Button("Stop Session") { Task { await model.end() } }
                    .disabled(model.status == nil)
                Button("Export Generation Timings…") { Task { await model.exportGenerationTimings() } }
            }
        }

        Settings {
            TabView {
                ShortcutsSettings(model: model)
                    .tabItem { Label("Shortcuts", systemImage: "keyboard") }
                DeveloperSettings()
                    .tabItem { Label("Developer", systemImage: "wrench.and.screwdriver") }
            }.frame(width: 500, height: 320)
        }
    }
}
