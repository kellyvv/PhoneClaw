import SwiftUI

// MARK: - 设置与技能页共用组件及样式常量

struct InfoDisclosureOverlay: View {
    let title: String
    let message: String
    let onDismiss: () -> Void

    var body: some View {
        ZStack {
            Color.black.opacity(0.22)
                .ignoresSafeArea()
                .contentShape(Rectangle())
                .onTapGesture(perform: onDismiss)

            VStack(alignment: .leading, spacing: 14) {
                HStack(alignment: .top, spacing: 12) {
                    Text(title)
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundStyle(Self.ink)

                    Spacer(minLength: 12)

                    Button(action: onDismiss) {
                        ZStack {
                            Circle()
                                .fill(Self.controlFill)
                                .frame(width: 28, height: 28)
                            Image(systemName: "xmark")
                                .font(.system(size: 9, weight: .semibold))
                                .foregroundStyle(Self.secondary)
                                .opacity(0.72)
                        }
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(Text(tr("关闭", "Close", "閉じる")))
                }

                Text(message)
                    .font(.system(size: 15, weight: .regular))
                    .foregroundStyle(Self.secondary)
                    .lineSpacing(5)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.top, 20)
            .padding(.horizontal, 24)
            .padding(.bottom, 24)
            .frame(maxWidth: 330, alignment: .leading)
            .background(Self.surface, in: RoundedRectangle(cornerRadius: 28, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 28, style: .continuous)
                    .strokeBorder(Self.outline, lineWidth: 1)
                    .allowsHitTesting(false)
            )
            .shadow(color: Color.black.opacity(0.08), radius: 28, y: 14)
            .padding(.horizontal, 34)
        }
    }

    private static let ink = Color(light: "303033", dark: "EEE9DF")
    private static let secondary = Color(light: "6F6A63", dark: "BEB4A8")
    private static let surface = Color(light: "F9F7F1", dark: "24211B").opacity(0.96)
    private static let controlFill = Color(light: "ECE8E0", dark: "343027").opacity(0.84)
    private static let outline = Color(light: "FFFFFF", dark: "3C362C").opacity(0.72)
}

enum SettingsInfoTopic: Identifiable {
    case liveVoice
    case speculativeDecoding

    var id: String {
        switch self {
        case .liveVoice: return "liveVoice"
        case .speculativeDecoding: return "speculativeDecoding"
        }
    }

    var title: String {
        switch self {
        case .liveVoice:
            return tr("语音", "Voice", "音声")
        case .speculativeDecoding:
            return tr("推测解码", "Speculative Decoding", "投機的デコード")
        }
    }

    var message: String {
        switch self {
        case .liveVoice:
            return tr(
                "实时语音和按住说话需要语音识别、语音合成与语音检测模型。",
                "Live voice and hold-to-talk require speech recognition, speech synthesis, and voice detection models.",
                "リアルタイム音声と押して話す機能には、音声認識・音声合成・音声検出のモデルが必要です。"
            )
        case .speculativeDecoding:
            return tr(
                "仅 Gemma 4 可用；部分短回复可能更快，默认关闭。",
                "Available for Gemma 4 only. Some short replies may be faster. Off by default.",
                "Gemma 4 のみで利用できます。短い応答が速くなる場合があります。既定ではオフです。"
            )
        }
    }
}

enum SettingsStyle {
    static let ink = Color(light: "303033", dark: "EEE9DF")
    static let secondary = Color(light: "7A756E", dark: "B9AFA3")
    static let muted = Color(light: "8B857C", dark: "A89F94")
    static let tertiary = Color(light: "B9B0A5", dark: "7F766A")
    static let hairline = Color(light: "E8E2D8", dark: "373128")
    static let downloadProgress = Color(light: "C39660", dark: "C99B68")
    static let controlFill = Color(light: "ECE8E0", dark: "2C2821").opacity(0.76)
    static let selectedFill = Color(light: "FFFFFF", dark: "211E19").opacity(0.72)
    static let segmentThumb = Color(light: "FFFFFF", dark: "3A342B").opacity(0.88)
    static let danger = Color(light: "9E554D", dark: "E08B80")
}

struct SettingsDownloadProgressBar: View {
    let fraction: Double

    var body: some View {
        GeometryReader { proxy in
            ZStack(alignment: .leading) {
                Capsule()
                    .fill(SettingsStyle.hairline)
                Capsule()
                    .fill(SettingsStyle.downloadProgress)
                    .frame(width: max(3, proxy.size.width * min(1, max(0, fraction))))
            }
        }
        .frame(height: 3)
    }
}

// MARK: - 自定义分段选择器
//
// 直接用显式 Button 组合替代系统分段控件，使用 matchedGeometryEffect
// 驱动滑块过渡动画，避免 ScrollView 内背景叠层导致点击无响应的问题。

struct CustomSegmentedPicker<Value: Hashable>: View {
    @Binding var selection: Value
    let options: [(value: Value, label: String)]
    @Namespace private var thumbNamespace

    var body: some View {
        HStack(spacing: 0) {
            ForEach(options.indices, id: \.self) { index in
                let option = options[index]
                let isSelected = option.value == selection
                Button {
                    if option.value != selection {
                        withAnimation(.spring(response: 0.28, dampingFraction: 0.85)) {
                            selection = option.value
                        }
                    }
                } label: {
                    Text(option.label)
                        .font(.subheadline.weight(isSelected ? .semibold : .regular))
                        .foregroundStyle(isSelected ? SettingsStyle.ink : SettingsStyle.secondary)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 7)
                        .background(
                            ZStack {
                                if isSelected {
                                    RoundedRectangle(cornerRadius: 8)
                                        .fill(SettingsStyle.segmentThumb)
                                        .matchedGeometryEffect(id: "thumb", in: thumbNamespace)
                                }
                            }
                        )
                        .contentShape(RoundedRectangle(cornerRadius: 8))
                }
                .buttonStyle(.plain)
            }
        }
        .padding(3)
        .background(
            RoundedRectangle(cornerRadius: 10)
                .fill(SettingsStyle.controlFill)
                .allowsHitTesting(false)
        )
    }
}

// MARK: - 设置页标题辅助扩展

extension ConfigurationsView {
    func labelWithInfo(_ title: String, topic: SettingsInfoTopic, compact: Bool = false) -> some View {
        HStack(spacing: compact ? 6 : 7) {
            sectionLabel(title, compact: compact)

            Button {
                activeInfoTopic = topic
            } label: {
                ZStack {
                    Circle()
                        .strokeBorder(SettingsStyle.tertiary.opacity(0.42), lineWidth: 0.8)
                        .frame(width: compact ? 12 : 13, height: compact ? 12 : 13)
                    Text("!")
                        .font(.system(size: compact ? 7 : 7.5, weight: .medium))
                        .foregroundStyle(SettingsStyle.tertiary.opacity(0.62))
                }
            }
            .buttonStyle(.plain)
            .opacity(0.78)
        }
    }

    func sectionLabel(_ title: String, compact: Bool = false) -> some View {
        Text(title)
            .font(.system(size: compact ? 15 : 13, weight: compact ? .regular : .medium))
            .foregroundStyle(compact ? SettingsStyle.ink : SettingsStyle.secondary)
    }
}
