import SwiftUI

@main
struct TinkeeperApp: App {
    @State private var model = AppModel.atLaunch()

    var body: some Scene {
        WindowGroup {
            RootView()
                .environment(model)
                .tint(Theme.tint)
                .onOpenURL { model.open($0) }
        }
    }
}
