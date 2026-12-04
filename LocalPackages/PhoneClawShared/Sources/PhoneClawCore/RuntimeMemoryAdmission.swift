import Foundation
import Darwin

// MARK: - 运行时内存采样与准入策略（纯跨平台模型）

public struct RuntimeMemorySample: Equatable, Sendable {
    public let physicalMemoryMB: Int
    public let availableMemoryMB: Int

    public init(physicalMemoryMB: Int, availableMemoryMB: Int) {
        self.physicalMemoryMB = physicalMemoryMB
        self.availableMemoryMB = availableMemoryMB
    }

    public var isLowRAMDevice: Bool {
        physicalMemoryMB > 0 && physicalMemoryMB <= RuntimeMemoryAdmission.lowRAMDevicePhysicalMB
    }
}

public protocol MemorySampler: Sendable {
    func currentSample() -> RuntimeMemorySample
}

public struct SystemMemorySampler: MemorySampler {
    public init() {}

    public func currentSample() -> RuntimeMemorySample {
        Self.sample
    }

    public static var sample: RuntimeMemorySample {
        RuntimeMemorySample(
            physicalMemoryMB: physicalMemoryMB,
            availableMemoryMB: availableMemoryMB
        )
    }

    public static func footprintMB() -> (Double, Double) {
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

    public static var headroomMB: Int {
        let (footprint, limit) = footprintMB()
        #if os(macOS)
        let simulatedJetsamMB = 6144
        return max(0, simulatedJetsamMB - Int(footprint))
        #else
        return max(0, Int(limit - footprint))
        #endif
    }

    public static var physicalMemoryMB: Int {
        Int(ProcessInfo.processInfo.physicalMemory / 1_048_576)
    }

    public static var availableMemoryMB: Int {
        #if os(iOS)
        let bytes = os_proc_available_memory()
        if bytes > 0 {
            return Int(bytes / 1_048_576)
        }
        #endif
        return headroomMB
    }
}

public enum RuntimeMemoryAdmissionContext: Equatable, Sendable {
    case loadText
    case loadMultimodal
    case multimodalInput
    case enterLive
}

public struct RuntimeMemoryAdmissionModelProfile: Equatable, Sendable {
    public let displayName: String
    public let requiresLocalArtifact: Bool
    public let runtimeProfile: ModelRuntimeProfile

    public init(
        displayName: String,
        requiresLocalArtifact: Bool,
        runtimeProfile: ModelRuntimeProfile
    ) {
        self.displayName = displayName
        self.requiresLocalArtifact = requiresLocalArtifact
        self.runtimeProfile = runtimeProfile
    }
}

public enum RuntimeMemoryAdmissionRejectionReason: Equatable, Sendable {
    case lowRAMTextLoad
    case lowRAMMultimodal
    case lowRAMLive
    case insufficientHeadroom
}

public struct RuntimeMemoryAdmissionRejection: Error, Equatable, Sendable {
    public let reason: RuntimeMemoryAdmissionRejectionReason
    public let modelDisplayName: String
    public let headroomMB: Int
    public let context: RuntimeMemoryAdmissionContext

    public init(
        reason: RuntimeMemoryAdmissionRejectionReason,
        modelDisplayName: String,
        headroomMB: Int,
        context: RuntimeMemoryAdmissionContext
    ) {
        self.reason = reason
        self.modelDisplayName = modelDisplayName
        self.headroomMB = max(0, headroomMB)
        self.context = context
    }
}

public enum RuntimeMemoryAdmission {
    public static let lowRAMDevicePhysicalMB = 6_500

    public static let textPostLoadFloorMB = 250
    public static let multimodalPostLoadFloorMB = 450
    public static let livePostLoadFloorMB = 550

    public static func preflight(
        model: RuntimeMemoryAdmissionModelProfile,
        context: RuntimeMemoryAdmissionContext,
        currentlyLoadedModel: RuntimeMemoryAdmissionModelProfile? = nil,
        sampler: any MemorySampler = SystemMemorySampler()
    ) throws {
        try preflight(
            model: model,
            context: context,
            currentlyLoadedModel: currentlyLoadedModel,
            sample: sampler.currentSample()
        )
    }

