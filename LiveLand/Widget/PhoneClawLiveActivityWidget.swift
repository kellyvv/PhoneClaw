import ActivityKit
import PhoneClawActivityContract
import SwiftUI
import WidgetKit

// MARK: - 设计语言
//
// LiveLand 是系统级语音入口, 不是任务看板；App 内 LIVE Mode 仍是独立实时语音模式。
// 灵动岛只保留三种状态:
//   · Listening: 短岛, 左侧三条 amber 音频柱, 普通理解/回复也保持低反馈。
//   · Skill: 只有真实 tool/skill 执行时才拉长, 左侧三段 amber 环, 右侧“正在执行”。
//   · Result: 最大展开 Live Activity, 纯文本结果预览优先, 不展示来源列表。
// 第三方 Live Activity 会被系统快照/挂起; 这里用状态切换和系统级过渡, 不放自绘帧循环。

@main
struct PhoneClawLiveActivityWidgetBundle: WidgetBundle {
    var body: some Widget {
        PhoneClawLiveLandActivityWidget()
        PhoneClawLiveLandLauncherWidget()
        if #available(iOS 18.0, *) {
            PhoneClawLiveLandControlWidget()
        }
    }
}

let phoneClawLiveLandLaunchURL = LiveLaunchRoute.liveLandURL

private enum LiveTheme {
    static let surface = Color(red: 0.055, green: 0.052, blue: 0.070)
    static let surfaceRaised = Color(red: 0.080, green: 0.076, blue: 0.100)
    static let line = Color.white.opacity(0.11)
    static let primaryText = Color.white.opacity(0.94)
    static let secondaryText = Color.white.opacity(0.58)
    static let skillStatusText = Color.white.opacity(0.36)
    static let tertiaryText = Color.white.opacity(0.36)
    static let signal = Color(red: 1.00, green: 0.62, blue: 0.32)
}

struct PhoneClawLiveLandActivityWidget: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: LiveLandActivityAttributes.self) { context in
            let presentation = LiveIslandPresentation(state: context.state)
            LiveActivityBannerView(presentation: presentation)
                .activityBackgroundTint(LiveTheme.surface)
                .activitySystemActionForegroundColor(.orange)
                .widgetURL(presentation.launchURL)
        } dynamicIsland: { context in
            let presentation = LiveIslandPresentation(state: context.state)
            return DynamicIsland {
                DynamicIslandExpandedRegion(.leading, priority: 2) {
                    if presentation.visualPhase != .result {
                        LiveIslandCoreVisual(
                            presentation: presentation,
                            diameter: presentation.expandedGlyphDiameter
                        )
                    }
                }
                DynamicIslandExpandedRegion(.trailing, priority: 1) {
                    if presentation.visualPhase != .result {
                        if presentation.visualPhase == .skill || presentation.hasStartupConfirmation || presentation.hasUnderstandingAck {
                            LiveIslandSkillStatusLabel(presentation: presentation)
                        }
                    }
                }
                DynamicIslandExpandedRegion(.center, priority: 3) {
                    if presentation.visualPhase == .result {
                        LiveResultExpandedText(presentation: presentation)
                    }
                }
            } compactLeading: {
                if presentation.visualPhase == .result {
                    LiveIslandCoreVisual(presentation: presentation, diameter: 18)
                } else {
                    LiveIslandCoreVisual(
                        presentation: presentation,
                        diameter: presentation.visualPhase == .voice ? 22 : 24
                    )
                }
            } compactTrailing: {
                if presentation.visualPhase == .result {
                    EmptyView()
                } else {
                    LiveIslandCompactTrailing(presentation: presentation)
                }
            } minimal: {
                LiveIslandCoreVisual(presentation: presentation, diameter: 18)
            }
            .widgetURL(presentation.launchURL)
        }
    }
}

// MARK: - 锁屏 / 横幅卡

private struct LiveActivityBannerView: View {
    let presentation: LiveIslandPresentation

    var body: some View {
        LiveMinimalActivityCard(presentation: presentation)
            .padding(.horizontal, 14)
            .padding(.vertical, 11)
            .widgetURL(presentation.launchURL)
    }
}

// MARK: - 共享小件

