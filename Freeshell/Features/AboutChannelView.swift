import SwiftUI
import UIKit
import Photos

/// 设置页最下方「官方频道 + 开源仓库」区块（参照 Getipa 的频道卡片）。
/// 二维码由本机 CoreImage 现场生成（复用 Components 的 QRCode），不依赖任何外部图片；
/// 保存到相册走 Photos 的 addOnly 授权，需 Info.plist 的
/// NSPhotoLibraryAddUsageDescription（文案 key 见交付清单 about.photo.permission）。
struct AboutChannelSection: View {
    @EnvironmentObject var lm: LanguageManager
    @State private var feedback: String?
    @State private var feedbackIsError = false
    @State private var showShareQR = false

    static let channelURL = URL(string: "https://t.me/sngxpost")!
    static let repoURL = URL(string: "https://github.com/sngxpro3/Freeshell")!

    /// 高清二维码图（展示时缩小，保存/分享用原图保证可扫）。
    private let qrImage = QRCode.image(for: "https://t.me/sngxpost", size: 720)

    var body: some View {
        Section(header: FSSectionHeader(title: lm.t("about.channel.title"),
                                        icon: "megaphone.fill", tint: .blue)) {
            VStack(spacing: 14) {
                channelHeader
                qrBlock
                channelActions
                if let feedback {
                    Label(feedback,
                          systemImage: feedbackIsError
                            ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                        .font(.caption)
                        .foregroundColor(feedbackIsError ? .red : .green)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                Divider()
                repoRow
            }
            .padding(.vertical, 6)
        }
        .sheet(isPresented: $showShareQR) {
            if let qrImage {
                ShareSheet(items: [qrImage, Self.channelURL])
            } else {
                ShareSheet(items: [Self.channelURL])
            }
        }
    }

    // MARK: - 频道卡片头部

    private var channelHeader: some View {
        HStack(spacing: 12) {
            ZStack {
                Circle().fill(Color.white.opacity(0.22))
                Image(systemName: "paperplane.fill")
                    .font(.system(size: 20, weight: .semibold))
                    .foregroundColor(.white)
            }
            .frame(width: 46, height: 46)
            VStack(alignment: .leading, spacing: 2) {
                Text("@sngxpost").font(.headline).foregroundColor(.white)
                Text(lm.t("about.channel.intro"))
                    .font(.caption).foregroundColor(.white.opacity(0.9))
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer()
            Image(systemName: "chevron.right")
                .font(.caption).foregroundColor(.white.opacity(0.8))
        }
        .padding(14)
        .background(LinearGradient(
            gradient: Gradient(colors: [SwiftUI.Color(red: 0.16, green: 0.62, blue: 0.92),
                                        SwiftUI.Color(red: 0.10, green: 0.45, blue: 0.82)]),
            startPoint: .topLeading, endPoint: .bottomTrailing))
        .cornerRadius(FSDesign.cornerRadius)
        .contentShape(Rectangle())
        .onTapGesture { open(Self.channelURL) }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("@sngxpost, \(lm.t("about.channel.open"))")
        .accessibilityAddTraits(.isButton)
    }

    // MARK: - 二维码

    private var qrBlock: some View {
        VStack(spacing: 8) {
            if let qrImage {
                Image(uiImage: qrImage)
                    .interpolation(.none)
                    .resizable()
                    .frame(width: 168, height: 168)
                    .padding(12)
                    .background(Color.white)
                    .cornerRadius(FSDesign.cornerRadius)
                    .overlay(RoundedRectangle(cornerRadius: FSDesign.cornerRadius)
                                .stroke(FSDesign.border, lineWidth: 0.5))
                    .onTapGesture { open(Self.channelURL) }
                    .accessibilityLabel(lm.t("about.channel.qr.hint"))
                    .accessibilityAddTraits(.isButton)
            } else {
                FSIconTile(systemName: "qrcode", tint: .blue, size: 72)
            }
            Text(lm.t("about.channel.qr.hint"))
                .font(.caption).foregroundColor(.secondary)
            Text("t.me/sngxpost")
                .font(.caption2).foregroundColor(.secondary)
        }
        .frame(maxWidth: .infinity)
    }

    // MARK: - 操作按钮（打开 / 复制 / 保存 / 分享）

    private var channelActions: some View {
        VStack(spacing: 10) {
            Button(action: { open(Self.channelURL) }) {
                Label(lm.t("about.channel.open"), systemImage: "paperplane.fill")
                    .font(.system(size: 15, weight: .semibold))
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 11)
                    .background(SwiftUI.Color(red: 0.13, green: 0.55, blue: 0.88))
                    .foregroundColor(.white)
                    .cornerRadius(12)
            }
            .buttonStyle(PlainButtonStyle())

            HStack(spacing: 10) {
                secondaryButton(title: lm.t("about.channel.copy"), icon: "doc.on.doc") {
                    copy(Self.channelURL.absoluteString,
                         message: lm.t("about.channel.copied"))
                }
                secondaryButton(title: lm.t("about.channel.qr.save"),
                                icon: "square.and.arrow.down") {
                    saveQRToPhotos()
                }
                secondaryButton(title: lm.t("about.channel.qr.share"),
                                icon: "square.and.arrow.up") {
                    showShareQR = true
                }
            }
        }
    }

    private func secondaryButton(title: String, icon: String,
                                 action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 5) {
                Image(systemName: icon).font(.body)
                Text(title).font(.caption2).lineLimit(1).minimumScaleFactor(0.8)
            }
            .foregroundColor(.accentColor)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 10)
            .background(Color.accentColor.opacity(0.10))
            .cornerRadius(12)
            .contentShape(Rectangle())
        }
        .buttonStyle(PlainButtonStyle())
    }

    // MARK: - 开源仓库

    private var repoRow: some View {
        HStack(spacing: 12) {
            Button(action: { open(Self.repoURL) }) {
                HStack(spacing: 12) {
                    FSIconTile(systemName: "chevron.left.forwardslash.chevron.right",
                               tint: .purple, size: 40)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(lm.t("about.repo.title"))
                            .font(.subheadline).fontWeight(.semibold)
                            .foregroundColor(.primary)
                        Text("github.com/sngxpro3/Freeshell")
                            .font(.caption).foregroundColor(.secondary).lineLimit(1)
                        Text(lm.t("about.repo.intro"))
                            .font(.caption2).foregroundColor(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(PlainButtonStyle())
            .accessibilityLabel(lm.t("about.repo.open"))
            Spacer()
            Button(action: {
                copy(Self.repoURL.absoluteString, message: lm.t("about.repo.copied"))
            }) {
                Image(systemName: "doc.on.doc")
                    .foregroundColor(.accentColor)
                    .frame(width: 36, height: 36)
                    .background(Color.accentColor.opacity(0.10))
                    .cornerRadius(10)
            }
            .buttonStyle(PlainButtonStyle())
            .accessibilityLabel(lm.t("about.channel.copy"))
            Button(action: { open(Self.repoURL) }) {
                Image(systemName: "arrow.up.right")
                    .foregroundColor(.white)
                    .frame(width: 36, height: 36)
                    .background(Color.accentColor)
                    .cornerRadius(10)
            }
            .buttonStyle(PlainButtonStyle())
            .accessibilityLabel(lm.t("about.repo.open"))
        }
    }

    // MARK: - 动作

    private func open(_ url: URL) {
        UIApplication.shared.open(url)
    }

    private func copy(_ text: String, message: String) {
        UIPasteboard.general.string = text
        showFeedback(message, isError: false)
    }

    private func saveQRToPhotos() {
        guard let qrImage else {
            showFeedback(lm.t("about.channel.qr.save.failed"), isError: true)
            return
        }
        PHPhotoLibrary.requestAuthorization(for: .addOnly) { status in
            guard status == .authorized || status == .limited else {
                DispatchQueue.main.async {
                    showFeedback(lm.t("about.channel.qr.save.failed"), isError: true)
                }
                return
            }
            PHPhotoLibrary.shared().performChanges({
                PHAssetCreationRequest.creationRequestForAsset(from: qrImage)
            }) { success, _ in
                DispatchQueue.main.async {
                    showFeedback(success ? lm.t("about.channel.qr.saved")
                                         : lm.t("about.channel.qr.save.failed"),
                                 isError: !success)
                }
            }
        }
    }

    private func showFeedback(_ message: String, isError: Bool) {
        feedback = message
        feedbackIsError = isError
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) {
            if feedback == message { feedback = nil }
        }
    }
}
