import SwiftUI

struct HistoryView: View {
    let api: any TinkeeperAPI

    var body: some View {
        ContentUnavailableView("History", systemImage: "clock", description: Text("Not built yet"))
    }
}
