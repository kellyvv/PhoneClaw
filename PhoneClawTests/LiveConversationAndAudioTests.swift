import CoreImage
import Foundation
import XCTest
@testable import PhoneClaw

final class LiveConversationAndAudioTests: XCTestCase {

    // MARK: - 1. LiveOutputParser 流式标签切分

    func testLiveOutputParserHandlesCompleteInterruptedThinkingAndLenientModes() {
        // ✓ + 空格 + 正文
        let completeParser = LiveOutputParser()
        var events = completeParser.consume(delta: "  \n")
        XCTAssertTrue(events.isEmpty)
        events += completeParser.consume(delta: "✓ 你好")
        events += completeParser.consume(delta: "世界")
        events += completeParser.finish()

        XCTAssertEqual(describeLiveEvents(events), [
            "marker:✓",
            "speech:你好",
            "speech:世界",
            "done",
        ])

        // ○ 被打断：立刻 done 并吞掉后续一切 token，再次 finish() 不得重复发射 .done
        let interruptedParser = LiveOutputParser()
        let interruptedEvents = interruptedParser.consume(delta: " ○ 忽略尾巴")
            + interruptedParser.consume(delta: "继续忽略")
            + interruptedParser.finish()
        XCTAssertEqual(describeLiveEvents(interruptedEvents), [
            "marker:○",
            "done",
        ])

        // ◐ 思考中：静默退场
        let thinkingParser = LiveOutputParser()
        let thinkingEvents = thinkingParser.consume(delta: "◐")
            + thinkingParser.consume(delta: "思考内容不朗读")
        XCTAssertEqual(describeLiveEvents(thinkingEvents), [
            "marker:◐",
            "done",
        ])

        // 无 marker 宽松模式
        let lenientParser = LiveOutputParser()
        let lenientEvents = lenientParser.consume(delta: "直接回答") + lenientParser.finish()
        XCTAssertEqual(describeLiveEvents(lenientEvents), [
            "speech:直接回答",
            "done",
        ])
    }

    func testLiveOutputParserSplitsCrossChunkToolCallAndPreservesNonTagAngleBrackets() {
        let parser = LiveOutputParser()
        let full = "✓ 先查一下<tool_call>{\"name\":\"web-search\",\"arguments\":{\"query\":\"天气\"}}</tool_call>尾部忽略"

        // 按 2 字符碎片喂入，检验 <tool_call> 跨 delta 截断与重组
        var events: [LiveOutputEvent] = []
        var idx = full.startIndex
        while idx < full.endIndex {
            let next = full.index(idx, offsetBy: 2, limitedBy: full.endIndex) ?? full.endIndex
            events.append(contentsOf: parser.consume(delta: String(full[idx..<next])))
            idx = next
        }

        let speech = events.compactMap { event -> String? in
            if case .speechToken(let text) = event { return text }
            return nil
        }.joined()
        XCTAssertEqual(speech, "先查一下")

        let skillCalls = events.compactMap { event -> LiveSkillCall? in
            if case .skillCall(let call) = event { return call }
            return nil
        }
        XCTAssertEqual(skillCalls.count, 1)
        XCTAssertEqual(skillCalls.first?.name, "web-search")
        XCTAssertEqual(skillCalls.first?.arguments["query"] as? String, "天气")

        // 非 tool_call 的 '<' 前缀（如 "1 < 2" 或流尾 "<to"）在 finish 时不得丢失
        let angleParser = LiveOutputParser()
        var angleEvents = angleParser.consume(delta: "✓ 1 < 2 and <to")
        angleEvents += angleParser.finish()
        let angleSpeech = angleEvents.compactMap { event -> String? in
            if case .speechToken(let text) = event { return text }
            return nil
        }.joined()
        XCTAssertEqual(angleSpeech, "1 < 2 and <to")
    }

    func testLiveOutputParserDiscardsUnclosedOrMalformedToolCallGracefully() {
        let unclosed = LiveOutputParser()
        var events1 = unclosed.consume(delta: "✓ 前文<tool_call>{\"name\":\"a\"")
        events1 += unclosed.finish()
        XCTAssertEqual(describeLiveEvents(events1), ["marker:✓", "speech:前文", "done"])

        let malformed = LiveOutputParser()
        let events2 = malformed.consume(delta: "✓ <tool_call>{bad json}</tool_call>")
        XCTAssertEqual(describeLiveEvents(events2), ["marker:✓", "done"])
    }

