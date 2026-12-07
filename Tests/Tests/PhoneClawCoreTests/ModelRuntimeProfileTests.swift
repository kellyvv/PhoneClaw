import Foundation
import XCTest
@testable import PhoneClawCore

final class ModelRuntimeProfileTests: XCTestCase {

    func testLinearBudgetFormulaClampsLowMidAndHighHeadroom() {
        let formula = LinearBudgetFormula(
            safetyMarginMB: 150,
            tokensPerMB: 4.0,
            minTokens: 512,
            maxTokens: 4_096
        )

        XCTAssertEqual(formula.evaluate(headroom: -100), 512)
        XCTAssertEqual(formula.evaluate(headroom: 0), 512)
        XCTAssertEqual(formula.evaluate(headroom: 150), 512)
        XCTAssertEqual(formula.evaluate(headroom: 250), 512) // (250-150)*4 = 400 < 512
        XCTAssertEqual(formula.evaluate(headroom: 400), 1_000) // (400-150)*4 = 1000
        XCTAssertEqual(formula.evaluate(headroom: 2_000), 4_096) // clamped to maxTokens

        // 验证小数四舍五入
        let fractional = LinearBudgetFormula(
            safetyMarginMB: 100,
            tokensPerMB: 1.5,
            minTokens: 10,
            maxTokens: 1_000
        )
        XCTAssertEqual(fractional.evaluate(headroom: 111), 17) // 11 * 1.5 = 16.5 -> 17
    }

    func testProfileLookupAndLegacyMLXTypealias() {
        XCTAssertEqual(ModelRuntimeProfiles.profile(for: "gemma-4-e2b-it-4bit"), ModelRuntimeProfiles.gemma4_e2b)
        XCTAssertEqual(ModelRuntimeProfiles.profile(for: "gemma-4-e4b-it-4bit"), ModelRuntimeProfiles.gemma4_e4b)
        XCTAssertEqual(ModelRuntimeProfiles.profile(for: "minicpm-v-4_6-q4_k_m"), ModelRuntimeProfiles.miniCPMV_4_6)
        XCTAssertEqual(MLXModelProfiles.profile(for: "gemma-4-e2b-it-4bit"), ModelRuntimeProfiles.gemma4_e2b)
        XCTAssertNil(ModelRuntimeProfiles.profile(for: "unknown-model"))
        XCTAssertNil(ModelRuntimeProfiles.profile(for: ""))
    }

    func testAllBuiltInProfilesSatisfyMonotonicTierAndMemorySafetyInvariants() {
        let allProfiles: [(String, ModelRuntimeProfile)] = [
            ("e2b", ModelRuntimeProfiles.gemma4_e2b),
            ("e4b", ModelRuntimeProfiles.gemma4_e4b),
            ("minicpmv", ModelRuntimeProfiles.miniCPMV_4_6),
        ]

        for (name, profile) in allProfiles {
            XCTAssertGreaterThan(profile.headroomFloorMB, 0, "\(name) headroomFloorMB must be positive")
            XCTAssertLessThanOrEqual(
                profile.estimatedTextResidentMB,
                profile.estimatedMultimodalResidentMB,
                "\(name) text resident should not exceed multimodal resident"
            )
            XCTAssertLessThanOrEqual(
                profile.estimatedMultimodalResidentMB,
                profile.estimatedLiveResidentMB,
                "\(name) multimodal resident should not exceed live resident"
            )

            // multimodal tiers 必须严格递增并以 .max 封顶
            XCTAssertEqual(profile.multimodalOutputTiers.last?.headroomMaxMB, .max, "\(name) multimodal tiers must end with .max")
            for pair in zip(profile.multimodalOutputTiers, profile.multimodalOutputTiers.dropFirst()) {
                XCTAssertLessThan(pair.0.headroomMaxMB, pair.1.headroomMaxMB, "\(name) multimodal headroomMaxMB must strictly ascend")
                if let leftCap = pair.0.imageSoftTokenCap, let rightCap = pair.1.imageSoftTokenCap {
                    XCTAssertLessThanOrEqual(leftCap, rightCap, "\(name) imageSoftTokenCap should be non-decreasing")
                }
            }

            // historyDepth tiers 必须严格递增并以 .max 封顶
            XCTAssertEqual(profile.historyDepthTiers.last?.headroomMaxMB, .max, "\(name) historyDepthTiers must end with .max")
            for pair in zip(profile.historyDepthTiers, profile.historyDepthTiers.dropFirst()) {
                XCTAssertLessThan(pair.0.headroomMaxMB, pair.1.headroomMaxMB, "\(name) history headroomMaxMB must strictly ascend")
                XCTAssertLessThanOrEqual(pair.0.tokens, pair.1.tokens, "\(name) history depth should be non-decreasing")
            }
        }

        // 具体机型与低内存准入契约
        XCTAssertEqual(ModelRuntimeProfiles.gemma4_e2b.thinkingMarker, "<|think|>")
        XCTAssertTrue(ModelRuntimeProfiles.gemma4_e2b.allowsLowRAMTextLoad)
        XCTAssertFalse(ModelRuntimeProfiles.gemma4_e2b.allowsLowRAMMultimodal)

        XCTAssertEqual(ModelRuntimeProfiles.gemma4_e4b.multimodalCriticalHeadroomMB, 320)
        XCTAssertFalse(ModelRuntimeProfiles.gemma4_e4b.allowsLowRAMTextLoad)
        XCTAssertFalse(ModelRuntimeProfiles.gemma4_e4b.allowsLowRAMLive)

        XCTAssertNil(ModelRuntimeProfiles.miniCPMV_4_6.thinkingMarker)
        XCTAssertTrue(ModelRuntimeProfiles.miniCPMV_4_6.allowsLowRAMTextLoad)
        XCTAssertTrue(ModelRuntimeProfiles.miniCPMV_4_6.allowsLowRAMMultimodal)
        XCTAssertFalse(ModelRuntimeProfiles.miniCPMV_4_6.allowsLowRAMLive)
    }
}
