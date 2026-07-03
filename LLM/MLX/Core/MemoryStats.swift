import Foundation
import Darwin
import os

// MARK: - MemoryStats
//
// task_vm_info 包装。从 MLXLocalLLMService.swift L733-745 原样迁移,
// 额外提供 headroomMB 便捷访问。

enum MemoryStats {

    /// (footprint MB, jetsam limit MB) via task_info.
    static func footprintMB() -> (Double, Double) {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let kr = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        guard kr == KERN_SUCCESS else { return (0, 0) }
        let footprint = Double(info.phys_footprint) / 1_048_576
        let limit = Double(info.limit_bytes_remaining) / 1_048_576 + footprint
        return (footprint, limit)
    }

    /// 当前可用内存 headroom (MB), 用于所有 budget 计算 (history 深度 / output token / 多模态 tier).
    static var headroomMB: Int {
        let (footprint, limit) = footprintMB()
        #if os(macOS)
        // macOS 没 jetsam, task_vm_info.limit_bytes_remaining 永远 0. 直接用 Mac
        // 物理内存 (60+ GB) 跟 iOS 真机不可比, RuntimeBudgets 看到天文数字会全走
        // 最高档. 模拟 iPhone jetsam 上限 (~6144 MB iPhone 15/16), 让 Mac 上
        // (jetsam_sim - footprint) 跟 iOS 真机的 headroom 数学一致 — E2B 加载后
        // 约 3GB 剩, E4B 约 1GB 剩, 各自命中跟真机一样的 history/output tier.
        // 这是平台测量对齐 (iOS 测真 jetsam, Mac 模拟同样的 ceiling), 不是 SKILL 规则.
        let simulatedJetsamMB = 6144
        return max(0, simulatedJetsamMB - Int(footprint))
        #else
        return max(0, Int(limit - footprint))
        #endif
    }

    static var physicalMemoryMB: Int {
        Int(ProcessInfo.processInfo.physicalMemory / 1_048_576)
    }

    /// Current process memory headroom from the OS jetsam/accounting layer.
    ///
    /// On iOS this uses `os_proc_available_memory()`, which is closer to the
    /// process kill boundary than physical RAM alone. The existing task_info
    /// headroom remains the fallback for platforms where that API is absent.
    static var availableMemoryMB: Int {
        #if os(iOS)
        let bytes = os_proc_available_memory()
        if bytes > 0 {
            return Int(bytes / 1_048_576)
        }
        #endif
        return headroomMB
    }

    static var currentSample: RuntimeMemorySample {
        RuntimeMemorySample(
            physicalMemoryMB: physicalMemoryMB,
            availableMemoryMB: availableMemoryMB
        )
    }
}

struct RuntimeMemorySample: Equatable, Sendable {
    let physicalMemoryMB: Int
    let availableMemoryMB: Int

    var isLowRAMDevice: Bool {
        physicalMemoryMB > 0 && physicalMemoryMB <= RuntimeMemoryAdmission.lowRAMDevicePhysicalMB
    }
}

enum RuntimeMemoryAdmissionContext: Equatable, Sendable {
    case loadText
    case loadMultimodal
    case multimodalInput
    case enterLive
}

enum RuntimeMemoryAdmission {
    static let lowRAMDevicePhysicalMB = 6_500

    private static let e4bLoadFloorMB = 2_400
    private static let gemmaMultimodalFloorMB = 1_400
    private static let liveFloorMB = 1_400
    private static let miniCPMMultimodalFloorMB = 900

    static func preflight(
        model: ModelDescriptor,
        context: RuntimeMemoryAdmissionContext,
        sample: RuntimeMemorySample = MemoryStats.currentSample
    ) throws {
        if let error = rejection(for: model, context: context, sample: sample) {
            throw error
        }
    }

    static func rejection(
        for model: ModelDescriptor,
        context: RuntimeMemoryAdmissionContext,
        sample: RuntimeMemorySample = MemoryStats.currentSample
    ) -> ModelBackendError? {
        guard model.requiresLocalArtifact else { return nil }

        switch context {
        case .loadText:
            if model.id == ModelDescriptor.gemma4E4B.id {
                if sample.isLowRAMDevice {
                    return memoryRisk(
                        model: model,
                        sample: sample,
                        recommendation: tr(
                            "这台设备内存较低，默认禁用 E4B。请使用 Gemma 4 E2B 或远程 Mac 推理。",
                            "This lower-memory device disables E4B by default. Use Gemma 4 E2B or remote Mac inference."
                        )
                    )
                }
                if sample.availableMemoryMB < e4bLoadFloorMB {
                    return memoryRisk(
                        model: model,
                        sample: sample,
                        recommendation: tr(
                            "请关闭后台应用释放内存，或切换到 Gemma 4 E2B。",
                            "Close background apps to free memory, or switch to Gemma 4 E2B."
                        )
                    )
                }
            }

        case .loadMultimodal, .multimodalInput:
            if sample.isLowRAMDevice, model.family == .gemma4 {
                return memoryRisk(
                    model: model,
                    sample: sample,
                    recommendation: tr(
                        "这台设备运行 Gemma 多模态容易被系统杀掉。请改用纯文本、远程推理，或换高内存设备。",
                        "Gemma multimodal is likely to be killed on this device. Use text-only chat, remote inference, or a higher-memory device."
                    )
                )
            }

            let floor = model.family == .miniCPMV ? miniCPMMultimodalFloorMB : gemmaMultimodalFloorMB
            if sample.availableMemoryMB < floor {
                return memoryRisk(
                    model: model,
                    sample: sample,
                    recommendation: tr(
                        "请关闭后台应用后重试，或减少图片/音频输入。",
                        "Close background apps and retry, or reduce image/audio input."
                    )
                )
            }

        case .enterLive:
            if sample.isLowRAMDevice {
                return memoryRisk(
                    model: model,
                    sample: sample,
                    recommendation: tr(
                        "LIVE 会常驻额外音频/视觉运行时，这台设备容易触发系统内存强杀。请使用文字模式或远程推理。",
                        "LIVE keeps extra audio/vision runtime resident and is likely to be killed on this device. Use text mode or remote inference."
                    )
                )
            }
            if sample.availableMemoryMB < liveFloorMB {
                return memoryRisk(
                    model: model,
                    sample: sample,
                    recommendation: tr(
                        "请关闭后台应用释放内存后再进入 LIVE。",
                        "Close background apps to free memory before entering LIVE."
                    )
                )
            }
        }

        return nil
    }

    static func rejectionMessage(
        for model: ModelDescriptor,
        context: RuntimeMemoryAdmissionContext,
        sample: RuntimeMemorySample = MemoryStats.currentSample
    ) -> String? {
        rejection(for: model, context: context, sample: sample)?.localizedDescription
    }

    private static func memoryRisk(
        model: ModelDescriptor,
        sample: RuntimeMemorySample,
        recommendation: String
    ) -> ModelBackendError {
        ModelBackendError.memoryRisk(
            model: model.displayName,
            headroomMB: max(0, sample.availableMemoryMB),
            recommendation: recommendation
        )
    }
}
