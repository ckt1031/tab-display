import SwiftUI

@main
struct TabDisplayApp: App {
    @StateObject private var model = AppModel()

    var body: some Scene {
        MenuBarExtra {
            MenuView(model: model)
        } label: {
            Image(nsImage: MenuBarIcon.image(connected: isConnected))
        }
        .menuBarExtraStyle(.window)

#if DEBUG
        Window("Tab Display Latency", id: "latency") {
            LatencyView(model: model)
        }
#endif
    }

    private var isConnected: Bool {
        if case .connected = model.status { return true }
        return false
    }
}
