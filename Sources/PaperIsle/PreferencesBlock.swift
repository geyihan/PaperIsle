import SwiftUI

struct PreferencesBlock<Content: View>: View {
    private let title: String
    private let content: Content

    init(_ title: String, @ViewBuilder content: () -> Content) {
        self.title = title
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: MistLayout.interval) {
            Text(title).font(.headline).accessibilityAddTraits(.isHeader)
            VStack(alignment: .leading, spacing: PreferencesLayout.gap) { content }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(PreferencesLayout.gap)
                .background(Ink.wash, in: RoundedRectangle(cornerRadius: PaperLayout.cornerRadius))
        }
    }
}
