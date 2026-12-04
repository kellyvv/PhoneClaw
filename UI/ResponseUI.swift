import SwiftUI
import Foundation
import PhoneClawCore

typealias FollowUpSuggestion = FollowUpSuggestionContract

// MARK: - AI 回复视图

struct AIResponseView: View, Equatable {
    let block: ResponseBlock
    let expandedSkillIDs: Set<UUID>
    let isThinkingExpanded: Bool
    let isStreamingResponseText: Bool
    let onToggle: (UUID) -> Void
    let onToggleThinking: () -> Void
    let onRetry: (() -> Void)?
    let followUpSuggestions: [FollowUpSuggestion]
    let onFollowUpSuggestion: (FollowUpSuggestion) -> Void

    static func == (lhs: AIResponseView, rhs: AIResponseView) -> Bool {
        lhs.block == rhs.block
            && lhs.expandedSkillIDs == rhs.expandedSkillIDs
            && lhs.isThinkingExpanded == rhs.isThinkingExpanded
            && lhs.isStreamingResponseText == rhs.isStreamingResponseText
            && (lhs.onRetry != nil) == (rhs.onRetry != nil)
            && lhs.followUpSuggestions == rhs.followUpSuggestions
    }

    private var hasSkill: Bool { !block.skills.isEmpty }
    private var hasThinkingText: Bool {
        guard let thinking = block.thinkingText else { return false }
        return !thinking.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
    private var isPureThinking: Bool {
        !hasSkill && !hasThinkingText && block.responseText == nil && block.isThinking
    }

    var body: some View {
        HStack {
            VStack(alignment: .leading, spacing: 12) {
                if isPureThinking {
                    ThinkingIndicator()
                        .padding(.vertical, 10)
                }

                ForEach(block.skills) { card in
                    SkillCardView(
                        card: card,
                        isExpanded: expandedSkillIDs.contains(card.id),
                        onToggle: { onToggle(card.id) }
                    )
                    .transition(.opacity.combined(with: .scale(scale: 0.95)))
                }

                if let thinking = block.thinkingText, !thinking.isEmpty {
                    ThinkingCardView(
                        text: thinking,
                        isExpanded: isThinkingExpanded,
                        onToggle: onToggleThinking
                    )
                    .transition(.opacity.combined(with: .scale(scale: 0.98)))
                }

                if hasSkill && block.isThinking && block.responseText == nil {
                    ThinkingIndicator()
                }

                if let text = block.responseText {
                    StreamingMarkdownView(
                        renderID: block.id,
                        content: text,
                        isStreaming: isStreamingResponseText
                    )
                }

                if !followUpSuggestions.isEmpty, !block.isThinking {
                    FollowUpSuggestionRow(
                        suggestions: followUpSuggestions,
                        onTap: onFollowUpSuggestion
                    )
                    .padding(.top, 2)
                }

                if let onRetry, !block.isThinking {
                    Button(action: onRetry) {
                        HStack(spacing: 5) {
                            Image(systemName: "arrow.counterclockwise")
                                .font(.system(size: 10, weight: .regular))
                            Text(tr("重新生成", "Regenerate", "再生成"))
                                .font(.system(size: 11))
                        }
                        .foregroundStyle(Theme.quietAction)
                    }
                    .buttonStyle(.plain)
                    .padding(.top, 10)
                }
            }
            .animation(.easeInOut(duration: 0.3), value: block.skills.count)

            Spacer(minLength: Theme.aiMinSpacer)
        }
    }
}

private struct FollowUpSuggestionRow: View {
    let suggestions: [FollowUpSuggestion]
    let onTap: (FollowUpSuggestion) -> Void

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 7) {
                ForEach(suggestions) { suggestion in
                    Button {
                        onTap(suggestion)
                    } label: {
                        Text(suggestion.title)
                            .font(.system(size: 12, weight: .regular, design: .rounded))
                            .foregroundStyle(Theme.textTertiary.opacity(0.9))
                            .lineLimit(1)
                            .padding(.horizontal, 10)
                            .frame(height: 30)
                            .background(Theme.bgHover.opacity(0.34), in: Capsule())
                            .overlay(
                                Capsule()
                                    .strokeBorder(Theme.border.opacity(0.42), lineWidth: 0.5)
                                    .allowsHitTesting(false)
                            )
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .frame(maxWidth: assistantTextMaxWidth, alignment: .leading)
    }

    private var assistantTextMaxWidth: CGFloat {
        #if os(macOS)
        return 620
        #else
        let availableWidth = UIScale.screenWidth - Theme.chatPadH * 2
        return max(280, availableWidth)
        #endif
    }
}
