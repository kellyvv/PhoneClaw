import PDFKit
import PhoneClawCore
import SwiftUI
import UniformTypeIdentifiers
#if canImport(PhotosUI)
import PhotosUI
#endif
#if canImport(UIKit)
import UIKit
#endif

// MARK: - 主界面输入栏、附件面板与发送管线

extension ContentView {
    private var composerSkillPrompts: [String] {
        var seen = Set<String>()
        let prompts = engine.enabledSkillInfos.compactMap(composerPrompt)

        let unique = prompts.filter { seen.insert($0).inserted }
        if unique.isEmpty {
            return [tr("问点什么…", "Ask anything...", "なんでも聞いてください…")]
        }
        return Array(unique.prefix(8))
    }

    private func composerPrompt(for skill: SkillInfo) -> String? {
        switch skill.name {
        case "calendar":
            return tr("创建明天下午会议", "Create tomorrow's meeting", "明日午後の会議を作成")
        case "reminders":
            return tr("今晚八点提醒我", "Remind me at 8pm", "今夜8時にリマインド")
        case "contacts":
            return tr("添加一个联系人", "Add a contact", "連絡先を追加")
        case "clipboard":
            return tr("读取剪贴板内容", "Read my clipboard", "クリップボードを読む")
        case "health":
            return tr("查看今天步数", "Show today's steps", "今日の歩数を見る")
        case "translate":
            return tr("翻译这句话", "Translate this sentence", "この文を翻訳")
        default:
            let fallback = skill.chipLabel?.isEmpty == false
                ? skill.chipLabel
                : (skill.samplePrompt.isEmpty ? skill.chipPrompt : skill.samplePrompt)
            return fallback?.trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }

    private var starterActions: [StarterAction] {
        [
            StarterAction(
                id: "write-article",
                title: tr("帮我写文章", "Write an article", "記事を書いて"),
                prompt: tr(
                    "请帮我写一篇 800 字左右的文章，主题是：为什么本地 AI 会成为手机上的重要能力。要求结构清晰、语气自然、有小标题，最后给出三个要点总结。",
                    "Please write an article of about 800 words on the topic: why local AI will become an important capability on phones. Make it clearly structured, natural in tone, include section headings, and end with three key takeaways.",
                    "「なぜローカル AI がスマホで重要な能力になるのか」をテーマに、800 字程度の記事を書いてください。構成を明確に、自然な語り口で、小見出しを付け、最後に 3 つの要点でまとめてください。"
                ),
                symbolName: "doc.text",
                opensPhotoPicker: false
            ),
            StarterAction(
                id: "schedule",
                title: tr("安排日程", "Schedule", "予定を入れる"),
                prompt: tr(
                    "帮我预定下明天下午两点的产品会议。",
                    "Schedule a product meeting for tomorrow at 2 PM.",
                    "明日午後2時にプロダクト会議を予定に入れてください。"
                ),
                symbolName: "calendar.badge.plus",
                opensPhotoPicker: false
            ),
            StarterAction(
                id: "activity",
                title: tr("今天的运动量", "Today's activity", "今日の運動量"),
                prompt: tr(
                    "今天的运动量怎么样？",
                    "How is my activity today?",
                    "今日の運動量はどう？"
                ),
                symbolName: "figure.walk",
                opensPhotoPicker: false
            ),
            StarterAction(
                id: "web-search",
                title: tr("联网搜索", "Web search", "ウェブ検索"),
                prompt: tr(
                    "联网搜索今天的 AI 新闻",
                    "Search the web: latest artificial intelligence news",
                    "ウェブで最新の AI ニュースを検索"
                ),
                symbolName: "magnifyingglass",
                opensPhotoPicker: false
            ),
            StarterAction(
                id: "analyze-image",
                title: tr("分析图片", "Analyze image", "画像を分析"),
                prompt: tr(
                    "请分析这张图片，告诉我关键内容、可能的问题和下一步建议。",
                    "Please analyze this image and tell me the key content, possible issues, and next-step suggestions.",
                    "この画像を分析して、重要な内容、考えられる問題、次のステップの提案を教えてください。"
                ),
                symbolName: "photo",
                opensPhotoPicker: true
            )
        ]
    }

    private var shouldShowStarterActions: Bool {
        visibleConversationIsEmpty
            && inputText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && selectedImages.isEmpty
            && importedAudioSnapshot == nil
            && !audioCapture.isCapturing
            && !showAttachmentTray
            && !isVoiceInputMode
    }

    var composerDock: some View {
        VStack(spacing: 0) {
            composerAttachmentsPanel
            if shouldShowStarterActions {
                starterActionsView
                    .transition(.asymmetric(
                        insertion: .opacity.combined(with: .move(edge: .bottom)),
                        removal: .opacity
                    ))
            }
            if showAttachmentTray {
                HStack {
                    attachmentTray
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, Theme.inputPadH + 10)
                .padding(.bottom, 8)
                .transition(.asymmetric(
                    insertion: .opacity.combined(with: .move(edge: .bottom)),
                    removal: .opacity.combined(with: .scale(scale: 0.98, anchor: .bottomLeading))
                ))
            }
            inputBar
        }
        .background(alignment: .bottom) {
            inputAreaBackground
        }
        .animation(.easeOut(duration: 0.2), value: showAttachmentTray)
    }

    private var starterActionsView: some View {
        VStack(alignment: .leading, spacing: 4) {
            ForEach(starterActions) { action in
                Button {
                    applyStarterAction(action)
                } label: {
                    HStack(spacing: 11) {
                        Image(systemName: action.symbolName)
                            .font(.system(size: 15.5, weight: .regular))
                            .foregroundStyle(Theme.textSecondary.opacity(0.78))
                            .frame(width: 22, height: 22)

                        Text(action.title)
                            .font(.system(size: 16, weight: .regular, design: .rounded))
                            .foregroundStyle(Theme.textSecondary.opacity(0.9))
                            .lineLimit(1)
                            .minimumScaleFactor(0.9)
                    }
                    .frame(height: 34, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, Theme.inputPadH + 10)
        .padding(.bottom, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func applyStarterAction(_ action: StarterAction) {
        showAttachmentTray = false
        inputText = action.prompt
        pendingContextFollowUpAct = nil
        pendingContextFollowUpDraft = nil
        pendingContextFollowUpTargetItemID = nil
        isVoiceInputMode = false
        isInputFocused = true

        if action.opensPhotoPicker {
            #if canImport(PhotosUI)
            showPhotoPicker = true
            #endif
        }
    }

    // MARK: - 输入栏与附件菜单

    /// 只有录音已结束且有有效音频才算完成草稿
    private var hasCompletedDraft: Bool {
        !audioCapture.isCapturing && audioCapture.latestSnapshot() != nil
    }

    private var attachmentTray: some View {
        HStack(spacing: 6) {
            #if canImport(PhotosUI)
            attachmentTrayButton(
                title: tr("照片", "Photo", "写真"),
                systemImage: "photo"
            ) {
                showAttachmentTray = false
                showPhotoPicker = true
            }
            #endif

            attachmentTrayButton(
                title: audioCapture.isCapturing && captureOrigin == .menu
                    ? tr("停止", "Stop", "停止")
                    : tr("录音", "Record", "録音"),
                systemImage: audioCapture.isCapturing && captureOrigin == .menu
                    ? "stop.fill"
                    : "waveform"
            ) {
                showAttachmentTray = false
                captureOrigin = .menu
                Task { _ = await audioCapture.toggleCapture() }
            }

            attachmentTrayButton(
                title: tr("文件", "File", "ファイル"),
                systemImage: "doc"
            ) {
                showAttachmentTray = false
                showFilePicker = true
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 7)
        .background(
            Theme.bgElevated.opacity(0.78),
            in: RoundedRectangle(cornerRadius: 22, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 22, style: .continuous)
                .strokeBorder(Theme.border.opacity(0.62), lineWidth: 1)
        )
        .shadow(color: Color.black.opacity(0.10), radius: 18, x: 0, y: 8)
    }

    private func attachmentTrayButton(
        title: String,
        systemImage: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Image(systemName: systemImage)
                    .font(.system(size: 13, weight: .regular))
                    .frame(width: 15)
                Text(title)
                    .font(.system(size: 12.5, weight: .regular, design: .rounded))
            }
            .foregroundStyle(Theme.textSecondary.opacity(0.82))
            .padding(.horizontal, 10)
            .frame(height: 30)
            .background(
                Theme.bgHover.opacity(0.34),
                in: Capsule(style: .continuous)
            )
            .contentShape(Capsule(style: .continuous))
        }
        .buttonStyle(.plain)
    }

    private var inputAreaBackground: some View {
        Group {
            if !visibleConversationIsEmpty {
                LinearGradient(
                    stops: [
                        .init(color: Theme.bg.opacity(colorScheme == .dark ? 0.10 : 0.16), location: 0),
                        .init(color: Theme.bg.opacity(colorScheme == .dark ? 0.82 : 0.72), location: 0.36),
                        .init(color: Theme.bg.opacity(1), location: 1)
                    ],
                    startPoint: .top,
                    endPoint: .bottom
                )
                .ignoresSafeArea(edges: .bottom)
                .allowsHitTesting(false)
            }
        }
    }

    private var inputBar: some View {
        HStack(spacing: UIScale.chipTextSpacing) {
            // 左侧附件菜单圆形按钮
            Button {
                isInputFocused = false
                showAttachmentTray.toggle()
            } label: {
                Image(systemName: "plus")
                    .font(.system(size: UIScale.chipIconSize, weight: .regular))
                    .foregroundStyle(Theme.textSecondary)
                    .frame(width: UIScale.chipDiameter, height: UIScale.chipDiameter)
                    .background(
                        showAttachmentTray ? Theme.bgHover.opacity(0.88) : Theme.bgHover,
                        in: Circle()
                    )
                    .rotationEffect(.degrees(showAttachmentTray ? 45 : 0))
                    .animation(.easeInOut(duration: 0.18), value: showAttachmentTray)
            }
            .buttonStyle(.plain)
            #if canImport(PhotosUI)
            .photosPicker(isPresented: $showPhotoPicker, selection: $selectedPhotoItem, matching: .images)
            #endif
            .fileImporter(
                isPresented: $showFilePicker,
                allowedContentTypes: [.audio, .pdf, .plainText, .data],
                allowsMultipleSelection: false
            ) { result in
                handleImportedFile(result)
            }

            // 中间输入区常驻，内部在语音和文本模式间平滑过渡。
            ZStack(alignment: .leading) {
                if isVoiceInputMode {
                    holdToTalkButton
                        .transition(.opacity.combined(with: .scale(scale: 0.98)))
                } else {
                    composerTextField
                        .transition(.opacity.combined(with: .scale(scale: 0.98)))
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .animation(.easeInOut(duration: 0.18), value: isVoiceInputMode)

            HStack(spacing: UIScale.trailingClusterSpacing) {
                modeToggleButton
                trailingDynamicButton
            }
        }
        .padding(.horizontal, UIScale.chipInnerMargin)
        .padding(.vertical, (UIScale.pillHeight - UIScale.chipDiameter) / 2)
        .background(Theme.bgElevated, in: Capsule())
        .overlay(
            Capsule()
                .strokeBorder(Theme.borderSubtle.opacity(colorScheme == .dark ? 0.56 : 0.18), lineWidth: 1)
        )
        .shadow(
            color: Color.black.opacity(colorScheme == .dark ? 0 : 0.035),
            radius: colorScheme == .dark ? 0 : 10,
            x: 0,
            y: colorScheme == .dark ? 0 : 3
        )
        .padding(.horizontal, UIScale.pillHorizontalMargin)
        .padding(.vertical, UIScale.inputBarBottomGap)
    }

    private var composerTextField: some View {
        ZStack(alignment: .leading) {
            if shouldShowComposerPromptCarousel {
                ComposerPromptCarousel(prompts: composerSkillPrompts)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            } else if inputText.isEmpty {
                Text(composerSkillPrompts.first ?? tr("问点什么…", "Ask anything...", "なんでも聞いてください…"))
                    .font(.system(size: UIScale.pillTextSize, weight: .regular, design: .rounded))
                    .foregroundStyle(Theme.textTertiary.opacity(0.62))
                    .lineLimit(1)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }

            #if os(macOS)
            TextField("", text: $inputText)
                .textFieldStyle(.plain)
                .font(.system(size: UIScale.pillTextSize, weight: .regular, design: .rounded))
                .foregroundStyle(Theme.textPrimary)
                .onSubmit { submitComposer() }
            #else
            composerTextMirror

            TextField("", text: $inputText, axis: .vertical)
                .lineLimit(1...5)
                .font(.system(size: UIScale.pillTextSize, weight: .regular, design: .rounded))
                .foregroundStyle(Theme.textPrimary)
                .focused($isInputFocused)
                .onSubmit { submitComposer() }
            #endif
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .clipped()
    }

    private var composerTextMirror: some View {
        Text(inputText.isEmpty ? " " : inputText)
            .font(.system(size: UIScale.pillTextSize, weight: .regular, design: .rounded))
            .lineLimit(1...5)
            .lineSpacing(2)
            .fixedSize(horizontal: false, vertical: true)
            .opacity(0)
            .accessibilityHidden(true)
            .allowsHitTesting(false)
    }

    // MARK: - 输入栏右侧按钮组

    private struct DynamicButtonStyle {
        let icon: String
        let bgColor: Color
        let fgColor: Color
        let action: () -> Void
    }

    private var trailingButtonStyle: DynamicButtonStyle {
        if canCancelGeneration {
            return .init(
                icon: "stop.fill",
                bgColor: Theme.accentSubtle,
                fgColor: Theme.accentMuted,
                action: { engine.cancelActiveGeneration() }
            )
        }
        if hasComposedInput {
            return .init(
                icon: "arrow.up",
                bgColor: Theme.bgHover,
                fgColor: Theme.textSecondary,
                action: {
                    submitComposer()
                }
            )
        }
        return .init(
            icon: "waveform",
            bgColor: Theme.bgHover,
            fgColor: Theme.textSecondary,
            action: { enterLiveMode() }
        )
    }

    private var modeToggleButton: some View {
        let icon = isVoiceInputMode ? "keyboard" : "mic"
        let isEnteringVoiceDisabled = !isVoiceInputMode && !liveVoiceModelsReady
        let action: () -> Void = isVoiceInputMode
            ? { exitVoiceInputMode() }
            : { enterVoiceInputMode() }
        return Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: UIScale.waveformIconSize, weight: .regular))
                .foregroundStyle(Theme.textSecondary)
                .symbolReplaceTransition()
                .opacity(isEnteringVoiceDisabled ? 0.24 : 0.55)
                .frame(width: UIScale.chipDiameter, height: UIScale.chipDiameter)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .animation(.easeInOut(duration: 0.15), value: isVoiceInputMode)
        .animation(.easeInOut(duration: 0.15), value: liveVoiceModelsReady)
    }

    private var trailingDynamicButton: some View {
        let style = trailingButtonStyle
        let isIdleAux = !hasComposedInput && !canCancelGeneration
        let iconSize: CGFloat = isIdleAux ? UIScale.waveformIconSize : UIScale.chipIconSize
        let liveDimmed = isIdleAux && !canEnterLiveMode
        let iconOpacity: Double = isIdleAux
            ? (liveDimmed ? 0.32 : UIScale.waveformIconOpacity)
            : 1.0
        return Button(action: style.action) {
            Image(systemName: style.icon)
                .font(.system(size: iconSize, weight: .regular))
                .foregroundStyle(style.fgColor)
                .symbolReplaceTransition()
                .opacity(iconOpacity)
                .frame(width: UIScale.chipDiameter, height: UIScale.chipDiameter)
                .background(style.bgColor, in: Circle())
        }
        .buttonStyle(.plain)
        .animation(.easeInOut(duration: 0.15), value: hasComposedInput)
        .animation(.easeInOut(duration: 0.15), value: canCancelGeneration)
        .animation(.easeInOut(duration: 0.15), value: canEnterLiveMode)
    }

    private func enterVoiceInputMode() {
        if !liveVoiceModelsReady {
            showVoiceModelsRequiredPrompt()
            return
        }
        withAnimation(.easeInOut(duration: 0.2)) {
            isVoiceInputMode = true
        }
        let alreadyLoaded = holdToTalkASR.isAvailable
        log("[UI] Mic button tapped → enter voice mode (ASR \(alreadyLoaded ? "already loaded" : "starting warmup"))")
        holdASRWarmupTask?.cancel()
        if !alreadyLoaded {
            asrIsWarming = true
        }
        #if canImport(UIKit)
        holdHaptic.prepare()
        #endif
        let asr = holdToTalkASR
        holdASRWarmupTask = Task.detached {
            await asr.initialize()
            await MainActor.run { asrIsWarming = false }
        }
    }

    private func exitVoiceInputMode() {
        withAnimation(.easeInOut(duration: 0.2)) {
            isVoiceInputMode = false
        }
        log("[UI] Exit voice mode → unloading ASR")
        isInputFocused = true
        holdASRWarmupTask?.cancel()
        holdASRWarmupTask = nil
        asrIsWarming = false
        holdToTalkASR.unload()
    }

    // MARK: - 按住说话

    private var holdToTalkButton: some View {
        let isDisabled = asrIsWarming
        let label = isDisabled
            ? tr("正在准备...", "Preparing...", "準備中...")
            : (isHoldRecording ? tr("松开 结束", "Release to Stop", "離して終了") : tr("按住 说话", "Hold to Talk", "押して話す"))
        return Text(label)
            .font(.system(size: 15, weight: .medium))
            .foregroundStyle(isHoldRecording ? Theme.bg : Theme.textSecondary)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 11)
            .background(
                isHoldRecording ? Theme.accent : Theme.bgElevated,
                in: RoundedRectangle(cornerRadius: 22)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 22)
                    .strokeBorder(isHoldRecording ? Theme.accent : Theme.border, lineWidth: 1)
            )
            .opacity(isDisabled ? 0.4 : 1.0)
            .allowsHitTesting(!isDisabled)
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { _ in
                        guard !isHoldRecording else { return }
                        guard !asrIsWarming else { return }
                        isHoldRecording = true
                        captureOrigin = .holdToTalk
                        #if canImport(UIKit)
                        holdHaptic.impactOccurred()
                        holdHaptic.prepare()
                        #endif
                        holdStartTask = Task {
                            await audioCapture.startCapture()
                        }
                    }
                    .onEnded { _ in
                        guard isHoldRecording else { return }
                        isHoldRecording = false
                        Task {
                            _ = await holdStartTask?.value
                            holdStartTask = nil
                            guard let snapshot = audioCapture.stopCapture() else { return }
                            _ = audioCapture.consumeLatestSnapshot()
                            guard snapshot.duration >= 0.45 else {
                                print("[UI] Hold-to-talk: recording too short (\(String(format: "%.2f", snapshot.duration))s), skipping ASR")
                                return
                            }
                            _ = await holdASRWarmupTask?.value
                            holdASRWarmupTask = nil

                            let transcript = await Task.detached {
                                await holdToTalkASR.transcribe(
                                    samples: snapshot.pcm,
                                    sampleRate: Int(snapshot.sampleRate)
                                )
                            }.value
                            let trimmed = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
                            let blankMarkers: Set<String> = [
                                "", "[BLANK_AUDIO]", "(silence)", "(no speech)",
                                "[音乐]", "[Music]", "[ Music ]", "(Music)"
                            ]
                            guard !blankMarkers.contains(trimmed) else {
                                print("[UI] Hold-to-talk: silent / no-speech audio (\"\(trimmed)\"), ignoring")
                                return
                            }
                            print("[UI] Hold-to-talk ASR transcript: \"\(trimmed)\"")
                            inputText = trimmed
                            submitComposer(includeAudio: false)
                        }
                    }
            )
    }

    // MARK: - 附件预览与媒体导入

    @ViewBuilder
    private var composerAttachmentsPanel: some View {
        if (audioCapture.isCapturing && captureOrigin == .menu)
            || hasCompletedDraft
            || audioCapture.lastErrorMessage != nil
            || !selectedImages.isEmpty
            || importedAudioSnapshot != nil {
            VStack(spacing: 10) {
                audioComposerPanel

                if let snapshot = importedAudioSnapshot {
                    importedAudioCard(snapshot: snapshot)
                        .padding(.horizontal, Theme.inputPadH)
                }

                if !selectedImages.isEmpty {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 10) {
                            ForEach(Array(selectedImages.enumerated()), id: \.offset) { index, image in
                                ZStack(alignment: .topTrailing) {
                                    Image(uiImage: image)
                                        .resizable()
                                        .scaledToFill()
                                        .frame(width: 72, height: 72)
                                        .clipShape(RoundedRectangle(cornerRadius: 14))
                                        .overlay(
                                            RoundedRectangle(cornerRadius: 14)
                                                .strokeBorder(Theme.border, lineWidth: 1)
                                        )

                                    Button {
                                        selectedImages.remove(at: index)
                                    } label: {
                                        Image(systemName: "xmark.circle.fill")
                                            .font(.system(size: 18))
                                            .foregroundStyle(.white, Color.black.opacity(0.65))
                                    }
                                    .offset(x: 6, y: -6)
                                }
                            }
                        }
                        .padding(.horizontal, Theme.inputPadH)
                    }
                }
            }
            .padding(.bottom, visibleConversationIsEmpty ? 8 : 0)
        }
    }

    private func importedAudioCard(snapshot: AudioCaptureSnapshot) -> some View {
        HStack(spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 10)
                    .fill(Theme.accent.opacity(0.15))
                    .frame(width: 40, height: 40)
                Image(systemName: "waveform")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(Theme.accent)
            }

            VStack(alignment: .leading, spacing: 3) {
                Text(importedAudioFilename ?? tr("音频文件", "Audio File", "音声ファイル"))
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(Theme.textPrimary)
                    .lineLimit(1)
                Text(String(format: tr("%.1f 秒 · %d kHz", "%.1f s · %d kHz", "%.1f 秒 · %d kHz"), snapshot.duration, Int(snapshot.sampleRate / 1000)))
                    .font(.system(size: 11))
                    .foregroundStyle(Theme.textTertiary)
            }

            Spacer()

            Button {
                withAnimation(.easeOut(duration: 0.2)) {
                    importedAudioSnapshot = nil
                    importedAudioFilename = nil
                }
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .font(.system(size: 20))
                    .foregroundStyle(Theme.textTertiary)
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(Theme.bgElevated, in: RoundedRectangle(cornerRadius: 14))
        .overlay(
            RoundedRectangle(cornerRadius: 14)
                .strokeBorder(Theme.border, lineWidth: 1)
        )
    }

    @ViewBuilder
    private var audioComposerPanel: some View {
        if audioCapture.isCapturing && captureOrigin == .menu {
            RecordingStatusCard(
                duration: audioCapture.duration,
                peakLevel: audioCapture.peakLevel,
                onStop: {
                    _ = audioCapture.stopCapture()
                },
                onDiscard: {
                    _ = audioCapture.stopCapture()
                    _ = audioCapture.consumeLatestSnapshot()
                }
            )
            .padding(.horizontal, Theme.inputPadH)
        } else if hasCompletedDraft,
                  let draft = audioCapture.latestSnapshot(),
                  let attachment = ChatAudioAttachment(snapshot: draft) {
            ComposerAudioDraftCard(
                attachment: attachment,
                onDiscard: {
                    _ = audioCapture.consumeLatestSnapshot()
                }
            )
            .padding(.horizontal, Theme.inputPadH)
        } else if let error = audioCapture.lastErrorMessage {
            AudioErrorBanner(
                message: error,
                onDismiss: {
                    audioCapture.clearStatus()
                }
            )
            .padding(.horizontal, Theme.inputPadH)
        }
    }

    private var hasComposedInput: Bool {
        !inputText.trimmingCharacters(in: .whitespaces).isEmpty
            || !selectedImages.isEmpty
            || hasCompletedDraft
            || importedAudioSnapshot != nil
    }

    private var shouldShowComposerPromptCarousel: Bool {
        inputText.isEmpty
            && !hasComposedInput
            && visibleConversationIsEmpty
            && !engine.isProcessing
            && !engine.isModelGenerating
    }

    private var generationBusyNoticeText: String {
        tr(
            "上一轮还在生成，请稍后再发送。",
            "A response is still generating. Send again shortly.",
            "前の応答を生成中です。少し待ってから送信してください。"
        )
    }

    private func submitComposer(includeAudio: Bool = true) {
        guard hasComposedInput else { return }
        guard !engine.isProcessing, !engine.isModelGenerating else {
            showTransientTopNotice(
                generationBusyNoticeText,
                symbolName: "hourglass",
                isWarning: true
            )
            return
        }
        guard engine.isModelReady else {
            showTransientTopNotice(modelUnavailableNoticeText)
            return
        }
        Task { await send(includeAudio: includeAudio) }
    }

    private func send(includeAudio: Bool = true) async {
        guard !engine.isProcessing, !engine.isModelGenerating else {
            showTransientTopNotice(
                generationBusyNoticeText,
                symbolName: "hourglass",
                isWarning: true
            )
            return
        }
        guard engine.isModelReady else {
            showTransientTopNotice(
                tr("模型加载中，请稍候", "Model is loading, please wait", "モデルを読み込み中です"),
                symbolName: "hourglass",
                isWarning: true
            )
            return
        }

        let text = inputText
        let images = selectedImages
        let lastDisplayItemID = displayItems.last?.id
        let forcedContextAct = pendingContextFollowUpDraft == text
            && pendingContextFollowUpTargetItemID == lastDisplayItemID
            ? pendingContextFollowUpAct
            : nil
        pendingContextFollowUpAct = nil
        pendingContextFollowUpDraft = nil
        pendingContextFollowUpTargetItemID = nil
        showAttachmentTray = false
        if audioCapture.isCapturing {
            _ = audioCapture.stopCapture()
        }
        let pendingMicSnapshot = audioCapture.consumeLatestSnapshot()
        let audioSnapshot: AudioCaptureSnapshot? = includeAudio
            ? (importedAudioSnapshot ?? pendingMicSnapshot)
            : nil
        inputText = ""
        selectedImages = []
        selectedPhotoItem = nil
        importedAudioSnapshot = nil
        importedAudioFilename = nil
        isInputFocused = false
        await engine.processInput(text, images: images, audio: audioSnapshot, forcedContextAct: forcedContextAct)
    }

    @MainActor
    func loadSelectedPhoto() async {
        #if canImport(PhotosUI)
        guard let selectedPhotoItem else { return }
        do {
            if let data = try await selectedPhotoItem.loadTransferable(type: Data.self),
               let image = UIImage(data: data) {
                selectedImages = [ChatImageAttachment.preparedImage(image)]
            }
        } catch {
            print("[UI] Failed to load selected photo: \(error)")
        }
        #endif
    }

    private func handleImportedFile(_ result: Result<[URL], Error>) {
        switch result {
        case .success(let urls):
            guard let url = urls.first else { return }
            guard url.startAccessingSecurityScopedResource() else {
                print("[UI] File import: cannot access \(url.lastPathComponent)")
                return
            }
            defer { url.stopAccessingSecurityScopedResource() }

            let filename = url.lastPathComponent
            let ext = url.pathExtension.lowercased()

            if ["wav", "mp3", "m4a", "aac", "caf", "flac", "ogg"].contains(ext) {
                do {
                    let snapshot = try AudioCaptureService.decodeAudioFile(url: url)
                    importedAudioSnapshot = snapshot
                    importedAudioFilename = filename
                    print("[UI] Audio file decoded: \(filename) → \(snapshot.pcm.count) samples @ \(Int(snapshot.sampleRate))Hz, \(String(format: "%.1f", snapshot.duration))s")
                } catch {
                    inputText += (inputText.isEmpty ? "" : "\n") + tr("[附件: \(filename) — 音频解码失败]", "[Attachment: \(filename) — audio decode failed]", "[添付: \(filename) — 音声のデコードに失敗]")
                    print("[UI] Failed to decode audio file: \(error)")
                }
            } else if ext == "pdf" {
                if let pdfDoc = PDFDocument(url: url) {
                    let pageCount = pdfDoc.pageCount
                    var pdfText = ""
                    for pageIndex in 0..<pageCount {
                        if let pageString = pdfDoc.page(at: pageIndex)?.string {
                            pdfText += pageString
                            pdfText += "\n"
                        }
                    }
                    let trimmed = pdfText.trimmingCharacters(in: .whitespacesAndNewlines)
                    if trimmed.isEmpty {
                        inputText += (inputText.isEmpty ? "" : "\n") + tr("[附件: \(filename) — PDF 无法提取文字]", "[Attachment: \(filename) — couldn't extract text from PDF]", "[添付: \(filename) — PDF からテキストを抽出できません]")
                    } else {
                        let maxChars = 4000
                        let content = trimmed.count > maxChars
                            ? String(trimmed.prefix(maxChars)) + tr("\n...(已截断)", "\n...(truncated)", "\n...(省略)")
                            : trimmed
                        inputText += (inputText.isEmpty ? "" : "\n") + tr("以下是 \(filename) 的内容:\n\(content)", "Contents of \(filename):\n\(content)", "\(filename) の内容:\n\(content)")
                    }
                    print("[UI] PDF imported: \(filename) (\(pageCount) pages)")
                } else {
                    inputText += (inputText.isEmpty ? "" : "\n") + tr("[附件: \(filename) — PDF 打开失败]", "[Attachment: \(filename) — couldn't open PDF]", "[添付: \(filename) — PDF を開けません]")
                }
            } else if ["txt", "md", "json", "csv", "xml", "html", "swift", "py", "js"].contains(ext) {
                do {
                    let content = try String(contentsOf: url, encoding: .utf8)
                    let maxChars = 4000
                    let trimmed = content.count > maxChars
                        ? String(content.prefix(maxChars)) + tr("\n...(已截断)", "\n...(truncated)", "\n...(省略)")
                        : content
                    inputText += (inputText.isEmpty ? "" : "\n") + tr("以下是 \(filename) 的内容:\n\(trimmed)", "Contents of \(filename):\n\(trimmed)", "\(filename) の内容:\n\(trimmed)")
                    print("[UI] Text file imported: \(filename)")
                } catch {
                    print("[UI] Failed to read text file: \(error)")
                }
            } else {
                inputText += (inputText.isEmpty ? "" : "\n") + tr("[附件: \(filename)]", "[Attachment: \(filename)]", "[添付: \(filename)]")
                print("[UI] Unknown file type imported: \(filename)")
            }

        case .failure(let error):
            print("[UI] File import failed: \(error)")
        }
    }
}
