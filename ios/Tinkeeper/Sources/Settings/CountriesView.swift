import SwiftUI

/// Of which countries this iPhone keeps the products. Only without a server, which otherwise has them.
struct CountriesView: View {
    let files: ProductFiles

    @State private var states: [ProductFiles.Country: ProductFiles.State] = [:]

    var body: some View {
        List {
            Section {
                ForEach(ProductFiles.Country.allCases) { country in
                    Toggle(isOn: isOn(country)) {
                        Text(country.name)
                        if let text = text(country) { Text(text) }
                    }
                    .disabled(states[country] == nil)
                }
            } footer: {
                VStack(alignment: .leading, spacing: 8) {
                    Text(.countriesHint)
                    Text(.countriesSource)
                }
            }
        }
        .navigationTitle(.countriesTitle)
        .navigationBarTitleDisplayMode(.inline)
        .task {
            // They can be loading already, and there is nobody else to tell when that ends.
            while !Task.isCancelled {
                await load()
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }

    private func isOn(_ country: ProductFiles.Country) -> Binding<Bool> {
        Binding { states[country, default: .off] != .off } set: { isOn in
            states[country] = isOn ? .waiting : .off
            Task {
                await files.turn(country, on: isOn)
                // Goes on when this page is closed.
                await files.update()
            }
        }
    }

    private func text(_ country: ProductFiles.Country) -> String? {
        switch states[country, default: .off] {
        case .off: nil
        case .waiting: String(localized: .countriesWaiting)
        case .loading: String(localized: .commonLoading)
        case .failed: String(localized: .countriesFailed)
        case let .loaded(count, until):
            String(localized: .countriesLoaded(count: count, date: until.formatted(date: .abbreviated, time: .omitted)))
        }
    }

    private func load() async {
        for country in ProductFiles.Country.allCases { states[country] = await files.state(country) }
    }
}
