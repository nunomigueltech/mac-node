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
            .accessibilityIdentifier("incrementButton")
        }
        .padding()
    }
}
