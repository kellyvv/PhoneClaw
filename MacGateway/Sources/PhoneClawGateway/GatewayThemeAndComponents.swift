import AppKit
import SwiftUI

// MARK: - 桌面网关主题色板与共享基础组件

enum GatewayTheme {
    static let bg = Color(pcLight: "F8F5EF", dark: "15130F")
    static let bgElevated = Color(pcLight: "FFFFFF", dark: "211E19")
    static let bgHover = Color(pcLight: "EAE5DB", dark: "2D2821")
    static let textPrimary = Color(pcLight: "3A342E", dark: "EFE9DF")
    static let textSecondary = Color(pcLight: "70675E", dark: "B9AFA3")
    static let textTertiary = Color(pcLight: "B8ADA0", dark: "756D63")
    static let accent = Color(pcLight: "C77A3F", dark: "D59B63")
    static let accentSubtle = Color(pcLight: "C77A3F", dark: "D59B63").opacity(0.16)
    static let accentMuted = Color(pcLight: "C39660", dark: "C99B68")
    static let accentGreen = Color(pcLight: "7CB87C", dark: "8FD08F")
    static let accentBlue = Color(pcLight: "6F94B8", dark: "8CAFD1")
    static let accentPurple = Color(pcLight: "8D7AA8", dark: "A894C7")
    static let border = Color(pcLight: "E0DED7", dark: "39332A")
    static let borderSubtle = Color(pcLight: "F0EBE2", dark: "2B261F")
    static let danger = Color(pcLight: "9E554D", dark: "E08B80")
}

extension Color {
    init(pcLight: String, dark: String) {
        self.init(NSColor(name: nil) { appearance in
            let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            return NSColor(pcHex: isDark ? dark : pcLight)
        })
    }
}

extension NSColor {
    convenience init(pcHex: String) {
        let hex = pcHex.trimmingCharacters(in: CharacterSet.alphanumerics.inverted)
        var int: UInt64 = 0
        Scanner(string: hex).scanHexInt64(&int)
        let a: UInt64
        let r: UInt64
        let g: UInt64
        let b: UInt64
        switch hex.count {
        case 8:
            a = int >> 24
            r = int >> 16 & 0xFF
            g = int >> 8 & 0xFF
            b = int & 0xFF
        default:
            a = 255
            r = int >> 16
            g = int >> 8 & 0xFF
            b = int & 0xFF
        }
        self.init(
            srgbRed: CGFloat(r) / 255,
            green: CGFloat(g) / 255,
            blue: CGFloat(b) / 255,
            alpha: CGFloat(a) / 255
        )
    }
}

struct SoftIcon: View {
    let systemName: String
    let color: Color
    let size: CGFloat

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: size * 0.28, style: .continuous)
                .fill(color.opacity(0.10))
            Image(systemName: systemName)
                .font(.system(size: size * 0.42, weight: .regular))
                .foregroundStyle(color)
        }
        .frame(width: size, height: size)
    }
}

struct LegacyWorkspacePanel<Content: View>: View {
    let title: String
    let subtitle: String
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 24) {
            VStack(alignment: .leading, spacing: 7) {
                Text(title)
                    .font(.system(size: 24, weight: .semibold, design: .rounded))
                    .foregroundStyle(GatewayTheme.textPrimary)
                Text(subtitle)
                    .font(.system(size: 13, weight: .regular, design: .rounded))
                    .foregroundStyle(GatewayTheme.textTertiary)
            }
            content
        }
        .padding(.horizontal, 36)
        .padding(.vertical, 34)
        .frame(maxWidth: 1010, alignment: .leading)
        .background(GatewayTheme.bgElevated, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .stroke(GatewayTheme.borderSubtle, lineWidth: 1)
        )
    }
}

struct GatewaySurface<Content: View>: View {
    let title: String
    let systemImage: String
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Image(systemName: systemImage)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(GatewayTheme.accentMuted)
                Text(title)
                    .font(.system(size: 14, weight: .semibold, design: .rounded))
                    .foregroundStyle(GatewayTheme.textPrimary)
            }
            content
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .fill(GatewayTheme.bgElevated)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .stroke(GatewayTheme.borderSubtle, lineWidth: 1)
        )
        .shadow(color: Color.black.opacity(0.05), radius: 14, x: 0, y: 8)
    }
}

struct WorkspacePrimaryButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 13, weight: .regular, design: .rounded))
            .foregroundStyle(Color.white)
            .padding(.horizontal, 18)
            .frame(height: 42)
            .background(
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .fill(GatewayTheme.accent)
                    .opacity(configuration.isPressed ? 0.82 : 1)
            )
    }
}

struct WorkspaceSecondaryButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 12, weight: .regular, design: .rounded))
            .foregroundStyle(GatewayTheme.textSecondary)
            .padding(.horizontal, 15)
            .frame(height: 36)
            .background(
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .fill(GatewayTheme.bgElevated.opacity(configuration.isPressed ? 0.7 : 1))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .stroke(GatewayTheme.borderSubtle, lineWidth: 1)
            )
    }
}

struct GatewayPrimaryButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 13, weight: .regular, design: .rounded))
            .foregroundStyle(GatewayTheme.bg)
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .background(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(GatewayTheme.accent)
                    .opacity(configuration.isPressed ? 0.82 : 1)
            )
    }
}

struct GatewaySecondaryButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 13, weight: .regular, design: .rounded))
            .foregroundStyle(GatewayTheme.textSecondary)
            .padding(.horizontal, 11)
            .padding(.vertical, 7)
            .background(
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .fill(GatewayTheme.bgHover.opacity(configuration.isPressed ? 0.9 : 0.62))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .stroke(GatewayTheme.borderSubtle, lineWidth: 1)
            )
    }
}

struct GatewayQuietButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 12, weight: .regular, design: .rounded))
            .foregroundStyle(GatewayTheme.textSecondary)
            .padding(.horizontal, 9)
            .padding(.vertical, 6)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(GatewayTheme.bgHover.opacity(configuration.isPressed ? 0.7 : 0.38))
            )
    }
}

struct GatewayIconButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 13, weight: .semibold))
            .foregroundStyle(GatewayTheme.textSecondary)
            .frame(width: 32, height: 32)
            .background(
                Circle()
                    .fill(GatewayTheme.bgHover.opacity(configuration.isPressed ? 0.9 : 0.62))
            )
    }
}

struct StatusBadge: View {
    let title: String
    let color: Color

    var body: some View {
        HStack(spacing: 6) {
            Circle()
                .fill(color)
                .frame(width: 8, height: 8)
            Text(title)
                .font(.system(size: 11, weight: .semibold, design: .rounded))
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(
            Capsule()
                .fill(color.opacity(0.12))
        )
    }
}

struct EmptyStateLine: View {
    let text: String

    var body: some View {
        Text(text)
            .font(.system(size: 13, weight: .regular, design: .rounded))
            .foregroundStyle(GatewayTheme.textTertiary)
            .padding(.vertical, 10)
    }
}

struct Hairline: View {
    var body: some View {
        Rectangle()
            .fill(GatewayTheme.borderSubtle)
            .frame(height: 1)
    }
}

func relativeTime(_ date: Date) -> String {
    let formatter = RelativeDateTimeFormatter()
    formatter.unitsStyle = .short
    return formatter.localizedString(for: date, relativeTo: Date())
}

func clockTime(_ date: Date) -> String {
    let formatter = DateFormatter()
    formatter.timeStyle = .medium
    formatter.dateStyle = .none
    return formatter.string(from: date)
}