    // MARK: - 2. LiveTurnProcessor 打断、限流与错误传播

    func testLiveTurnProcessorStreamsNormalInterruptedCappedAndErrorTurns() async throws {
        let inference = ScriptedInferenceService()
        let processor = LiveTurnProcessor(inference: inference)
        processor.locale = .zhCN
        processor.maxOutputTokens = 3

        // 1) 正常带图轮次
        inference.enqueueChunks(["✓ ", "你", "好"])
        var normalEvents: [LiveOutputEvent] = []
        let dummyImage = CIImage(color: .white).cropped(to: CGRect(x: 0, y: 0, width: 4, height: 4))
        for try await event in processor.processTurn(transcript: "看看这是什么", frame: dummyImage, cameraOff: false) {
            normalEvents.append(event)
        }
        XCTAssertEqual(describeLiveEvents(normalEvents), ["marker:✓", "speech:你", "speech:好", "done"])
        XCTAssertEqual(inference.recordedLivePrompts.last?.imageCount, 1)

        // 2) cameraOff=true 且无 frame → prompt 应携带关闭摄像头提示
        inference.enqueueChunks(["○", "不该发出"])
        var interruptedEvents: [LiveOutputEvent] = []
        for try await event in processor.processTurn(transcript: "嗯…", frame: nil, cameraOff: true) {
            interruptedEvents.append(event)
        }
        XCTAssertEqual(describeLiveEvents(interruptedEvents), ["marker:○", "done"])
        XCTAssertEqual(inference.recordedLivePrompts.last?.imageCount, 0)

        // 3) 超过 maxOutputTokens=3 主动截断并收尾 .done
        inference.enqueueChunks(["✓ ", "一", "二", "三", "四", "五"])
        var cappedEvents: [LiveOutputEvent] = []
        for try await event in processor.processTurn(transcript: "长回答", frame: nil) {
            cappedEvents.append(event)
        }
        XCTAssertEqual(describeLiveEvents(cappedEvents), ["marker:✓", "speech:一", "speech:二", "done"])

        // 4) 底层流错误透传
        struct BoomError: Error {}
        inference.enqueueError(BoomError())
        do {
            for try await _ in processor.processTurn(transcript: "出错", frame: nil) {}
            XCTFail("Expected BoomError")
        } catch is BoomError {
            // expected
        }

        // 5) 消费方中途打断（取消任务）必须向下游 tokenStream 传播取消信号
        let upstreamCancelled = AsyncSignal()
        inference.generateLiveHandler = { _, _, _ in
            AsyncThrowingStream { continuation in
                continuation.onTermination = { _ in
                    upstreamCancelled.signal()
                }
                continuation.yield("✓ 持续输出中")
            }
        }
        let consumerTask = Task {
            for try await event in processor.processTurn(transcript: "长回答", frame: nil) {
                if case .speechToken = event {
                    break
                }
            }
        }
        try await consumerTask.value
        await upstreamCancelled.wait()
    }

    // MARK: - 3. OutputSanitizer & StreamingSanitizer

    func testOutputSanitizerChatUIAndLiveVoiceModesWithStreamingIncrementalRelease() {
        // chatUI 保留思考通道标记，剥离 tool_call / end_of_turn / 角色前缀，并保护正常 '<'
        let chatInput = "model\n<|channel|>thought\n分析步骤<channel|>结果：1 < 2 且 Array<String><tool_call>{\"name\":\"x\"}</tool_call><turn|>尾巴"
        let (chatSafe, chatPending) = OutputSanitizer.sanitize(chatInput, mode: .chatUI)
        XCTAssertEqual(chatSafe, "[[PHONECLAW_THINK]]分析步骤[[/PHONECLAW_THINK]]结果：1 < 2 且 Array<String>")
        XCTAssertEqual(chatPending, "")

        // 未闭合已知 ML 标签前缀暂存到 pending，不提前暴露
        let (safePartial, pendingPartial) = OutputSanitizer.sanitize("正文<|chan", mode: .chatUI)
        XCTAssertEqual(safePartial, "正文")
        XCTAssertEqual(pendingPartial, "<|chan")

        // liveVoice 彻底剥离 4 种 Gemma 思考通道与裸 JSON 花括号
        let voiceRaw = "<channel|>thought\n内部推理不许朗读<|channel|>你好{世界}<eos>尾"
        XCTAssertEqual(OutputSanitizer.sanitizeFinal(voiceRaw, mode: .liveVoice), "你好世界")

        // liveVoice 未闭合思考块不泄露任何思考正文
        let unclosedThought = "前句<|channel>thought\n绝不能被TTS朗读"
        XCTAssertEqual(OutputSanitizer.sanitizeFinal(unclosedThought, mode: .liveVoice), "前句")

        // StreamingSanitizer 增量流式吐字无重复、无思考泄漏
        var streamer = StreamingSanitizer(mode: .liveVoice)
        let chunks = ["<|chan", "nel|>thought\n", "秘密想法", "<channel|>", "你好", "，朋友", "<|turn"]
        var buffer = ""
        var emitted = ""
        for chunk in chunks {
            buffer += chunk
            emitted += streamer.feed(buffer)
        }
        emitted += streamer.finalize(buffer)
        XCTAssertEqual(emitted, "你好，朋友")
    }

