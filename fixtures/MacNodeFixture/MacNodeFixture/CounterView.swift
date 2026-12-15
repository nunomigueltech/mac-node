import SwiftUI

struct CounterView: View {
    @State private var counter = Counter()

    var body: some View {
        VStack(spacing: 16) {
            Text("Count: \(counter.count)")
                .accessibilityIdentifier("countLabel")
            Button("Increment") {
                counter.increment()
            }
            // Large text (17 pt semibold) needs less contrast, which the accessibility audit asks for.
            .font(.headline)
            .accessibilityIdentifier("incrementButton")
        }
        .padding()
    }
}
