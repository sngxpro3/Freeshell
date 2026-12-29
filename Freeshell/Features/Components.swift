import SwiftUI
import UIKit
import UniformTypeIdentifiers
import SwiftTerm
import FreeshellKit

extension UIColor {
    /// 从 `#RRGGBB` 构造；非法时回退黑色。
    convenience init(hex: String) {
        let rgb = TerminalThemePalette.rgbComponents(hex) ?? (0, 0, 0)
        self.init(red: CGFloat(rgb.red) / 255, green: CGFloat(rgb.green) / 255,
                  blue: CGFloat(rgb.blue) / 255, alpha: 1)
    }
}

/// 终端主题（App 层）：包装 FreeshellKit 的 TerminalThemePalette，
/// 提供 UIColor 与 SwiftTerm ANSI 调色板。内置与导入主题共用。
struct TerminalTheme: Identifiable, Equatable {
    let palette: TerminalThemePalette

    var id: String { palette.id }
    var nameKey: String { palette.nameKey ?? "" }
    var displayName: String { palette.name }
    /// 内置主题走本地化名，导入主题用其自带名称。
    func label(_ lm: LanguageManager) -> String {
        nameKey.isEmpty ? displayName : lm.t(nameKey)
    }
    var background: UIColor { UIColor(hex: palette.background) }
    var foreground: UIColor { UIColor(hex: palette.foreground) }
    var cursor: UIColor { UIColor(hex: palette.cursor) }

    /// 16 色 ANSI 调色板（SwiftTerm Color，8 位分量构造）。
    var ansiColors: [SwiftTerm.Color] {
        palette.ansiColors.map { hex in
            let rgb = TerminalThemePalette.rgbComponents(hex) ?? (0, 0, 0)
            return SwiftTerm.Color(red8: UInt16(rgb.red), green8: UInt16(rgb.green),
                                   blue8: UInt16(rgb.blue))
        }
    }

    static func == (lhs: TerminalTheme, rhs: TerminalTheme) -> Bool {
        lhs.palette == rhs.palette
    }

    static func all(custom: [TerminalThemePalette] = []) -> [TerminalTheme] {
        TerminalThemeCatalog.all(custom: custom).map(TerminalTheme.init)
    }

    static func theme(id: String, custom: [TerminalThemePalette] = []) -> TerminalTheme {
        let palette = TerminalThemeCatalog.palette(id: id, custom: custom)
            ?? TerminalThemeCatalog.resolve(hostThemeID: "", globalThemeID: id, custom: custom)
        return TerminalTheme(palette: palette)
    }

    /// 最终生效主题：每主机（空=跟随全局）> 全局 > 兜底。
    static func resolved(hostThemeID: String, globalThemeID: String,
                         custom: [TerminalThemePalette] = []) -> TerminalTheme {
        TerminalTheme(palette: TerminalThemeCatalog.resolve(
            hostThemeID: hostThemeID, globalThemeID: globalThemeID, custom: custom))
    }
}

struct PercentBar: View {
    var percent: Double
    var color: SwiftUI.Color = .green
    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                RoundedRectangle(cornerRadius: 4).fill(SwiftUI.Color.secondary.opacity(0.2))
                RoundedRectangle(cornerRadius: 4)
                    .fill(percent > 90 ? SwiftUI.Color.red : (percent > 70 ? SwiftUI.Color.orange : color))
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
        .background(SwiftUI.Color.secondary.opacity(0.08))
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

import QuickLook

/// QuickLook 预览（图片/PDF/文档），iOS 14 可用。
struct QuickLookPreview: UIViewControllerRepresentable {
    var url: URL

    func makeCoordinator() -> Coordinator { Coordinator(url: url) }

    func makeUIViewController(context: Context) -> QLPreviewController {
        let controller = QLPreviewController()
        controller.dataSource = context.coordinator
        return controller
    }

    func updateUIViewController(_ controller: QLPreviewController, context: Context) {
        context.coordinator.url = url
        controller.reloadData()
    }

