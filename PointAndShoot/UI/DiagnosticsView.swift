import SwiftUI
import UIKit

/// The Diagnostics log. It used to be one SwiftUI `Text` of up to 3000 lines (crash stacks
/// alone run to 6000 characters), and laying that out took about a minute and blocked the
/// screen (the owner: "diagnostic logs take like 1 min to render… make it non blocking so i
/// can still copy while it renders"). Now:
/// - a `UITextView` shows it: TextKit lays out only what's on screen, selection still works,
///   and it opens scrolled to the newest lines;
/// - Copy and Share read the log straight from `Diag`, so they work at once, whatever the
///   view is doing.
struct DiagnosticsView: View {
    @State private var text: String?
    @State private var fileURL: URL?
    @State private var copied = false

    var body: some View {
        ZStack {
            LogTextView(text: text ?? "")
                .accessibilityIdentifier("diagnostics.text")
            if text == nil { ProgressView().tint(.secondary) }
        }
        .navigationTitle("Diagnostics")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItemGroup(placement: .bottomBar) {
                Button(copied ? "Copied" : "Copy") {
                    // Straight from the log, never from what's on screen.
                    Diag.text { log in
                        UIPasteboard.general.string = log
                        copied = true
                    }
                }
                .accessibilityIdentifier("diagnostics.copy")
                Spacer()
                if let fileURL {
                    ShareLink(item: fileURL) { Label("Share", systemImage: "square.and.arrow.up") }
                        .accessibilityIdentifier("diagnostics.share")
                }
                Spacer()
                Button("Clear", role: .destructive) {
                    Diag.clear()
                    reload()
                }
            }
        }
        .onAppear(perform: reload)
    }

    private func reload() {
        copied = false
        Diag.text { text = $0 }
        Diag.exportFile { fileURL = $0 }
    }
}

/// A read-only, selectable, scrolling monospaced text view that lays out lazily.
private struct LogTextView: UIViewRepresentable {
    let text: String

    func makeUIView(context: Context) -> UITextView {
        let view = UITextView()
        view.isEditable = false
        view.isSelectable = true
        view.alwaysBounceVertical = true
        view.backgroundColor = .clear
        view.font = .monospacedSystemFont(ofSize: 10, weight: .regular)
        view.textColor = .label
        view.textContainerInset = UIEdgeInsets(top: 12, left: 8, bottom: 12, right: 8)
        view.dataDetectorTypes = []
        view.accessibilityIdentifier = "diagnostics.text"
        return view
    }

    func updateUIView(_ view: UITextView, context: Context) {
        guard view.text != text else { return }
        view.text = text
        // Open on the newest lines.
        DispatchQueue.main.async {
            let end = NSRange(location: max(0, (view.text as NSString).length - 1), length: 1)
            view.scrollRangeToVisible(end)
        }
    }
}