private struct LiveIslandContentState {
    var phase: String
    var headline: String
    var detail: String
    var entryPoint: String?
    var skillID: String?
    var skillName: String?
    var toolName: String?
    var success: Bool?

    init(state: LiveLandActivityAttributes.ContentState) {
        self.phase = state.phase
        self.headline = state.headline
        self.detail = state.detail
        self.entryPoint = state.entryPoint
        self.skillID = state.skillID
        self.skillName = state.skillName
        self.toolName = state.toolName
        self.success = state.success
    }
}

private struct LiveIslandPresentation {
    let model: LiveIslandPresentationModel
    let state: LiveIslandContentState

    init(state: LiveLandActivityAttributes.ContentState) {
        self.model = LiveIslandPresentationModel(contentState: state)
        self.state = LiveIslandContentState(state: state)
    }

    var phase: String { model.phase }
    var detail: String { model.detail }

    var launchURL: URL {
        phoneClawLiveLandLaunchURL
    }

    var stage: LiveIslandStage { model.stage }
    var primaryLine: String { model.primaryLine }
    var explicitDetail: String { model.explicitDetail }
    var hasStartupConfirmation: Bool { model.hasStartupConfirmation }
    var hasUnderstandingAck: Bool { model.hasUnderstandingAck }
    var visualPhase: LiveIslandVisualPhase { model.visualPhase }
    var moodText: String { model.moodText }
    var skillStatusText: String { model.skillStatusText }

    var accent: LiveAccent {
        switch model.accent {
        case .amber: return .amber
        case .red: return .red
        case .dim: return .dim
        }
    }

    var resultAccessibilityText: String { model.resultAccessibilityText }
    var resultHeadline: String { model.resultHeadline }
    var resultPlainText: String { model.resultPlainText }
    var resultSummary: String { model.resultSummary }

    var expandedGlyphDiameter: CGFloat {
        CGFloat(model.expandedGlyphDiameter)
    }
}

private struct LiveIslandCoreVisual: View {
    let presentation: LiveIslandPresentation
    var diameter: CGFloat

    var body: some View {
        ZStack {
            glyph
                .id(presentation.visualPhase)
                .transition(phaseTransition)
        }
        .frame(width: diameter, height: diameter)
        .animation(.spring(response: 0.46, dampingFraction: 0.84, blendDuration: 0.08), value: presentation.visualPhase)
        .accessibilityLabel(Text(presentation.moodText))
    }

    @ViewBuilder
    private var glyph: some View {
        switch presentation.visualPhase {
        case .voice:
            LiveListeningBarsGlyph(presentation: presentation, diameter: diameter)
        case .skill:
            LiveSkillOrbitGlyph(presentation: presentation, diameter: diameter)
        case .result:
            LiveResultGlyph(presentation: presentation, diameter: diameter)
        case .idle:
            LiveIdleMark(presentation: presentation, diameter: diameter)
        }
    }

    private var phaseTransition: AnyTransition {
        .asymmetric(
            insertion: .scale(scale: 0.72).combined(with: .opacity),
            removal: .scale(scale: 1.08).combined(with: .opacity)
        )
    }
}

private struct LiveListeningBarsGlyph: View {
    let presentation: LiveIslandPresentation
    var diameter: CGFloat

    var body: some View {
        let barWidth = max(diameter * 0.105, 2.4)
        let barSpacing = max(diameter * 0.13, 2.6)

        ZStack {
            Circle()
                .fill(
                    RadialGradient(
                        colors: [
                            presentation.accent.color.opacity(0.16),
                            presentation.accent.color.opacity(0.05),
                            .clear
                        ],
                        center: .center,
                        startRadius: 0,
                        endRadius: diameter * 0.54
                    )
                )
                .frame(width: diameter * 0.96, height: diameter * 0.96)

            HStack(alignment: .center, spacing: barSpacing) {
                listeningBar(width: barWidth, height: max(diameter * 0.42, 8), opacity: 0.86)
                listeningBar(width: barWidth, height: max(diameter * 0.66, 14), opacity: 1.0)
                listeningBar(width: barWidth, height: max(diameter * 0.42, 8), opacity: 0.86)
            }
        }
        .frame(width: diameter, height: diameter)
        .shadow(color: presentation.accent.color.opacity(0.34), radius: max(diameter * 0.16, 3))
    }

