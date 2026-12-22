import SwiftUI

struct StockView: View {
    let api: any TinkeeperAPI

    var body: some View {
        ContentUnavailableView("Stock", systemImage: "square.stack.3d.up", description: Text("Not built yet"))
    }
}
