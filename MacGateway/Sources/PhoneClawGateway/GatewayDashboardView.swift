import PhoneClawRemoteProtocol
import SwiftUI

// MARK: - 桌面网关主窗口仪表盘

struct GatewayDashboardView: View {
    @Bindable var model: GatewayModel
    @State private var selection: GatewaySection? = .providers

    var body: some View {
        dashboardCanvas
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(GatewayTheme.bg.ignoresSafeArea())
            .background(GatewayWindowConfigurator())
    }

    private var dashboardCanvas: some View {
        HStack(spacing: 0) {
            sidebar
            mainArea
        }
        .background(GatewayTheme.bg)
        .tint(GatewayTheme.accentMuted)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .clipped()
    }

    private var selectedSection: GatewaySection { selection ?? .providers }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 34) {
            HStack(spacing: 14) {
                SoftIcon(systemName: "link", color: GatewayTheme.accent, size: 40)
                VStack(alignment: .leading, spacing: 3) {
                    Text("PhoneClaw")
                        .font(.system(size: 18, weight: .regular, design: .rounded))
                        .foregroundStyle(GatewayTheme.textPrimary)
                    Text("Gateway")
                        .font(.system(size: 12, weight: .regular, design: .rounded))
                        .foregroundStyle(GatewayTheme.textTertiary)
                }
            }
            .padding(.top, 38)
            .padding(.leading, 8)

            VStack(spacing: 12) {
                ForEach(GatewaySection.allCases) { item in
                    sidebarButton(item)
                }
            }

            Spacer(minLength: 0)
        }
        .padding(.horizontal, 24)
        .padding(.bottom, 28)
        .frame(width: 230)
    }

    private func sidebarButton(_ item: GatewaySection) -> some View {
        let selected = selectedSection == item
        return Button {
            selection = item
        } label: {
            HStack(spacing: 16) {
                Image(systemName: item.systemImage)
                    .font(.system(size: 15, weight: .regular))
                    .frame(width: 22)
                Text(item.title)
                    .font(.system(size: 14, weight: .regular, design: .rounded))
                Spacer(minLength: 0)
            }
            .foregroundStyle(selected ? GatewayTheme.accent : GatewayTheme.textSecondary)
            .padding(.horizontal, 18)
            .frame(height: 56)
            .background(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(selected ? GatewayTheme.accentSubtle : Color.clear)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private var mainArea: some View {
        ScrollView {
            detailContent
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.leading, 28)
                .padding(.vertical, 42)
                .padding(.trailing, 30)
        }
        .scrollIndicators(.hidden)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    @ViewBuilder
    private var detailContent: some View {
        switch selectedSection {
        case .providers:
            RuntimeSourceWorkspaceView(model: model)
        case .devices:
            LegacyWorkspacePanel(title: "设备", subtitle: "Paired iPhone clients") {
                pairedDevicesPanel
            }
        case .logs:
            LegacyWorkspacePanel(title: "日志", subtitle: "Recent events") {
                runtimePanel
            }
        }
    }

    private var pairedDevicesPanel: some View {
        GatewaySurface(title: "已配对设备", systemImage: "iphone") {
            VStack(alignment: .leading, spacing: 0) {
                if model.pairedDevices.isEmpty {
                    EmptyStateLine(text: "暂无设备")
                } else {
                    ForEach(Array(model.pairedDevices.enumerated()), id: \.element.id) { index, device in
                        HStack(spacing: 10) {
                            Image(systemName: "iphone")
                                .foregroundStyle(GatewayTheme.textSecondary)
                                .frame(width: 18)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(device.name)
                                    .font(.system(size: 14, weight: .medium, design: .rounded))
                                    .foregroundStyle(GatewayTheme.textPrimary)
                                Text(deviceSubtitle(device))
                                    .font(.system(size: 11, weight: .regular, design: .rounded))
                                    .foregroundStyle(GatewayTheme.textTertiary)
                            }
                            Spacer()
                            Button {
                                model.revoke(device)
                            } label: {
                                Image(systemName: "xmark.circle")
                            }
                            .buttonStyle(.borderless)
                            .foregroundStyle(GatewayTheme.textSecondary)
                            .help("撤销")
                        }
                        .padding(.vertical, 12)
                        if index < model.pairedDevices.count - 1 { Hairline() }
                    }
                }
            }
        }
    }

    private var runtimePanel: some View {
        GatewaySurface(title: "运行事件", systemImage: "list.bullet.rectangle") {
            VStack(alignment: .leading, spacing: 0) {
                if model.runtimeEvents.isEmpty {
                    EmptyStateLine(text: "暂无事件")
                } else {
                    ForEach(Array(model.runtimeEvents.prefix(16).enumerated()), id: \.element.id) { index, event in
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            Text(clockTime(event.timestamp))
                                .font(.system(size: 11, weight: .regular, design: .monospaced))
                                .foregroundStyle(GatewayTheme.textTertiary)
                                .frame(width: 72, alignment: .leading)
                            Text(event.message)
                                .font(.system(size: 12, weight: .regular, design: .rounded))
                                .foregroundStyle(GatewayTheme.textSecondary)
                                .lineLimit(2)
                            Spacer(minLength: 0)
                        }
                        .padding(.vertical, 9)
                        if index < min(model.runtimeEvents.count, 16) - 1 { Hairline() }
                    }
                }
            }
        }
    }

    private func deviceSubtitle(_ device: PairedDevice) -> String {
        if let lastSeenAt = device.lastSeenAt {
            return "最近使用 \(relativeTime(lastSeenAt))"
        }
        return "配对于 \(relativeTime(device.pairedAt))"
    }
}
