import SwiftUI

struct SettingsView: View {
    let api: any TinkeeperAPI

    var body: some View {
        ContentUnavailableView("Settings", systemImage: "slider.horizontal.3", description: Text("Not built yet"))
    }
}