    private func listeningBar(width: CGFloat, height: CGFloat, opacity: Double) -> some View {
        RoundedRectangle(cornerRadius: width / 2, style: .continuous)
            .fill(
                LinearGradient(
                    colors: [
                        presentation.accent.color.opacity(0.78 * opacity),
                        presentation.accent.color.opacity(opacity),
                        presentation.accent.color.opacity(0.72 * opacity)
                    ],
                    startPoint: .top,
                    endPoint: .bottom
                )
            )
            .frame(width: width, height: height)
            .overlay(alignment: .top) {
                Capsule()
                    .fill(Color.white.opacity(0.22 * opacity))
                    .frame(width: width * 0.48, height: 1)
                    .padding(.top, 1)
            }
    }
}

private struct LiveSkillOrbitGlyph: View {
    let presentation: LiveIslandPresentation
    var diameter: CGFloat

    var body: some View {
        let lineWidth = max(diameter * 0.108, 2.7)
        let ringSize = diameter * 0.82

        ZStack {
            Circle()
                .fill(
                    RadialGradient(
                        colors: [
                            presentation.accent.color.opacity(0.20),
                            presentation.accent.color.opacity(0.07),
                            .clear
                        ],
                        center: .center,
                        startRadius: 0,
                        endRadius: diameter * 0.62
                    )
                )
                .frame(width: diameter * 1.24, height: diameter * 1.24)

            ForEach(Self.ringSegments.indices, id: \.self) { index in
                let segment = Self.ringSegments[index]
                Circle()
                    .trim(from: segment.start, to: segment.end)
                    .stroke(
                        AngularGradient(
                            colors: [
                                presentation.accent.color.opacity(0.70),
                                presentation.accent.color,
                                presentation.accent.color.opacity(0.82)
                            ],
                            center: .center
                        ),
                        style: StrokeStyle(lineWidth: lineWidth, lineCap: .round)
                    )
                    .frame(width: ringSize, height: ringSize)
                    .shadow(color: presentation.accent.color.opacity(0.46), radius: max(diameter * 0.08, 2.0))
            }
        }
        .frame(width: diameter, height: diameter)
        .shadow(color: presentation.accent.color.opacity(0.34), radius: max(diameter * 0.18, 3.2))
    }

    private static let ringSegments: [(start: CGFloat, end: CGFloat)] = [
        (0.06, 0.20),
        (0.29, 0.40),
        (0.53, 0.68),
        (0.79, 0.91)
    ]
}

private struct LiveResultGlyph: View {
    let presentation: LiveIslandPresentation
    var diameter: CGFloat

    var body: some View {
        ZStack {
            Circle()
                .fill(presentation.accent.color.opacity(0.16))
                .frame(width: diameter, height: diameter)

            Circle()
                .stroke(presentation.accent.color.opacity(0.72), lineWidth: max(diameter * 0.075, 1.8))
                .frame(width: diameter * 0.82, height: diameter * 0.82)

            Image(systemName: presentation.state.success == false ? "xmark" : "checkmark")
                .font(.system(size: max(diameter * 0.34, 8), weight: .bold))
                .foregroundStyle(presentation.accent.color)
        }
        .frame(width: diameter, height: diameter)
        .shadow(color: presentation.accent.color.opacity(0.24), radius: max(diameter * 0.10, 2))
    }
}

private struct LiveIslandSkillStatusLabel: View {
    let presentation: LiveIslandPresentation

    var body: some View {
        Text(labelText)
            .font(.system(size: 16, weight: .semibold, design: .default))
            .foregroundStyle(LiveTheme.skillStatusText)
            .lineLimit(1)
            .minimumScaleFactor(0.62)
            .allowsTightening(true)
            .frame(minWidth: 92, alignment: .trailing)
            .padding(.trailing, 12)
            .contentTransition(.opacity)
    }

    private var labelText: String {
        (presentation.hasStartupConfirmation || presentation.hasUnderstandingAck)
            ? presentation.primaryLine
            : presentation.skillStatusText
    }
}

private struct LiveIslandCompactTrailing: View {
    let presentation: LiveIslandPresentation