    // MARK: - 4. WAVEncoder RIFF PCM16 帧格式

    func testWAVEncoderGeneratesSpecCompliantRIFFHeaderAndClampedPCM16Samples() {
        // 空采样 → 44 字节合法头
        let empty = WAVEncoder.encodePCM16(samples: [], sampleRate: 16_000, channelCount: 1)
        XCTAssertEqual(empty.count, 44)
        XCTAssertEqual(String(decoding: empty[0..<4], as: UTF8.self), "RIFF")
        XCTAssertEqual(readUInt32LE(empty, at: 4), 36)
        XCTAssertEqual(String(decoding: empty[8..<12], as: UTF8.self), "WAVE")
        XCTAssertEqual(String(decoding: empty[12..<16], as: UTF8.self), "fmt ")
        XCTAssertEqual(readUInt32LE(empty, at: 16), 16)
        XCTAssertEqual(readUInt16LE(empty, at: 20), 1)       // PCM
        XCTAssertEqual(readUInt16LE(empty, at: 22), 1)       // channels
        XCTAssertEqual(readUInt32LE(empty, at: 24), 16_000)  // sampleRate
        XCTAssertEqual(readUInt32LE(empty, at: 28), 32_000)  // byteRate
        XCTAssertEqual(readUInt16LE(empty, at: 32), 2)       // blockAlign
        XCTAssertEqual(readUInt16LE(empty, at: 34), 16)      // bitsPerSample
        XCTAssertEqual(String(decoding: empty[36..<40], as: UTF8.self), "data")
        XCTAssertEqual(readUInt32LE(empty, at: 40), 0)

        // 越界采样限幅 + 立体声字段 + 非法 sampleRate/channelCount 夹紧为 1
        let wav = WAVEncoder.encodePCM16(
            samples: [-2.0, -1.0, 0.0, 0.5, 1.0, 2.5],
            sampleRate: 24_000,
            channelCount: 2,
            roundSamples: true
        )
        XCTAssertEqual(wav.count, 44 + 6 * 2)
        XCTAssertEqual(readUInt32LE(wav, at: 4), UInt32(36 + 12))
        XCTAssertEqual(readUInt16LE(wav, at: 22), 2)
        XCTAssertEqual(readUInt32LE(wav, at: 28), 96_000)
        XCTAssertEqual(readUInt16LE(wav, at: 32), 4)
        XCTAssertEqual(readUInt32LE(wav, at: 40), 12)

        let decodedSamples = (0..<6).map { i in readInt16LE(wav, at: 44 + i * 2) }
        XCTAssertEqual(decodedSamples, [-32767, -32767, 0, 16384, 32767, 32767])

        let truncatedMode = WAVEncoder.encodePCM16(samples: [0.5], sampleRate: 0, channelCount: 0, roundSamples: false)
        XCTAssertEqual(readUInt16LE(truncatedMode, at: 22), 1)
        XCTAssertEqual(readUInt32LE(truncatedMode, at: 24), 1)
        XCTAssertEqual(readInt16LE(truncatedMode, at: 44), 16383)

        // NaN 与 ±Infinity 采样不得触发 Int16 运行时陷阱
        let nonFinite = WAVEncoder.encodePCM16(
            samples: [.nan, .infinity, -.infinity, .signalingNaN],
            sampleRate: 16_000
        )
        let nonFinitePCM = (0..<4).map { i in readInt16LE(nonFinite, at: 44 + i * 2) }
        XCTAssertEqual(nonFinitePCM, [0, 32767, -32767, 0])
    }

    // MARK: - 5. VoiceTurnController 确定性状态机与宽限期合并