    public static func preflight(
        model: RuntimeMemoryAdmissionModelProfile,
        context: RuntimeMemoryAdmissionContext,
        currentlyLoadedModel: RuntimeMemoryAdmissionModelProfile? = nil,
        sample: RuntimeMemorySample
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

    public static func rejection(
        for model: RuntimeMemoryAdmissionModelProfile,
        context: RuntimeMemoryAdmissionContext,
        currentlyLoadedModel: RuntimeMemoryAdmissionModelProfile? = nil,
        sampler: any MemorySampler = SystemMemorySampler()
    ) -> RuntimeMemoryAdmissionRejection? {
        rejection(
            for: model,
            context: context,
            currentlyLoadedModel: currentlyLoadedModel,
            sample: sampler.currentSample()
        )
    }

    public static func rejection(
        for model: RuntimeMemoryAdmissionModelProfile,
        context: RuntimeMemoryAdmissionContext,
        currentlyLoadedModel: RuntimeMemoryAdmissionModelProfile? = nil,
        sample: RuntimeMemorySample
    ) -> RuntimeMemoryAdmissionRejection? {
        guard model.requiresLocalArtifact else { return nil }

        if let lowRAMRejection = lowRAMPolicyRejection(
            for: model,
            context: context,
            sample: sample
        ) {
            return lowRAMRejection
        }

        let requiredResidentMB = estimatedResidentMB(for: model, context: context)
        let releasedResidentMB = currentlyLoadedModel.map {
            estimatedResidentMB(for: $0, context: .loadText)
        } ?? 0
        let projectedHeadroomMB = sample.availableMemoryMB + releasedResidentMB - requiredResidentMB
        let floor = postLoadFloorMB(for: context)
        if projectedHeadroomMB < floor {
            return RuntimeMemoryAdmissionRejection(
                reason: .insufficientHeadroom,
                modelDisplayName: model.displayName,
                headroomMB: max(0, projectedHeadroomMB),
                context: context
            )
        }

        return nil
    }

    private static func lowRAMPolicyRejection(
        for model: RuntimeMemoryAdmissionModelProfile,
        context: RuntimeMemoryAdmissionContext,
        sample: RuntimeMemorySample
    ) -> RuntimeMemoryAdmissionRejection? {
        guard sample.isLowRAMDevice else { return nil }

        switch context {
        case .loadText:
            guard !model.runtimeProfile.allowsLowRAMTextLoad else { return nil }
            return RuntimeMemoryAdmissionRejection(
                reason: .lowRAMTextLoad,
                modelDisplayName: model.displayName,
                headroomMB: sample.availableMemoryMB,
                context: context
            )

        case .loadMultimodal, .multimodalInput:
            guard !model.runtimeProfile.allowsLowRAMMultimodal else { return nil }
            return RuntimeMemoryAdmissionRejection(
                reason: .lowRAMMultimodal,
                modelDisplayName: model.displayName,
                headroomMB: sample.availableMemoryMB,
                context: context
            )

        case .enterLive:
            guard !model.runtimeProfile.allowsLowRAMLive else { return nil }
            return RuntimeMemoryAdmissionRejection(
                reason: .lowRAMLive,
                modelDisplayName: model.displayName,
                headroomMB: sample.availableMemoryMB,
                context: context
            )
        }
    }

    public static func estimatedResidentMB(
        for model: RuntimeMemoryAdmissionModelProfile,
        context: RuntimeMemoryAdmissionContext
    ) -> Int {
        switch context {
        case .loadText:
            return model.runtimeProfile.estimatedTextResidentMB
        case .loadMultimodal, .multimodalInput:
            return model.runtimeProfile.estimatedMultimodalResidentMB
        case .enterLive:
            return model.runtimeProfile.estimatedLiveResidentMB
        }
    }

    public static func postLoadFloorMB(for context: RuntimeMemoryAdmissionContext) -> Int {
        switch context {
        case .loadText:
            return textPostLoadFloorMB
        case .loadMultimodal, .multimodalInput:
            return multimodalPostLoadFloorMB
        case .enterLive:
            return livePostLoadFloorMB
        }
    }
}
