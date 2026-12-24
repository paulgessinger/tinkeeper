import SwiftUI

struct LicencesView: View {
    @State private var licences: [Licence] = []

    var body: some View {
        List(licences) { licence in
            NavigationLink(value: SettingsPage.licence(licence)) { Text(verbatim: licence.name) }
        }
        .navigationTitle(.settingsLicences)
        .navigationBarTitleDisplayMode(.inline)
        // A test makes sure that they are there.
        .task { licences = (try? Licence.all()) ?? [] }
    }
}

struct LicenceView: View {
    let licence: Licence

    var body: some View {
        ScrollView {
            Text(verbatim: licence.text)
                .font(.footnote)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(20)
        }
        .navigationTitle(Text(verbatim: licence.name))
        .navigationBarTitleDisplayMode(.inline)
    }
}