    func testVoiceTurnControllerGraceWindowMergeTimeoutAndReset() async {
        let sleeper = ManualSleeper()
        let controller = VoiceTurnController(sleeper: sleeper)
        controller.graceWindow = 0.25
        controller.pendingStopTimeout = 5.0

        let lock = NSLock()
        var startedCount = 0
        var confirmedBatches: [[Float]] = []
        var cancelledCount = 0

        controller.onTurnStarted = { lock.withLock { startedCount += 1 } }
        controller.onTurnConfirmed = { samples in lock.withLock { confirmedBatches.append(samples) } }
        controller.onTurnCancelled = { lock.withLock { cancelledCount += 1 } }

        // listening 态下 speechEnd 被忽略
        controller.handleSpeechEnd(samples: [9.0])
        XCTAssertEqual(controller.phase, .listening)

        // 1) 宽限期内恢复讲话：合并两段采样且不重复触发 onTurnStarted
        controller.handleSpeechStart()
        XCTAssertEqual(controller.phase, .recording)
        XCTAssertEqual(lock.withLock { startedCount }, 1)

        controller.handleSpeechEnd(samples: [0.1, 0.2])
        XCTAssertEqual(controller.phase, .pendingStop)
        await sleeper.waitForPendingCount(2)

        // 宽限期内再次 speechStart → 回到 recording
        controller.handleSpeechStart()
        XCTAssertEqual(controller.phase, .recording)
        XCTAssertEqual(lock.withLock { startedCount }, 1)

        controller.handleSpeechEnd(samples: [0.3, 0.4])
        XCTAssertEqual(controller.phase, .pendingStop)
        await sleeper.waitForPendingCount(2)

        // 推进宽限期定时器（0.25s）→ 确认并合并 [0.1, 0.2, 0.3, 0.4]
        XCTAssertTrue(sleeper.resumeMatching(duration: 0.25))
        try? await Task.sleep(for: .milliseconds(30))

        XCTAssertEqual(controller.phase, .listening)
        XCTAssertEqual(lock.withLock { confirmedBatches }, [[0.1, 0.2, 0.3, 0.4]])
        XCTAssertEqual(lock.withLock { cancelledCount }, 0)

        // 2) 防御性超时先于宽限期触发 → 触发 onTurnCancelled 且丢弃缓冲
        controller.handleSpeechStart()
        controller.handleSpeechEnd(samples: [0.5])
        await sleeper.waitForPendingCount(2)
        XCTAssertTrue(sleeper.resumeMatching(duration: 5.0))
        try? await Task.sleep(for: .milliseconds(30))

        XCTAssertEqual(controller.phase, .listening)
        XCTAssertEqual(lock.withLock { cancelledCount }, 1)
        XCTAssertEqual(lock.withLock { confirmedBatches.count }, 1)

        // 3) reset() 中断挂起状态，不触发确认也不触发超时取消
        controller.handleSpeechStart()
        controller.handleSpeechEnd(samples: [0.9])
        await sleeper.waitForPendingCount(2)
        controller.reset()
        try? await Task.sleep(for: .milliseconds(30))

        XCTAssertEqual(controller.phase, .listening)
        XCTAssertEqual(lock.withLock { confirmedBatches.count }, 1)
        XCTAssertEqual(lock.withLock { cancelledCount }, 1)

        sleeper.cancelAll()
    }

    // MARK: - Helpers

    private func describeLiveEvents(_ events: [LiveOutputEvent]) -> [String] {
        events.map { event in
            switch event {
            case .marker(let m): return "marker:\(m.rawValue)"
            case .speechToken(let text): return "speech:\(text)"
            case .skillCall(let call): return "skill:\(call.name)"
            case .skillResult(let result): return "result:\(result)"
            case .done: return "done"
            }
        }
    }

    private func readUInt16LE(_ data: Data, at offset: Int) -> UInt16 {
        UInt16(data[offset]) | (UInt16(data[offset + 1]) << 8)
    }

    private func readInt16LE(_ data: Data, at offset: Int) -> Int16 {
        Int16(bitPattern: readUInt16LE(data, at: offset))
    }

    private func readUInt32LE(_ data: Data, at offset: Int) -> UInt32 {
        UInt32(data[offset])
            | (UInt32(data[offset + 1]) << 8)
            | (UInt32(data[offset + 2]) << 16)
            | (UInt32(data[offset + 3]) << 24)
    }
}
