import SwiftUI

struct DropTargetView: View {
    @State private var droppedFileName: String?

    var body: some View {
        VStack(spacing: 8) {
            Text("Drop a file here")
                .multilineTextAlignment(.center)
                .padding()
                .frame(minWidth: 200, minHeight: 80)
                .background(.quaternary, in: RoundedRectangle(cornerRadius: 8))
                .dropDestination(for: URL.self) { urls, _ in
                    droppedFileName = urls.first?.lastPathComponent
                    return droppedFileName != nil
                }
                .accessibilityIdentifier("dropTarget")
            Text("Dropped: \(droppedFileName ?? "none")")
                .accessibilityIdentifier("dropLabel")
        }
    }
}
