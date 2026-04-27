import SwiftUI

struct LogViewerView: View {
    @ObservedObject var processManager: ProcessManager

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                Text(processManager.logLines.joined(separator: "\n"))
                    .font(.system(size: 11, design: .monospaced))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .id(0)
            }
            .padding(8)
            .background(Color(nsColor: .textBackgroundColor))
            .onChange(of: processManager.logLines.count) { _, newCount in
                if newCount > 0 {
                    withAnimation {
                        proxy.scrollTo(0, anchor: .bottom)
                    }
                }
            }
        }
        .frame(minWidth: 600, minHeight: 400)
    }
}
