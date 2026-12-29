import SwiftUI
import UIKit
import FreeshellKit

/// 连接诊断页（项5）：分阶段耗时、失败类别与建议、脱敏复制。
/// 入口：主机详情（占位区按钮/右上角图标）与主机列表长按菜单。
struct DiagnosticsView: View {
    @EnvironmentObject var state: AppState
    @EnvironmentObject var lm: LanguageManager
    @Environment(\.presentationMode) private var presentationMode
    var host: HostProfile
    @StateObject private var diagnostics = ConnectionDiagnostics()
    @State private var copied = false

    var body: some View {
        NavigationView {
            List {
                Section(header: Text(host.name.isEmpty ? host.hostname : host.name),
                        footer: Text(lm.t("diag.note.authAttempt"))) {
                    Text("\(host.username.isEmpty ? "root" : host.username)@\(host.hostname):\(host.port)")
                        .font(.system(.caption, design: .monospaced))
                        .foregroundColor(.secondary)
                    if diagnostics.isRunning {
                        Button(action: { diagnostics.cancel() }) {
                            Label(lm.t("diag.cancel"), systemImage: "stop.circle")
                                .foregroundColor(.red)
                        }
                    } else {
                        Button(action: run) {
                            Label(lm.t(diagnostics.hasRun ? "diag.rerun" : "diag.run"),
                                  systemImage: "waveform.path.ecg")
                        }
                    }
                }

                if !diagnostics.steps.isEmpty {
                    Section(header: Text(lm.t("diag.steps"))) {
                        ForEach(diagnostics.steps) { step in
                            stepRow(step)
                        }
                    }
                    Section(footer: Text(lm.t("diag.copy.note"))) {
                        Button(action: copyReport) {
                            Label(lm.t(copied ? "diag.copied" : "diag.copy"),
                                  systemImage: copied ? "checkmark.circle" : "doc.on.doc")
                        }
                        .disabled(diagnostics.isRunning)
                    }
                }
            }
            .listStyle(InsetGroupedListStyle())
            .navigationBarTitle(lm.t("diag.title"), displayMode: .inline)
            .navigationBarItems(trailing: Button(lm.t("common.close")) {
                diagnostics.cancel()
                presentationMode.wrappedValue.dismiss()
            })
            .onAppear {
                if !diagnostics.hasRun { run() }
            }
            .onDisappear { diagnostics.cancel() }
        }
        .navigationViewStyle(StackNavigationViewStyle())
    }

    @ViewBuilder
    private func stepRow(_ step: DiagStep) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 8) {
                statusIcon(step.status)
                Text(step.title(lm)).font(.body)
                Spacer()
                if let ms = step.durationMs, step.status == .ok || step.status == .failed {
                    Text(String(format: "%.0f ms", ms))
                        .font(.system(.caption, design: .monospaced))
                        .foregroundColor(.secondary)
                } else {
                    Text(lm.t(statusKey(step.status)))
                        .font(.caption).foregroundColor(.secondary)
                }
            }
            if let detail = step.detail, !detail.isEmpty {
                Text(detail)
                    .font(.system(.caption, design: .monospaced))
                    .foregroundColor(.secondary)
                    .lineLimit(2)
            }
            if step.status == .failed, let failure = step.failure {
                Text(lm.t(failure.labelKey))
                    .font(.caption).foregroundColor(.red)
                Text(lm.t(failure.adviceKey))
                    .font(.caption).foregroundColor(.secondary)
            }
        }
        .padding(.vertical, 2)
    }

    @ViewBuilder
    private func statusIcon(_ status: DiagStepStatus) -> some View {
        switch status {
        case .ok:
            Image(systemName: "checkmark.circle.fill").foregroundColor(.green)
        case .failed:
            Image(systemName: "xmark.circle.fill").foregroundColor(.red)
        case .running:
            ProgressView().frame(width: 20, height: 20)
        case .skipped:
            Image(systemName: "minus.circle").foregroundColor(.secondary)
        case .pending:
            Image(systemName: "circle").foregroundColor(.secondary)
        }
    }

    private func statusKey(_ status: DiagStepStatus) -> String {
        switch status {
        case .pending: return "diag.status.pending"
        case .running: return "diag.status.running"
        case .ok: return "diag.status.ok"
        case .failed: return "diag.status.failed"
        case .skipped: return "diag.status.skipped"
        }
    }

    private func run() {
        copied = false
        diagnostics.run(host: host, state: state)
    }

    private func copyReport() {
        UIPasteboard.general.string = diagnostics.redactedReport(lm)
        copied = true
    }
}