    var body: some View {
        Group {
            if presentation.visualPhase == .skill {
                Text(presentation.skillStatusText)
                    .font(.system(size: 11, weight: .semibold, design: .default))
                    .foregroundStyle(LiveTheme.skillStatusText)
                    .lineLimit(1)
                    .minimumScaleFactor(0.58)
                    .allowsTightening(true)
                    .fixedSize(horizontal: true, vertical: false)
                    .frame(minWidth: 72, alignment: .trailing)
                    .padding(.trailing, 4)
                    .transition(.move(edge: .trailing).combined(with: .opacity))
            } else if presentation.hasUnderstandingAck {
                Text(presentation.primaryLine)
                    .font(.system(size: 11, weight: .semibold, design: .default))
                    .foregroundStyle(LiveTheme.skillStatusText)
                    .lineLimit(1)
                    .minimumScaleFactor(0.58)
                    .allowsTightening(true)
                    .fixedSize(horizontal: true, vertical: false)
                    .frame(minWidth: 76, alignment: .trailing)
                    .padding(.trailing, 4)
                    .transition(.move(edge: .trailing).combined(with: .opacity))
            } else {
                EmptyView()
            }
        }
    }
}

private struct LiveIdleMark: View {
    let presentation: LiveIslandPresentation
    var diameter: CGFloat

    var body: some View {
        Circle()
            .fill(presentation.accent.dot)
            .frame(width: max(diameter * 0.22, 5), height: max(diameter * 0.22, 5))
    }
}

private struct LiveResultExpandedText: View {
    let presentation: LiveIslandPresentation

    var body: some View {
        Text(presentation.resultPlainText)
            .font(.system(size: 20, weight: .semibold, design: .default))
            .foregroundStyle(LiveTheme.primaryText)
            .lineLimit(4)
            .minimumScaleFactor(0.58)
            .multilineTextAlignment(.leading)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 18)
            .padding(.vertical, 10)
            .accessibilityLabel(Text(presentation.resultAccessibilityText))
    }
}

private struct LiveMinimalActivityCard: View {
    let presentation: LiveIslandPresentation

    var body: some View {
        Group {
            if presentation.visualPhase == .result {
                LiveResultExpandedText(presentation: presentation)
            } else if presentation.hasStartupConfirmation || presentation.hasUnderstandingAck {
                HStack(alignment: .center, spacing: 12) {
                    LiveIslandCoreVisual(presentation: presentation, diameter: 34)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("LiveLand")
                            .font(.system(size: 16, weight: .semibold, design: .default))
                            .foregroundStyle(LiveTheme.primaryText)
                            .lineLimit(1)
                        Text(presentation.primaryLine)
                            .font(.system(size: 13, weight: .medium, design: .default))
                            .foregroundStyle(LiveTheme.secondaryText)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 0)
                }
                .frame(maxWidth: .infinity, alignment: .center)
            } else {
                HStack(alignment: .center, spacing: 12) {
                    LiveIslandCoreVisual(presentation: presentation, diameter: 34)
                    Spacer(minLength: 0)
                    if presentation.visualPhase == .skill {
                        LiveIslandSkillStatusLabel(presentation: presentation)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .center)
            }
        }
        .padding(.horizontal, 1)
    }
}

// MARK: - 状态映射

/// 强调色档位 — LIVE 视觉统一 amber, 失败结果保留 red。
private enum LiveAccent {
    case amber
    case green
    case red
    case dim

    var color: Color {
        switch self {
        case .amber: return LiveTheme.signal
        case .green: return Color(red: 0.48, green: 0.78, blue: 0.58)
        case .red: return Color(red: 0.90, green: 0.42, blue: 0.38)
        case .dim: return .white
        }
    }

    var glyph: Color {
        switch self {
        case .dim: return LiveTheme.secondaryText
        default: return color
        }
    }

    var chipFill: Color {
        switch self {
        case .dim: return .white.opacity(0.08)
        default: return color.opacity(0.14)
        }
    }

    var dot: Color {
        switch self {
        case .amber, .green, .red: return color
        case .dim: return LiveTheme.tertiaryText
        }
    }

    var hasGlow: Bool {
        switch self {
        case .amber, .green, .red: return true
        case .dim: return false
        }
    }
}
