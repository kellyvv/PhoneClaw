import Foundation
import PhoneClawCore

// MARK: - MemoryStats 主工程适配层

enum MemoryStats {

    /// (footprint MB, jetsam limit MB) via task_info.
    static func footprintMB() -> (Double, Double) {
        SystemMemorySampler.footprintMB()
    }

    /// 当前可用内存 headroom (MB), 用于所有 budget 计算 (history 深度 / output token / 多模态 tier).
    static var headroomMB: Int {
        SystemMemorySampler.headroomMB
    }

    static var physicalMemoryMB: Int {
        SystemMemorySampler.physicalMemoryMB
    }

    /// Current process memory headroom from the OS jetsam/accounting layer.
    static var availableMemoryMB: Int {
        SystemMemorySampler.availableMemoryMB
    }

    static var currentSample: RuntimeMemorySample {
        SystemMemorySampler.sample
    }
}

extension RuntimeMemoryAdmission {

    static func preflight(
        model: ModelDescriptor,
        context: RuntimeMemoryAdmissionContext,
        currentlyLoadedModel: ModelDescriptor? = nil,
        sample: RuntimeMemorySample = MemoryStats.currentSample
    ) throws {
        if let error = rejection(
            for: model,
            context: context,
            currentlyLoadedModel: currentlyLoadedModel,
            sample: sample
        ) {
            throw error
        }
    }

    static func rejection(
        for model: ModelDescriptor,
        context: RuntimeMemoryAdmissionContext,
        currentlyLoadedModel: ModelDescriptor? = nil,
        sample: RuntimeMemorySample = MemoryStats.currentSample
    ) -> ModelBackendError? {
        let profile = RuntimeMemoryAdmissionModelProfile(
            displayName: model.displayName,
            requiresLocalArtifact: model.requiresLocalArtifact,
            runtimeProfile: model.runtimeProfile
        )
        let loadedProfile = currentlyLoadedModel.map {
            RuntimeMemoryAdmissionModelProfile(
                displayName: $0.displayName,
                requiresLocalArtifact: $0.requiresLocalArtifact,
                runtimeProfile: $0.runtimeProfile
            )
        }
        guard let coreRejection = rejection(
            for: profile,
            context: context,
            currentlyLoadedModel: loadedProfile,
            sample: sample
        ) else {
            return nil
        }
        return ModelBackendError.memoryRisk(
            model: coreRejection.modelDisplayName,
            headroomMB: coreRejection.headroomMB,
            recommendation: localizedRecommendation(for: coreRejection)
        )
    }

    static func rejectionMessage(
        for model: ModelDescriptor,
        context: RuntimeMemoryAdmissionContext,
        currentlyLoadedModel: ModelDescriptor? = nil,
        sample: RuntimeMemorySample = MemoryStats.currentSample
    ) -> String? {
        rejection(
            for: model,
            context: context,
            currentlyLoadedModel: currentlyLoadedModel,
            sample: sample
        )?.localizedDescription
    }

    private static func localizedRecommendation(for rejection: RuntimeMemoryAdmissionRejection) -> String {
        switch rejection.reason {
        case .lowRAMTextLoad:
            return tr(
                "这台设备内存较低，默认禁用该模型。请使用 Gemma 4 E2B 或远程 Mac 推理。",
                "This lower-memory device disables this model by default. Use Gemma 4 E2B or remote Mac inference.",
                "この低メモリのデバイスでは、このモデルは既定で無効です。Gemma 4 E2B またはリモート Mac 推論を使用してください。"
            )
        case .lowRAMMultimodal:
            return tr(
                "这台设备运行该模型的多模态容易被系统杀掉。请改用纯文本、远程推理，或换高内存设备。",
                "This model's multimodal runtime is likely to be killed on this device. Use text-only chat, remote inference, or a higher-memory device.",
                "このデバイスでは、このモデルのマルチモーダル実行がシステムに終了される可能性があります。テキストのみ、リモート推論、または高メモリのデバイスを使用してください。"
            )
        case .lowRAMLive:
            return tr(
                "LIVE 会常驻额外音频/视觉运行时，这台设备容易触发系统内存强杀。请使用文字模式或远程推理。",
                "LIVE keeps extra audio/vision runtime resident and is likely to be killed on this device. Use text mode or remote inference.",
                "LIVE は追加の音声/視覚ランタイムを常駐させるため、このデバイスではシステムに終了される可能性があります。テキストモードまたはリモート推論を使用してください。"
            )
        case .insufficientHeadroom:
            switch rejection.context {
            case .loadText:
                return tr(
                    "请关闭后台应用释放内存，或切换到更轻量模型/远程推理。",
                    "Close background apps to free memory, or switch to a lighter model or remote inference.",
                    "バックグラウンドアプリを閉じてメモリを空けるか、より軽いモデルまたはリモート推論に切り替えてください。"
                )
            case .loadMultimodal, .multimodalInput:
                return tr(
                    "请关闭后台应用后重试，或减少图片/音频输入。",
                    "Close background apps and retry, or reduce image/audio input.",
                    "バックグラウンドアプリを閉じて再試行するか、画像/音声入力を減らしてください。"
                )
            case .enterLive:
                return tr(
                    "请关闭后台应用释放内存后再进入 LIVE。",
                    "Close background apps to free memory before entering LIVE.",
                    "LIVE に入る前にバックグラウンドアプリを閉じてメモリを空けてください。"
                )
            }
        }
    }
}
