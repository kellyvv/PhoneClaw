import PhoneClawCore
import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

// MARK: - 主界面聊天列表、自动滚屏与欢迎视图

extension ContentView {
    private var scrollSignal: ScrollSignal {
        let lastMessage = engine.messages.last
        return ScrollSignal(
            lastMessageID: lastMessage?.id,
            lastMessageRole: lastMessage?.role.rawValue,
            messageCount: engine.messages.count,
            lastMessageContentCount: shouldAutoFollowChat ? (lastMessage?.content.count ?? 0) : 0,
            isProcessing: engine.isProcessing
        )
    }

    var welcomeView: some View {
        BrandMarkView(size: UIScale.orbSize)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
            .allowsHitTesting(false)
    }

    var chatList: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: Theme.chatSpacing) {
                    ForEach(displayItems) { item in
                        switch item {
                        case .user(let msg):
                            UserBubble(
                                text: msg.content,
                                images: msg.images.compactMap(\.uiImage),
                                audios: msg.audios
                            )
                            .equatable()
                        case .response(let block):
                            let isLastItem = item.id == displayItems.last?.id
                            let isStreamingResponseText = engine.isProcessing && isLastItem
                            AIResponseView(
                                block: block,
                                expandedSkillIDs: expandedSkillIDs(for: block),
                                isThinkingExpanded: expandedThoughts.contains(block.id),
                                isStreamingResponseText: isStreamingResponseText,
                                onToggle: { toggleExpand($0) },
                                onToggleThinking: { toggleThinking(block.id) },
                                onRetry: isLastItem && canRetry(item: item, block: block)
                                    ? { Task { await engine.retryLastResponse() } }
                                    : nil,
                                followUpSuggestions: isLastItem ? followUpSuggestions(for: item, block: block) : [],
                                onFollowUpSuggestion: applyFollowUpSuggestion
                            )
                            .equatable()
                        }
                    }
                }
                .padding(.horizontal, Theme.chatPadH)
                .padding(.vertical, 20)
            }
            .scrollIndicators(.hidden)
            // 点击消息流空白区域时并行清除 UITextView 文本选区。
            .simultaneousGesture(
                TapGesture().onEnded {
                    #if canImport(UIKit)
                    NotificationCenter.default.post(name: .dismissAssistantTextSelection, object: nil)
                    #endif
                }
            )
            .simultaneousGesture(
                DragGesture(minimumDistance: 8).onChanged { _ in
                    if shouldAutoFollowChat {
                        shouldAutoFollowChat = false
                    }
                }
            )
            .task(id: scrollSignal) {
                let signal = scrollSignal
                await Task.yield()
                guard !Task.isCancelled else { return }
                handleScrollSignal(signal, proxy: proxy)
            }
            .onChange(of: isInputFocused) { _, focused in
                guard focused else { return }
                followKeyboardScroll(proxy, duration: 0.32)
            }
        }
    }

    @MainActor
    private func scrollTo(_ proxy: ScrollViewProxy, animated: Bool = true, duration: Double = 0.22) {
        guard let last = displayItems.last else { return }
        let lastID = last.id
        if animated {
            withAnimation(.easeOut(duration: duration)) {
                proxy.scrollTo(lastID, anchor: .bottom)
            }
        } else {
            proxy.scrollTo(lastID, anchor: .bottom)
        }
    }

    @MainActor
    private func handleScrollSignal(_ signal: ScrollSignal, proxy: ScrollViewProxy) {
        if signal.lastMessageRole == ChatMessage.Role.user.rawValue {
            shouldAutoFollowChat = true
            scrollTo(proxy, animated: true, duration: 0.18)
            return
        }

        guard shouldAutoFollowChat else { return }
        scrollTo(proxy, animated: !signal.isProcessing)
    }

    private func followKeyboardScroll(_ proxy: ScrollViewProxy, duration: Double) {
        keyboardScrollTask?.cancel()
        shouldAutoFollowChat = true
        keyboardScrollTask = Task { @MainActor in
            await Task.yield()
            guard !Task.isCancelled else { return }
            scrollTo(proxy, animated: true, duration: duration)

            let midDelay = UInt64(max(duration * 0.45, 0.10) * 1_000_000_000)
            try? await Task.sleep(nanoseconds: midDelay)
            guard !Task.isCancelled else { return }
            scrollTo(proxy, animated: true, duration: 0.16)

            let settleDelay = UInt64(max(duration * 0.35, 0.08) * 1_000_000_000)
            try? await Task.sleep(nanoseconds: settleDelay)
            guard !Task.isCancelled else { return }
            scrollTo(proxy, animated: false)
        }
    }

    private func toggleExpand(_ id: UUID) {
        withAnimation(.easeInOut(duration: 0.25)) {
            if expandedSkills.contains(id) {
                expandedSkills.remove(id)
            } else {
                expandedSkills.insert(id)
            }
        }
    }

    private func toggleThinking(_ id: UUID) {
        withAnimation(.easeInOut(duration: 0.25)) {
            if expandedThoughts.contains(id) {
                expandedThoughts.remove(id)
            } else {
                expandedThoughts.insert(id)
            }
        }
    }

    private func expandedSkillIDs(for block: ResponseBlock) -> Set<UUID> {
        let ids = block.skills.map(\.id)
        return Set(ids.filter { expandedSkills.contains($0) })
    }

    private func followUpSuggestions(for item: DisplayItem, block: ResponseBlock) -> [FollowUpSuggestion] {
        guard item.id == displayItems.last?.id else { return [] }
        guard !engine.isProcessing, !block.isThinking else { return [] }
        guard block.responseText?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false else {
            return []
        }
        guard inputText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              selectedImages.isEmpty,
              importedAudioSnapshot == nil,
              !audioCapture.isCapturing
        else {
            return []
        }

        return [
            FollowUpSuggestion(
                id: "expand",
                title: tr("展开说说", "Tell me more", "もっと詳しく"),
                prompt: tr("继续展开刚才的回答。", "Tell me more about your last answer.", "さっきの回答をもっと詳しく続けて。"),
                contextAct: .elaborateLastResult,
                targetItemID: item.id
            ),
            FollowUpSuggestion(
                id: "example",
                title: tr("举个例子", "Give an example", "例を挙げて"),
                prompt: tr("举一个具体例子。", "Give me a concrete example.", "具体的な例を一つ挙げて。"),
                contextAct: .elaborateLastResult,
                targetItemID: item.id
            ),
            FollowUpSuggestion(
                id: "summary",
                title: tr("总结三点", "Summarize", "3点に要約"),
                prompt: tr("把刚才的内容总结成三点。", "Summarize that in three points.", "さっきの内容を3点にまとめて。"),
                contextAct: .transformLastResult,
                targetItemID: item.id
            ),
            FollowUpSuggestion(
                id: "structure",
                title: tr("帮我结构化", "Structure it", "構造化して"),
                prompt: tr("把刚才的内容整理成结构化要点。", "Turn the previous answer into structured key points.", "さっきの内容を構造化した要点に整理して。"),
                contextAct: .transformLastResult,
                targetItemID: item.id
            )
        ]
    }

    private func applyFollowUpSuggestion(_ suggestion: FollowUpSuggestion) {
        showAttachmentTray = false
        isVoiceInputMode = false
        inputText = suggestion.prompt
        pendingContextFollowUpAct = suggestion.contextAct
        pendingContextFollowUpDraft = suggestion.prompt
        pendingContextFollowUpTargetItemID = suggestion.targetItemID
        isInputFocused = true
    }

    private func canRetry(item: DisplayItem, block: ResponseBlock) -> Bool {
        guard item.id == displayItems.last?.id else { return false }
        guard !engine.isProcessing, engine.isModelReady else { return false }
        guard block.responseText != nil else { return false }
        guard let lastUser = engine.messages.last(where: { $0.role == .user }) else { return false }
        return lastUser.audios.isEmpty
    }
}
