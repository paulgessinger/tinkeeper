import SwiftUI

/// One of several ways to filter a list, above it.
struct FilterChip: View {
    let title: String
    let isOn: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.subheadline.weight(.medium))
                .foregroundStyle(isOn ? Theme.background : Theme.ink)
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(isOn ? Theme.ink : Theme.fill, in: .capsule)
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isOn ? .isSelected : [])
    }
}
