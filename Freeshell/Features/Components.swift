import SwiftUI
import UIKit
import UniformTypeIdentifiers

struct TerminalTheme: Identifiable {
    let id: String
    let nameKey: String
    let background: UIColor
    let foreground: UIColor
    let cursor: UIColor

    static let all: [TerminalTheme] = [
        TerminalTheme(id: "midnight", nameKey: "theme.midnight",
                      background: UIColor(red: 0.05, green: 0.07, blue: 0.10, alpha: 1),
                      foreground: UIColor(red: 0.85, green: 0.90, blue: 0.95, alpha: 1),
                      cursor: UIColor(red: 0.18, green: 0.83, blue: 0.55, alpha: 1)),
        TerminalTheme(id: "dracula", nameKey: "theme.dracula",
                      background: UIColor(red: 0.16, green: 0.16, blue: 0.21, alpha: 1),
                      foreground: UIColor(red: 0.97, green: 0.97, blue: 0.95, alpha: 1),
                      cursor: UIColor(red: 1.0, green: 0.47, blue: 0.78, alpha: 1)),
        TerminalTheme(id: "solarized", nameKey: "theme.solarized",
                      background: UIColor(red: 0.0, green: 0.17, blue: 0.21, alpha: 1),
                      foreground: UIColor(red: 0.52, green: 0.60, blue: 0.63, alpha: 1),
                      cursor: UIColor(red: 0.15, green: 0.55, blue: 0.82, alpha: 1)),
        TerminalTheme(id: "paper", nameKey: "theme.paper",
                      background: UIColor(red: 0.98, green: 0.97, blue: 0.94, alpha: 1),
                      foreground: UIColor(red: 0.15, green: 0.15, blue: 0.15, alpha: 1),
                      cursor: UIColor(red: 0.85, green: 0.25, blue: 0.20, alpha: 1)),
        TerminalTheme(id: "matrix", nameKey: "theme.matrix",
                      background: .black,
                      foreground: UIColor(red: 0.0, green: 1.0, blue: 0.25, alpha: 1),
                      cursor: UIColor(red: 0.0, green: 1.0, blue: 0.25, alpha: 1))
    ]

    static func theme(id: String) -> TerminalTheme {
        all.first { $0.id == id } ?? all[0]
    }
}

struct PercentBar: View {
    var percent: Double
    var color: Color = .green
    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                RoundedRectangle(cornerRadius: 4).fill(Color.secondary.opacity(0.2))
                RoundedRectangle(cornerRadius: 4)
                    .fill(percent > 90 ? Color.red : (percent > 70 ? Color.orange : color))
                    .frame(width: geo.size.width * CGFloat(min(max(percent, 0), 100)) / 100)
            }
        }
        .frame(height: 8)
    }
}

struct MetricCard: View {
    var title: String
    var value: String
    var percent: Double?
    var subtitle: String?
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.caption).foregroundColor(.secondary)
            Text(value).font(.title3).bold().lineLimit(1).minimumScaleFactor(0.7)
            if let percent {
                PercentBar(percent: percent)
            }
            if let subtitle {
                Text(subtitle).font(.caption2).foregroundColor(.secondary).lineLimit(2)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.secondary.opacity(0.08))
        .cornerRadius(12)
    }
}

struct EmptyStateView: View {
    var icon: String
    var title: String
    var message: String
    var body: some View {
        VStack(spacing: 10) {
            Image(systemName: icon).font(.largeTitle).foregroundColor(.secondary)
            Text(title).font(.headline)
            Text(message).font(.subheadline).foregroundColor(.secondary)
                .multilineTextAlignment(.center)
        }
        .padding(24)
        .frame(maxWidth: .infinity)
    }
}

/// 分享面板（iOS 14 兼容）。
struct ShareSheet: UIViewControllerRepresentable {
    var items: [Any]
    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }
    func updateUIViewController(_ vc: UIActivityViewController, context: Context) {}
}

/// 文件选择（iOS 14 兼容）。
struct DocumentPicker: UIViewControllerRepresentable {
    var onPick: (URL) -> Void
    func makeCoordinator() -> Coordinator { Coordinator(onPick: onPick) }
    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.data, .text], asCopy: true)
        picker.delegate = context.coordinator
        picker.allowsMultipleSelection = false
        return picker
    }
    func updateUIViewController(_ vc: UIDocumentPickerViewController, context: Context) {}
    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        let onPick: (URL) -> Void
        init(onPick: @escaping (URL) -> Void) { self.onPick = onPick }
        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            if let url = urls.first { onPick(url) }
        }
    }
}