    final class Coordinator: NSObject, QLPreviewControllerDataSource {
        var url: URL
        init(url: URL) { self.url = url }
        func numberOfPreviewItems(in controller: QLPreviewController) -> Int { 1 }
        func previewController(_ controller: QLPreviewController,
                               previewItemAt index: Int) -> QLPreviewItem {
            url as NSURL
        }
    }
}

/// 多选文件选择器（批量上传）。
struct MultiDocumentPicker: UIViewControllerRepresentable {
    var onPick: ([URL]) -> Void
    func makeCoordinator() -> Coordinator { Coordinator(onPick: onPick) }
    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.data, .text],
                                                    asCopy: true)
        picker.delegate = context.coordinator
        picker.allowsMultipleSelection = true
        return picker
    }
    func updateUIViewController(_ vc: UIDocumentPickerViewController, context: Context) {}
    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        let onPick: ([URL]) -> Void
        init(onPick: @escaping ([URL]) -> Void) { self.onPick = onPick }
        func documentPicker(_ controller: UIDocumentPickerViewController,
                            didPickDocumentsAt urls: [URL]) {
            onPick(urls)
        }
    }
}

import CoreImage
import AVFoundation

/// 二维码生成（脱敏主机分享）。
enum QRCode {
    static func image(for payload: String, size: CGFloat = 260) -> UIImage? {
        guard let filter = CIFilter(name: "CIQRCodeGenerator") else { return nil }
        filter.setValue(Data(payload.utf8), forKey: "inputMessage")
        filter.setValue("M", forKey: "inputCorrectionLevel")
        guard let output = filter.outputImage else { return nil }
        let scale = size / output.extent.width
        let scaled = output.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        let context = CIContext()
        guard let cgImage = context.createCGImage(scaled, from: scaled.extent) else {
            return nil
        }
        return UIImage(cgImage: cgImage)
    }
}

/// 二维码扫码（相机），扫到即回调并停止。
struct QRScannerView: UIViewControllerRepresentable {
    var onScan: (String) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(onScan: onScan) }

    func makeUIViewController(context: Context) -> UIViewController {
        let controller = UIViewController()
        let session = AVCaptureSession()
        context.coordinator.session = session
        guard let device = AVCaptureDevice.default(for: .video),
              let input = try? AVCaptureDeviceInput(device: device),
              session.canAddInput(input) else {
            return controller
        }
        session.addInput(input)
        let output = AVCaptureMetadataOutput()
        guard session.canAddOutput(output) else { return controller }
        session.addOutput(output)
        output.setMetadataObjectsDelegate(context.coordinator, queue: .main)
        output.metadataObjectTypes = [.qr]
        let preview = AVCaptureVideoPreviewLayer(session: session)
        preview.videoGravity = .resizeAspectFill
        preview.frame = controller.view.bounds
        context.coordinator.previewLayer = preview
        controller.view.layer.addSublayer(preview)
        DispatchQueue.global(qos: .userInitiated).async { session.startRunning() }
        return controller
    }

    func updateUIViewController(_ controller: UIViewController, context: Context) {
        context.coordinator.previewLayer?.frame = controller.view.bounds
    }

    static func dismantleUIViewController(_ controller: UIViewController,
                                          coordinator: Coordinator) {
        coordinator.session?.stopRunning()
    }

    final class Coordinator: NSObject, AVCaptureMetadataOutputObjectsDelegate {
        let onScan: (String) -> Void
        var session: AVCaptureSession?
        var previewLayer: AVCaptureVideoPreviewLayer?
        private var delivered = false
        init(onScan: @escaping (String) -> Void) { self.onScan = onScan }

        func metadataOutput(_ output: AVCaptureMetadataOutput,
                            didOutput metadataObjects: [AVMetadataObject],
                            from connection: AVCaptureConnection) {
            guard !delivered,
                  let object = metadataObjects.first as? AVMetadataMachineReadableCodeObject,
                  let value = object.stringValue else { return }
            delivered = true
            session?.stopRunning()
            onScan(value)
        }
    }
}
