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
            // The default blue is too light on white for the audit's normal-text contrast; this one is about 7:1.
            .tint(Color(red: 0, green: 0.3, blue: 0.7))
            .accessibilityIdentifier("incrementButton")
        }
        .padding()
    }
}
