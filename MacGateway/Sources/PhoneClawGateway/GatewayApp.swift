import AppKit
import SwiftUI

// MARK: - PhoneClaw Gateway（macOS 桌面网关客户端入口）

@main
struct PhoneClawGatewayApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @State private var model = GatewayModel()

    var body: some Scene {
        WindowGroup("PhoneClaw Gateway", id: "main") {
            GatewayDashboardView(model: model)
        }
        .defaultSize(width: 1280, height: 854)

        MenuBarExtra("PhoneClaw Gateway", systemImage: "antenna.radiowaves.left.and.right") {
            GatewayPopover(model: model)
        }
        .menuBarExtraStyle(.window)

        Settings {
            ProviderSettingsView(model: model)
        }
    }
}

/// 标准 Mac 客户端：保留 Dock 与主窗口。
final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        GatewayAppIcon.install()
        DispatchQueue.main.async {
            GatewayAppIcon.install()
        }
    }
}

private enum GatewayAppIcon {
    static func install() {
        guard
            let iconURL = iconURL(),
            let icon = NSImage(contentsOf: iconURL)
        else {
            return
        }
        icon.isTemplate = false
        NSApplication.shared.applicationIconImage = icon
        let tileSize = NSApplication.shared.dockTile.size
        let side = max(tileSize.width, tileSize.height, 128)
        let imageView = NSImageView(frame: NSRect(x: 0, y: 0, width: side, height: side))
        imageView.image = icon
        imageView.imageScaling = .scaleProportionallyUpOrDown
        NSApplication.shared.dockTile.contentView = imageView
        NSApplication.shared.dockTile.display()
    }

    private static func iconURL() -> URL? {
        if let bundledURL = Bundle.main.url(forResource: "AppIcon", withExtension: "icns") {
            return bundledURL
        }

        let executableDirectory = Bundle.main.executableURL?.deletingLastPathComponent()
        let resourceDirectory = Bundle.main.resourceURL
        let currentDirectory = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
        let baseDirectories = [executableDirectory, resourceDirectory, currentDirectory].compactMap { $0 }
        let relativePaths = [
            "PhoneClawGateway_PhoneClawGateway.bundle/Contents/Resources/AppIcon.icns",
            "PhoneClawGateway_PhoneClawGateway.bundle/AppIcon.icns"
        ]

        for baseDirectory in baseDirectories {
            for relativePath in relativePaths {
                let candidate = baseDirectory.appendingPathComponent(relativePath)
                if FileManager.default.fileExists(atPath: candidate.path) {
                    return candidate
                }
            }
        }

        return nil
    }
}

private enum GatewayWindowMetrics {
    static let designWidth: CGFloat = 1280
    static let designHeight: CGFloat = 854
    static let designSize = CGSize(width: designWidth, height: designHeight)
    static let minSize = CGSize(width: 1080, height: 720)
}

struct GatewayWindowConfigurator: NSViewRepresentable {
    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        DispatchQueue.main.async {
            context.coordinator.configure(view.window)
        }
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        DispatchQueue.main.async {
            context.coordinator.configure(nsView.window)
        }
    }

    final class Coordinator {
        private var configuredWindows = Set<ObjectIdentifier>()

        func configure(_ window: NSWindow?) {
            guard let window else { return }
            let id = ObjectIdentifier(window)
            guard configuredWindows.insert(id).inserted else { return }
            window.contentMinSize = GatewayWindowMetrics.minSize
            window.setContentSize(GatewayWindowMetrics.designSize)
            window.center()
        }
    }
}

struct ProviderSettingsView: View {
    @Bindable var model: GatewayModel

    var body: some View {
        ZStack {
            GatewayTheme.bg.ignoresSafeArea()
            VStack(spacing: 14) {
                SoftIcon(systemName: "link", color: GatewayTheme.accent, size: 44)
                Text("运行源设置")
                    .font(.system(size: 18, weight: .regular, design: .rounded))
                    .foregroundStyle(GatewayTheme.textPrimary)
                Text("请在主窗口中扫描 Codex CLI 或 Ollama，并选择要同步到 iPhone 的模型。")
                    .font(.system(size: 12, weight: .regular, design: .rounded))
                    .foregroundStyle(GatewayTheme.textTertiary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 320)
            }
            .padding(28)
        }
        .frame(width: 420, height: 260)
    }
}
