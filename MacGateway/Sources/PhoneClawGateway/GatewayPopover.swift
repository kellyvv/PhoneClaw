import AppKit
import PhoneClawRemoteProtocol
import SwiftUI

// MARK: - 菜单栏快捷弹窗

struct GatewayPopover: View {
    @Environment(\.openWindow) private var openWindow
    let model: GatewayModel

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            header

            if !model.pendingApprovals.isEmpty {
                approvals
            }

            runtimeSource

            if !model.pairedDevices.isEmpty {
                pairedDevices
            }

            footer
        }
        .padding(12)
        .frame(width: 306)
        .background(GatewayTheme.bg)
    }

    private var header: some View {
        popoverSurface {
            HStack(spacing: 12) {
                SoftIcon(systemName: "link", color: GatewayTheme.accent, size: 38)
                VStack(alignment: .leading, spacing: 3) {
                    Text("PhoneClaw")
                        .font(.system(size: 15, weight: .regular, design: .rounded))
                        .foregroundStyle(GatewayTheme.textPrimary)
                    Text("Gateway")
                        .font(.system(size: 11, weight: .regular, design: .rounded))
                        .foregroundStyle(GatewayTheme.textTertiary)
                }
                Spacer(minLength: 0)
                StatusBadge(title: statusTitle, color: statusColor)
            }
        }
    }

    private var runtimeSource: some View {
        popoverSurface {
            VStack(alignment: .leading, spacing: 12) {
                Text("当前运行源")
                    .font(.system(size: 11, weight: .regular, design: .rounded))
                    .foregroundStyle(GatewayTheme.textTertiary)

                HStack(spacing: 11) {
                    SoftIcon(systemName: activeProviderIcon, color: activeProviderColor, size: 36)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(activeProviderTitle)
                            .font(.system(size: 14, weight: .regular, design: .rounded))
                            .foregroundStyle(GatewayTheme.textPrimary)
                            .lineLimit(1)
                        Text(activeProviderSubtitle)
                            .font(.system(size: 11, weight: .regular, design: .rounded))
                            .foregroundStyle(GatewayTheme.textTertiary)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 0)
                    Text(activeProviderSummary)
                        .font(.system(size: 12, weight: .regular, design: .rounded))
                        .foregroundStyle(activeProviderSummaryColor)
                        .lineLimit(1)
                }
            }
        }
    }

    private var pairedDevices: some View {
        popoverSurface {
            VStack(alignment: .leading, spacing: 10) {
                Text("已配对设备")
                    .font(.system(size: 11, weight: .regular, design: .rounded))
                    .foregroundStyle(GatewayTheme.textTertiary)

                ForEach(Array(model.pairedDevices.prefix(2))) { device in
                    HStack(spacing: 10) {
                        SoftIcon(systemName: "iphone", color: GatewayTheme.textSecondary, size: 32)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(device.name)
                                .font(.system(size: 13, weight: .regular, design: .rounded))
                                .foregroundStyle(GatewayTheme.textPrimary)
                                .lineLimit(1)
                            Text(deviceSubtitle(device))
                                .font(.system(size: 10, weight: .regular, design: .rounded))
                                .foregroundStyle(GatewayTheme.textTertiary)
                                .lineLimit(1)
                        }
                        Spacer(minLength: 0)
                        Button {
                            model.revoke(device)
                        } label: {
                            Image(systemName: "xmark.circle")
                        }
                        .buttonStyle(GatewayIconButtonStyle())
                        .help("撤销配对")
                    }
                }

                if model.pairedDevices.count > 2 {
                    Text("+ \(model.pairedDevices.count - 2) 台设备")
                        .font(.system(size: 11, weight: .regular, design: .rounded))
                        .foregroundStyle(GatewayTheme.textTertiary)
                }
            }
        }
    }

    private var approvals: some View {
        popoverSurface {
            VStack(alignment: .leading, spacing: 10) {
                Text("配对请求")
                    .font(.system(size: 11, weight: .regular, design: .rounded))
                    .foregroundStyle(GatewayTheme.textTertiary)

                ForEach(model.pendingApprovals) { req in
                    HStack(spacing: 8) {
                        SoftIcon(systemName: "iphone.badge.play", color: GatewayTheme.accent, size: 32)
                        Text(req.name)
                            .font(.system(size: 13, weight: .regular, design: .rounded))
                            .foregroundStyle(GatewayTheme.textPrimary)
                            .lineLimit(1)
                        Spacer(minLength: 0)
                        Button("拒绝") { model.deny(req) }
                            .buttonStyle(GatewaySecondaryButtonStyle())
                        Button("允许") { model.approve(req) }
                            .buttonStyle(GatewayPrimaryButtonStyle())
                    }
                }
            }
        }
    }

    private var footer: some View {
        HStack(spacing: 8) {
            Button {
                openWindow(id: "main")
                NSApp.activate(ignoringOtherApps: true)
            } label: {
                Label("打开", systemImage: "macwindow")
            }
            .buttonStyle(GatewaySecondaryButtonStyle())
            .help("打开主窗口")

            Spacer(minLength: 0)

            Button {
                model.refreshAll()
            } label: {
                Image(systemName: "arrow.clockwise")
            }
            .buttonStyle(GatewayIconButtonStyle())
            .help("刷新")

            Button {
                NSApplication.shared.terminate(nil)
            } label: {
                Image(systemName: "power")
            }
            .buttonStyle(GatewayIconButtonStyle())
            .help("退出")
        }
        .padding(.top, 2)
    }

    private var failed: Bool {
        model.gatewayStatus.hasPrefix("启动失败") || model.providerConfigError != nil
    }

    private var statusTitle: String {
        failed ? "异常" : "运行中"
    }

    private var statusColor: Color {
        failed ? GatewayTheme.danger : GatewayTheme.accentGreen
    }

    private var activeConfig: ProviderConfig? {
        model.providerConfigs.first { $0.enabled }
            ?? model.providerConfigs.first { $0.kind == .ollama }
            ?? model.providerConfigs.first
    }

    private var activeProvider: ProviderStatus? {
        guard let config = activeConfig else {
            return model.providers.first
        }
        return model.providers.first { $0.id == config.name }
            ?? model.providers.first { $0.id == config.kind.defaultID }
            ?? model.providers.first
    }

    private var activeProviderTitle: String {
        activeConfig?.kind.title ?? activeProvider?.id ?? "运行源"
    }

    private var activeProviderSubtitle: String {
        activeConfig?.kind.shortDescription ?? "本地运行环境"
    }

    private var activeProviderIcon: String {
        activeConfig?.kind.systemImage ?? "point.3.connected.trianglepath.dotted"
    }

    private var activeProviderColor: Color {
        if activeProvider?.reachable == false || failed {
            return GatewayTheme.danger
        }
        return activeConfig?.kind == .ollama ? GatewayTheme.accent : GatewayTheme.accentPurple
    }

    private var activeProviderSummary: String {
        if activeProvider?.reachable == false || failed {
            return "不可用"
        }
        let count = activeProvider?.modelCount ?? configuredModelCount
        return count > 0 ? "\(count) 模型" : "读取中"
    }

    private var activeProviderSummaryColor: Color {
        if activeProvider?.reachable == false || failed {
            return GatewayTheme.danger
        }
        return GatewayTheme.textTertiary
    }

    private var configuredModelCount: Int {
        guard let text = activeConfig?.modelsText else { return 0 }
        return text
            .components(separatedBy: CharacterSet(charactersIn: ",\n;"))
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .count
    }

    private func deviceSubtitle(_ device: PairedDevice) -> String {
        if let lastSeenAt = device.lastSeenAt {
            return "最近使用 \(relativeTime(lastSeenAt))"
        }
        return "配对于 \(relativeTime(device.pairedAt))"
    }

    @ViewBuilder
    private func popoverSurface(@ViewBuilder _ content: () -> some View) -> some View {
        content()
            .padding(13)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(GatewayTheme.bgElevated.opacity(0.92))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .stroke(GatewayTheme.borderSubtle, lineWidth: 1)
            )
    }
}
