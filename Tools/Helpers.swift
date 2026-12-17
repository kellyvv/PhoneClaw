import Foundation
import PhoneClawCore

// MARK: - JSON Utilities

func jsonString(_ object: Any) -> String {
    guard JSONSerialization.isValidJSONObject(object),
          let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]),
          let string = String(data: data, encoding: .utf8) else {
        return tr(
            "{\"success\": false, \"error\": \"JSON 编码失败\"}",
            "{\"success\": false, \"error\": \"JSON encoding failed\"}",
            "{\"success\": false, \"error\": \"JSON エンコードに失敗しました\"}"
        )
    }
    return string
}

// MARK: - Tool Result Payloads

func successPayload(
    result: String,
    extras: [String: Any] = [:]
) -> String {
    var payload = extras
    payload["success"] = true
    payload["status"] = "succeeded"
    payload["result"] = result
    return jsonString(payload)
}

func failurePayload(error: String, extras: [String: Any] = [:]) -> String {
    var payload = extras
    payload["success"] = false
    payload["status"] = "failed"
    payload["error"] = error
    return jsonString(payload)
}

func canonicalToolResult(
    toolName: String,
    toolResult: String
) -> CanonicalToolResult {
    let trimmed = toolResult.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else {
        return CanonicalToolResult(
            success: true,
            summary: tr(
                "已完成，但没有返回可展示的内容。",
                "Done, but there was no displayable result.",
                "完了しましたが、表示できる内容はありませんでした。"
            ),
            detail: ""
        )
    }

    if let data = trimmed.data(using: .utf8),
       let payload = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
        if let success = payload["success"] as? Bool,
           !success {
            let errorText = (payload["error"] as? String)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return CanonicalToolResult(
                success: false,
                summary: errorText.isEmpty
                    ? tr(
                        "这项操作没有完成。",
                        "This action could not be completed.",
                        "この操作は完了できませんでした。"
                    )
                    : tr(
                        "这项操作没有完成：\(errorText)",
                        "This action could not be completed: \(errorText)",
                        "この操作は完了できませんでした：\(errorText)"
                    ),
                detail: trimmed,
                errorCode: payload["error_code"] as? String
            )
        }

        if let result = payload["result"] as? String {
            let summary = result.trimmingCharacters(in: .whitespacesAndNewlines)
            if !summary.isEmpty {
                return CanonicalToolResult(
                    success: true,
                    summary: summary,
                    detail: trimmed
                )
            }
        }
    }

    return CanonicalToolResult(
        success: true,
        summary: trimmed,
        detail: trimmed
    )
}

// MARK: - Date Helpers

func parseISO8601Date(_ raw: String) -> Date? {
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return nil }

    let isoFormatters: [ISO8601DateFormatter] = [
        {
            let formatter = ISO8601DateFormatter()
            formatter.timeZone = .current
            formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            return formatter
        }(),
        {
            let formatter = ISO8601DateFormatter()
            formatter.timeZone = .current
            formatter.formatOptions = [.withInternetDateTime]
            return formatter
        }()
    ]

    for formatter in isoFormatters {
        if let date = formatter.date(from: trimmed) {
            return date
        }
    }

    let formats = [
        "yyyy-MM-dd'T'HH:mm:ss",
        "yyyy-MM-dd'T'HH:mm",
        "yyyy-MM-dd HH:mm:ss",
        "yyyy-MM-dd HH:mm"
    ]

    for format in formats {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = .current
        formatter.dateFormat = format
        if let date = formatter.date(from: trimmed) {
            return date
        }
    }

    return nil
}

func iso8601String(from date: Date) -> String {
    let formatter = ISO8601DateFormatter()
    formatter.timeZone = .current
    formatter.formatOptions = [.withInternetDateTime]
    return formatter.string(from: date)
}

func displayDateTimeString(from date: Date) -> String {
    let formatter = DateFormatter()
    formatter.locale = LanguageService.shared.current.isJapanese
        ? Locale(identifier: "ja_JP")
        : (LanguageService.shared.current.isChinese
            ? Locale(identifier: "zh_Hans_CN")
            : Locale(identifier: "en_US"))
    formatter.timeZone = .current
    formatter.dateStyle = .medium
    formatter.timeStyle = .short
    return formatter.string(from: date)
}

// MARK: - Flexible Tool DateTime Parsing
//
// 设计原则: SKILL/TOOL 契约按**最低能力的模型**来设计. 弱模型 (E2B 2B) 不会
// 把"明天下午两点"算成 ISO 8601, 但能复制原字符串; tool 自己接住任何合理的
// 时间表达式.
//
// 这里**不写规则化的中文解析器** (上一版尝试过 — 几百行 regex/数字/时段映射,
// 覆盖不全 + 维护成本高). 改用 Apple 自带的 NSDataDetector — 跨语言 (中/英)、
// 系统级、零维护. 它处理不了的就让 tool 返失败, 让模型问用户.
//
// 解析顺序:
//   1. parseISO8601Date — 强模型 (E4B+) 直接给 ISO 8601, 0 开销
//   2. NSDataDetector — Apple 内置, 处理常见自然语言时间表达
//
// 任何一步成功就返回, 都失败才返回 nil → tool 走 failurePayload → 模型问用户.

enum SlotKind: String {
    case temporal
    case person
    case location
    case quantity
    case content
    case appEntity
}

enum SlotResolutionStatus: String {
    case resolved
    case missing
    case ambiguous
    case unresolved
}

struct SlotProvenance {
    let sourceText: String
    let resolverID: String
    let method: String
    let confidence: Double
}

struct TemporalSlotValue {
    let date: Date
    let hasExplicitTime: Bool
}

struct TemporalSlotResolution {
    let kind: SlotKind
    let status: SlotResolutionStatus
    let value: TemporalSlotValue?
    let provenance: SlotProvenance?
    let message: String?

    static func resolved(
        date: Date,
        hasExplicitTime: Bool,
        sourceText: String,
        method: String,
        confidence: Double
    ) -> TemporalSlotResolution {
        TemporalSlotResolution(
            kind: .temporal,
            status: .resolved,
            value: TemporalSlotValue(date: date, hasExplicitTime: hasExplicitTime),
            provenance: SlotProvenance(
                sourceText: sourceText,
                resolverID: TemporalSlotResolver.resolverID,
                method: method,
                confidence: confidence
            ),
            message: nil
        )
    }

    static func unresolved(_ sourceText: String, message: String) -> TemporalSlotResolution {
        TemporalSlotResolution(
            kind: .temporal,
            status: .unresolved,
            value: nil,
            provenance: SlotProvenance(
                sourceText: sourceText,
                resolverID: TemporalSlotResolver.resolverID,
                method: "none",
                confidence: 0
            ),
            message: message
        )
    }
}

enum TemporalSlotResolver {
    static let resolverID = "temporal.foundation.detector.v1"

    static func resolve(_ raw: String, anchor: Date = Date()) -> TemporalSlotResolution {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return .unresolved(raw, message: "empty temporal expression")
        }

        if let date = parseISO8601Date(trimmed) {
            return .resolved(
                date: date,
                hasExplicitTime: true,
                sourceText: trimmed,
                method: "iso8601",
                confidence: 1
            )
        }

        switch parseOmittedMonthDayDateTime(trimmed, anchor: anchor) {
        case .resolved(let date, let hasExplicitTime):
            return .resolved(
                date: date,
                hasExplicitTime: hasExplicitTime,
                sourceText: trimmed,
                method: "omitted_month_day",
                confidence: hasExplicitTime ? 0.86 : 0.74
            )
        case .invalidTime:
            return .unresolved(trimmed, message: "invalid omitted-month time expression")
        case .notApplicable:
            break
        }

        if let englishTime = parseEnglishTimeOnly(trimmed, anchor: anchor) {
            return .resolved(
                date: englishTime,
                hasExplicitTime: true,
                sourceText: trimmed,
                method: "english_time_only",
                confidence: 0.82
            )
        }

        guard let date = parseDateTimeWithDataDetector(trimmed, anchor: anchor) else {
            return .unresolved(trimmed, message: "no date detector match")
        }

        var calendar = Calendar.current
        calendar.timeZone = .current
        let comps = calendar.dateComponents([.hour, .minute, .second], from: date)
        let isExactNoon = comps.hour == 12 && comps.minute == 0 && comps.second == 0
        let isShortInput = trimmed.count <= 4
        let hasExplicitTime = !(isExactNoon && isShortInput)

        return .resolved(
            date: date,
            hasExplicitTime: hasExplicitTime,
            sourceText: trimmed,
            method: "data_detector",
            confidence: hasExplicitTime ? 0.78 : 0.68
        )
    }
}

func parseToolDateTime(_ raw: String, anchor: Date = Date()) -> Date? {
    parseToolDateTimeDetailed(raw, anchor: anchor)?.date
}

/// 比 parseToolDateTime 更细 — 同时返回"用户是否给了具体时间".
///
/// 信号: NSDataDetector 对纯日期输入 (如 "今天" / "明天" / "5月3日") 默认补正午 12:00:00;
/// 对带时间的输入会得出真实小时. 结合 raw 长度 (短串更可能是纯日期) 可以判别.
///
/// 这是通用 NLP-风格的日期完整性检测, 不感知具体 SKILL — Calendar / Reminders /
/// 任何要求"用户必须给具体时间"的 tool 都能复用. 不是 SKILL 业务规则.
func parseToolDateTimeDetailed(_ raw: String, anchor: Date = Date()) -> (date: Date, hasExplicitTime: Bool)? {
    guard let value = TemporalSlotResolver.resolve(raw, anchor: anchor).value else {
        return nil
    }
    return (value.date, hasExplicitTime: value.hasExplicitTime)
}

func rawChineseOmittedMonthDayDateTimeExpression(in text: String) -> String? {
    let rawMinuteAlternatives = [
        #"半"#,
        #"[整正]"#,
        #"[一二两兩三123１２３]\s*刻"#,
        #"(?:[零〇0０]\s*)?(?:[0-9０-９]{1,2}|[零〇一二两兩三四五六七八九十]{1,3})\s*分(?![钟鐘])"#,
        #"(?:[零〇]\s*[一二两兩三四五六七八九0-9０-９]|[0０][0-9０-９])(?!\s*(?:楼|号|人|个|次|天|周|月|年|分))"#,
        #"[0-9０-９]{2}(?!\s*(?:楼|号|人|个|次|天|周|月|年|分|[0-9０-９]))"#,
        #"[二三四五]?十[一二两兩三四五六七八九]?(?!\s*(?:楼|号|人|个|次|天|周|月|年|分))"#
    ].joined(separator: "|")
    let rawColonTime = #"(?<![0-9０-９])[0-9０-９]{1,2}\s*[:：]\s*[0-9０-９]{1,2}(?:\s*[:：]\s*[0-9０-９]{1,2})?(?![0-9０-９])(?:\s*(?:a\.?m\.?|p\.?m\.?)(?![A-Za-z]))?"#
    let rawChineseTime = "(?<![0-9０-９一二两兩三四五六七八九十零〇第])(?:[0-9０-９]{1,2}|[零〇一二两兩三四五六七八九十]{1,3})\\s*\(chineseClockHourUnitPattern)(?:\\s*(?:\(rawMinuteAlternatives)))?(?:\\s*(?:[0-9０-９]{1,2}|[零〇一二两兩三四五六七八九十]{1,3})\\s*秒(?![钟鐘]))?(?:\\s*(?:a\\.?m\\.?|p\\.?m\\.?)(?![A-Za-z]))?"
    let rawMeridiemTime = #"(?<![0-9０-９])[0-9０-９]{1,2}\s*(?:a\.?m\.?|p\.?m\.?)(?![A-Za-z])"#
    let pattern = "[一二三四五六七八九十廿卅两兩〇零0-9０-９]{1,3}\\s*(?:号|日)(?:\\s*(?:\(chineseClockPeriodPattern)\\s*)?(?:\(rawColonTime)|\(rawChineseTime)|\(rawMeridiemTime)))?"
    guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else {
        return nil
    }
    let fullRange = NSRange(text.startIndex..., in: text)
    let matches = regex.matches(in: text, options: [], range: fullRange)
    guard !matches.isEmpty else { return nil }

    let negationRegex = try? NSRegularExpression(
        pattern: #"(?:不是|不要|别|非|取消|不用)(?:在|于|定在|约在|设在|放到|放在|放|到)?$"#,
        options: []
    )
    let replacementSourceRegex = try? NSRegularExpression(
        pattern: #"^(?:的)?(?:改成|改到|改为|换成|换到|调成|调到|移到|推迟到|提前到|顺延到)"#,
        options: []
    )
    let adjacentNumeralSet = CharacterSet(charactersIn: "一二三四五六七八九十廿卅两〇零0123456789０１２３４５６７８９")

    var candidates: [String] = []
    for match in matches {
        guard let matchedRange = Range(match.range, in: text) else { continue }
        let raw = String(text[matchedRange]).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else { continue }

        // 1) 必须确实是省略月份的合法日号（1...31）：严禁截取显式月份（如 "5月29号"、"下个月15号"）、
        //    序号（"第3号"）或更长数字串的尾段（如 "1029号"）。
        if matchedRange.lowerBound > text.startIndex {
            let immediatePrevIndex = text.index(before: matchedRange.lowerBound)
            let immediatePrev = text[immediatePrevIndex]
            if immediatePrev.unicodeScalars.allSatisfy({ adjacentNumeralSet.contains($0) }) {
                continue
            }
            let precedingNonSpace = String(text[..<matchedRange.lowerBound])
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if let lastNonSpace = precedingNonSpace.last,
               lastNonSpace == "月" || lastNonSpace == "第" {
                continue
            }
        }
        guard firstOmittedMonthDayMatch(in: raw) != nil else {
            continue
        }

        // 2) 检查匹配前紧邻文本是否带否定词（支持“不是二十九号”、“不是在二十九号”、“别定在二十九号”等）
        let prefixStart = text.index(matchedRange.lowerBound, offsetBy: -8, limitedBy: text.startIndex) ?? text.startIndex
        let prefixText = String(text[prefixStart..<matchedRange.lowerBound])
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if let negationRegex,
           negationRegex.firstMatch(in: prefixText, range: NSRange(prefixText.startIndex..., in: prefixText)) != nil {
            continue
        }

        // 3) 检查匹配后紧邻文本是否为“改成/改到/换成...”：若是，说明该日期是被替换的旧日期而非目标日期
        let suffixEnd = text.index(matchedRange.upperBound, offsetBy: 8, limitedBy: text.endIndex) ?? text.endIndex
        let suffixText = String(text[matchedRange.upperBound..<suffixEnd])
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if let replacementSourceRegex,
           replacementSourceRegex.firstMatch(in: suffixText, range: NSRange(suffixText.startIndex..., in: suffixText)) != nil {
            continue
        }

        candidates.append(raw)
    }

    if let preferredWithTime = candidates.last(where: { containsExplicitTimeCue($0) }) {
        return preferredWithTime
    }
    return candidates.last
}

private func parseDateTimeWithDataDetector(_ raw: String, anchor: Date) -> Date? {
    guard let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.date.rawValue)
    else { return nil }
    let range = NSRange(raw.startIndex..., in: raw)
    let matches = detector.matches(in: raw, range: range)
    // 取第一个匹配 (最高置信度). NSDataDetector 内部用 anchor=now 做相对计算.
    return matches.first?.date
}

private func parseEnglishTimeOnly(_ raw: String, anchor: Date) -> Date? {
    let normalized = normalizeEnglishTimeOnly(raw)
    guard !normalized.isEmpty else { return nil }

    let hourWords: [String: Int] = [
        "zero": 0,
        "one": 1,
        "two": 2,
        "three": 3,
        "four": 4,
        "five": 5,
        "six": 6,
        "seven": 7,
        "eight": 8,
        "nine": 9,
        "ten": 10,
        "eleven": 11,
        "twelve": 12
    ]
    let minuteWords: [String: Int] = [
        "oh five": 5,
        "five": 5,
        "ten": 10,
        "fifteen": 15,
        "quarter": 15,
        "twenty": 20,
        "twenty five": 25,
        "thirty": 30,
        "half": 30,
        "forty": 40,
        "forty five": 45,
        "quarter to": 45,
        "fifty": 50,
        "fifty five": 55
    ]

    let tokens = normalized.split(separator: " ").map(String.init)
    guard !tokens.isEmpty else { return nil }

    var hour: Int?
    var minute = 0
    var meridiem: String?

    if tokens.count == 1 {
        hour = Int(tokens[0]) ?? hourWords[tokens[0]]
    } else if tokens.count == 2 {
        if let numericHour = Int(tokens[0]), ["am", "pm"].contains(tokens[1]) {
            hour = numericHour
            meridiem = tokens[1]
        } else if let wordHour = hourWords[tokens[0]], ["am", "pm"].contains(tokens[1]) {
            hour = wordHour
            meridiem = tokens[1]
        } else if let wordHour = hourWords[tokens[0]], let wordMinute = minuteWords[tokens[1]] {
            hour = wordHour
            minute = wordMinute
        }
    } else if tokens.count == 3 {
        let minuteText = "\(tokens[1]) \(tokens[2])"
        if let wordHour = hourWords[tokens[0]], let wordMinute = minuteWords[minuteText] {
            hour = wordHour
            minute = wordMinute
        } else if let wordHour = hourWords[tokens[0]],
                  let wordMinute = minuteWords[tokens[1]],
                  ["am", "pm"].contains(tokens[2]) {
            hour = wordHour
            minute = wordMinute
            meridiem = tokens[2]
        }
    } else if tokens.count == 4 {
        let minuteText = "\(tokens[1]) \(tokens[2])"
        if let wordHour = hourWords[tokens[0]],
           let wordMinute = minuteWords[minuteText],
           ["am", "pm"].contains(tokens[3]) {
            hour = wordHour
            minute = wordMinute
            meridiem = tokens[3]
        }
    }

    if hour == nil {
        let parts = normalized.split(separator: ":").map(String.init)
        if parts.count == 2,
           let numericHour = Int(parts[0]),
           let numericMinute = Int(parts[1]),
           (0...59).contains(numericMinute) {
            hour = numericHour
            minute = numericMinute
        }
    }

    guard let parsedHour = hour,
          (0...23).contains(parsedHour),
          (0...59).contains(minute) else {
        return nil
    }

    return nextEnglishTimeOnlyDate(
        hour: parsedHour,
        minute: minute,
        meridiem: meridiem,
        anchor: anchor
    )
}

private func normalizeEnglishTimeOnly(_ raw: String) -> String {
    var text = raw.lowercased()
        .replacingOccurrences(of: #"[\.,!?]"#, with: " ", options: .regularExpression)
        .replacingOccurrences(of: #"["'“”‘’]"#, with: " ", options: .regularExpression)
        .replacingOccurrences(of: #"\bo['’]?clock\b"#, with: " ", options: .regularExpression)
        .replacingOccurrences(of: #"\bat\b"#, with: " ", options: .regularExpression)
        .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
        .trimmingCharacters(in: .whitespacesAndNewlines)

    text = text
        .replacingOccurrences(of: #"(\d)\s*(a\.?m\.?|p\.?m\.?)\b"#, with: "$1 $2", options: .regularExpression)
        .replacingOccurrences(of: #"a\.?m\.?"#, with: "am", options: .regularExpression)
        .replacingOccurrences(of: #"p\.?m\.?"#, with: "pm", options: .regularExpression)
        .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
        .trimmingCharacters(in: .whitespacesAndNewlines)
    return text
}

private func nextEnglishTimeOnlyDate(
    hour: Int,
    minute: Int,
    meridiem: String?,
    anchor: Date
) -> Date? {
    var calendar = Calendar.current
    calendar.timeZone = .current

    func hour24(_ hour: Int, meridiem: String?) -> [Int] {
        if meridiem == "am" {
            return [hour == 12 ? 0 : hour]
        }
        if meridiem == "pm" {
            return [hour == 12 ? 12 : hour + 12]
        }
        if hour == 0 || hour > 12 {
            return [hour]
        }
        if hour == 12 {
            return [12]
        }
        return [hour, hour + 12]
    }

    let dayStart = calendar.startOfDay(for: anchor)
    for dayOffset in 0...2 {
        guard let day = calendar.date(byAdding: .day, value: dayOffset, to: dayStart) else {
            continue
        }
        for candidateHour in hour24(hour, meridiem: meridiem).sorted() {
            var components = calendar.dateComponents([.year, .month, .day], from: day)
            components.hour = candidateHour
            components.minute = minute
            components.second = 0
            components.calendar = calendar
            components.timeZone = calendar.timeZone
            guard let candidate = calendar.date(from: components),
                  candidate > anchor else {
                continue
            }
            return candidate
        }
    }

    return nil
}

private enum OmittedMonthDayParseOutcome {
    case resolved(date: Date, hasExplicitTime: Bool)
    case invalidTime
    case notApplicable
}

private enum DeterministicTimeParseResult {
    case parsed(hour: Int, minute: Int, second: Int, dayCarry: Int)
    case invalid
    case unmatched
}

private let chineseClockPeriodPattern = #"(?:凌晨|半夜|午夜|清晨|早上|早晨|今早|明早|上午|中午|正午|下午|午后|傍晚|黄昏|晚上|晚间|今晚|明晚|夜里|夜间|(?<![最不趁较較更太过過挺很早晚偏略稍多再越起赶趕])[早晚])"#
private let chineseClockHourUnitPattern = #"(?:点|[时時](?![间間候代期长長差区區刻速效]|半[会會]))"#

private enum ChineseTimePeriod {
    case earlyMorning
    case morning
    case noon
    case afternoon
    case evening

    init?(rawToken: String) {
        switch rawToken {
        case "凌晨", "半夜", "午夜":
            self = .earlyMorning
        case "清晨", "早上", "早晨", "今早", "明早", "上午", "早":
            self = .morning
        case "中午", "正午":
            self = .noon
        case "下午", "午后":
            self = .afternoon
        case "傍晚", "黄昏", "晚上", "晚间", "今晚", "明晚", "夜里", "夜间", "晚":
            self = .evening
        default:
            return nil
        }
    }
}

private enum EnglishMeridiem {
    case am
    case pm

    init?(rawToken: String) {
        let normalized = rawToken.lowercased().replacingOccurrences(of: ".", with: "")
        switch normalized {
        case "am":
            self = .am
        case "pm":
            self = .pm
        default:
            return nil
        }
    }
}

/// NSDataDetector 对中文“二十九号上午七点三十分”这类省略月份的表达只会匹配
/// “上午七点三十分”, 丢掉“二十九号”；对无时段前缀的“29号7点半”更会按系统当前墙钟
/// 在上午解析成 07:30、在下午漂移成 19:30，甚至对“29号7点”直接返回 nil。
/// 这里对“几号/几日”省略月份的日期做确定性解析：显式时刻优先用纯规则提取（零墙钟依赖），
/// 月份按 anchor 所在月份补齐；如果结果已经过去, 滚到下一个有效月份。
private func parseOmittedMonthDayDateTime(
    _ raw: String,
    anchor: Date
) -> OmittedMonthDayParseOutcome {
    guard let dayMatch = firstOmittedMonthDayMatch(in: raw) else {
        return .notApplicable
    }

    let hasExplicitTime = containsExplicitTimeCue(raw)
    let matchedOnlyDate = raw.trimmingCharacters(in: .whitespacesAndNewlines).count == dayMatch.matchedText.count
    guard hasExplicitTime || matchedOnlyDate else {
        return .notApplicable
    }

    var calendar = Calendar.current
    calendar.timeZone = .current

    let hour: Int
    let minute: Int
    let second: Int
    let dayCarry: Int

    if hasExplicitTime {
        var timeSource = raw
        timeSource.replaceSubrange(dayMatch.range, with: " ")

        switch parseDeterministicExplicitTime(in: timeSource) {
        case .parsed(let parsedHour, let parsedMinute, let parsedSecond, let parsedDayCarry):
            hour = parsedHour
            minute = parsedMinute
            second = parsedSecond
            dayCarry = parsedDayCarry
        case .invalid:
            return .invalidTime
        case .unmatched:
            guard let detectorDate = parseDateTimeWithDataDetector(raw, anchor: anchor) else {
                // 若文本声明了明确时刻但未能抽出任何有效时分信息，绝不静默伪造正午 12:00 并声称 hasExplicitTime=true。
                return .invalidTime
            }
            let comps = calendar.dateComponents([.hour, .minute, .second], from: detectorDate)
            guard let detectedHour = comps.hour, let detectedMinute = comps.minute else {
                return .invalidTime
            }
            hour = detectedHour
            minute = detectedMinute
            second = comps.second ?? 0
            dayCarry = 0
        }
    } else {
        hour = 12
        minute = 0
        second = 0
        dayCarry = 0
    }

    guard let resolvedDate = nextDate(
        matchingDay: dayMatch.day,
        hour: hour,
        minute: minute,
        second: second,
        dayCarry: dayCarry,
        hasExplicitTime: hasExplicitTime,
        anchor: anchor,
        calendar: calendar
    ) else {
        return .invalidTime
    }

    return .resolved(date: resolvedDate, hasExplicitTime: hasExplicitTime)
}

private func parseDeterministicExplicitTime(in raw: String) -> DeterministicTimeParseResult {
    let normalized = normalizeDeterministicTimeText(raw)
    let nsRange = NSRange(normalized.startIndex..., in: normalized)

    // 1. 冒号时刻（支持 `15:30`、`上午7:30`、`7:30 pm`、`07:30:15`；显式捕获超长数字串以直接拒绝非法值）
    let colonPattern = "(?:(\(chineseClockPeriodPattern))\\s*)?(?<!\\d)(\\d+)\\s*:\\s*(\\d+)(?:\\s*:\\s*(\\d+))?(?!\\d)(?:\\s*(a\\.?m\\.?|p\\.?m\\.?)(?![A-Za-z]))?"
    if let colonRegex = try? NSRegularExpression(pattern: colonPattern, options: [.caseInsensitive]),
       let match = colonRegex.firstMatch(in: normalized, range: nsRange) {
        let period = captureString(normalized, match, 1).flatMap(ChineseTimePeriod.init(rawToken:))
        let meridiem = captureString(normalized, match, 5).flatMap(EnglishMeridiem.init(rawToken:))
        guard let hourText = captureString(normalized, match, 2),
              let minuteText = captureString(normalized, match, 3),
              hourText.count <= 2,
              minuteText.count <= 2,
              let rawHour = Int(hourText),
              let minute = Int(minuteText),
              (0...59).contains(minute) else {
            return .invalid
        }
        let second: Int
        if let secondText = captureString(normalized, match, 4) {
            guard secondText.count <= 2,
                  let parsedSecond = Int(secondText),
                  (0...59).contains(parsedSecond) else {
                return .invalid
            }
            second = parsedSecond
        } else {
            second = 0
        }
        guard let resolved = resolveDeterministicHour(rawHour: rawHour, period: period, meridiem: meridiem) else {
            return .invalid
        }
        return .parsed(hour: resolved.hour, minute: minute, second: second, dayCarry: resolved.dayCarry)
    }

    // 2. 中文「点/时」时刻（支持 `7点半`、`下午3点30分`、`上午七点三十分`、`中午12点`、`下午两点一刻` 等）
    let minuteAlternatives = [
        #"半"#,
        #"[整正]"#,
        #"[一二两三123]\s*刻"#,
        #"(?:[零〇0]\s*)?(?:[0-9]+|[零〇一二两三四五六七八九十]{1,3})\s*分(?![钟鐘])"#,
        #"(?:[零〇]\s*[一二两三四五六七八九0-9]|0[0-9])(?!\s*(?:楼|号|人|个|次|天|周|月|年|分))"#,
        #"[0-9]{2}(?!\s*(?:楼|号|人|个|次|天|周|月|年|分|\d))"#,
        #"[二三四五]?十[一二两三四五六七八九]?(?!\s*(?:楼|号|人|个|次|天|周|月|年|分))"#
    ].joined(separator: "|")
    let chineseTimePattern = "(?:(\(chineseClockPeriodPattern))\\s*)?(?<![0-9一二两三四五六七八九十零〇第])([0-9]+|[零〇一二两三四五六七八九十]{1,3})\\s*\(chineseClockHourUnitPattern)(?:\\s*(\(minuteAlternatives)))?(?:\\s*([0-9]+|[零〇一二两三四五六七八九十]{1,3})\\s*秒(?![钟鐘]))?(?:\\s*(a\\.?m\\.?|p\\.?m\\.?)(?![A-Za-z]))?"
    if let chineseRegex = try? NSRegularExpression(pattern: chineseTimePattern, options: [.caseInsensitive]),
       let match = chineseRegex.firstMatch(in: normalized, range: nsRange) {
        let period = captureString(normalized, match, 1).flatMap(ChineseTimePeriod.init(rawToken:))
        let meridiem = captureString(normalized, match, 5).flatMap(EnglishMeridiem.init(rawToken:))
        guard let hourText = captureString(normalized, match, 2),
              !isOverlongASCIIDigits(hourText),
              let rawHour = parseChineseCardinal(hourText),
              let resolved = resolveDeterministicHour(rawHour: rawHour, period: period, meridiem: meridiem) else {
            return .invalid
        }

        let minute: Int
        if let minuteText = captureString(normalized, match, 3) {
            guard let parsedMinute = parseChineseMinuteToken(minuteText) else {
                return .invalid
            }
            minute = parsedMinute
        } else {
            minute = 0
        }

        let second: Int
        if let secondText = captureString(normalized, match, 4) {
            guard !isOverlongASCIIDigits(secondText),
                  let parsedSecond = parseChineseCardinal(secondText),
                  (0...59).contains(parsedSecond) else {
                return .invalid
            }
            second = parsedSecond
        } else {
            second = 0
        }

        return .parsed(hour: resolved.hour, minute: minute, second: second, dayCarry: resolved.dayCarry)
    }

    // 3. 英文纯小时 + AM/PM（如 `29号 7pm`、`29号 7 a.m.`）
    let meridiemOnlyPattern = "(?:(\(chineseClockPeriodPattern))\\s*)?(?<!\\d)(\\d+)\\s*(a\\.?m\\.?|p\\.?m\\.?)(?![A-Za-z])"
    if let meridiemRegex = try? NSRegularExpression(pattern: meridiemOnlyPattern, options: [.caseInsensitive]),
       let match = meridiemRegex.firstMatch(in: normalized, range: nsRange) {
        let period = captureString(normalized, match, 1).flatMap(ChineseTimePeriod.init(rawToken:))
        let meridiem = captureString(normalized, match, 3).flatMap(EnglishMeridiem.init(rawToken:))
        guard let hourText = captureString(normalized, match, 2),
              hourText.count <= 2,
              let rawHour = Int(hourText),
              let resolved = resolveDeterministicHour(rawHour: rawHour, period: period, meridiem: meridiem) else {
            return .invalid
        }
        return .parsed(hour: resolved.hour, minute: 0, second: 0, dayCarry: resolved.dayCarry)
    }

    return .unmatched
}

private func isOverlongASCIIDigits(_ text: String) -> Bool {
    text.count > 2 && text.unicodeScalars.allSatisfy({ CharacterSet.decimalDigits.contains($0) && $0.isASCII })
}

private func normalizeDeterministicTimeText(_ raw: String) -> String {
    raw
        .replacingOccurrences(of: "０", with: "0")
        .replacingOccurrences(of: "１", with: "1")
        .replacingOccurrences(of: "２", with: "2")
        .replacingOccurrences(of: "３", with: "3")
        .replacingOccurrences(of: "４", with: "4")
        .replacingOccurrences(of: "５", with: "5")
        .replacingOccurrences(of: "６", with: "6")
        .replacingOccurrences(of: "７", with: "7")
        .replacingOccurrences(of: "８", with: "8")
        .replacingOccurrences(of: "９", with: "9")
        .replacingOccurrences(of: "：", with: ":")
        .replacingOccurrences(of: "兩", with: "两")
}

private func captureString(_ text: String, _ match: NSTextCheckingResult, _ group: Int) -> String? {
    guard group < match.numberOfRanges else { return nil }
    let range = match.range(at: group)
    guard range.location != NSNotFound,
          let swiftRange = Range(range, in: text) else {
        return nil
    }
    return String(text[swiftRange])
}

private func resolveDeterministicHour(
    rawHour: Int,
    period: ChineseTimePeriod?,
    meridiem: EnglishMeridiem?
) -> (hour: Int, dayCarry: Int)? {
    guard (0...23).contains(rawHour) else {
        return nil
    }

    if let meridiem {
        guard (1...12).contains(rawHour) else {
            return nil
        }
        let resolvedHour: Int
        switch meridiem {
        case .am:
            resolvedHour = rawHour == 12 ? 0 : rawHour
        case .pm:
            resolvedHour = rawHour == 12 ? 12 : rawHour + 12
        }

        if let period {
            switch (period, meridiem) {
            case (.earlyMorning, .pm), (.morning, .pm), (.afternoon, .am), (.evening, .am):
                return nil
            case (.noon, _) where !(11...17).contains(resolvedHour):
                return nil
            case (.evening, .pm) where resolvedHour == 12:
                return nil
            default:
                break
            }
        }
        return (resolvedHour, 0)
    }

    guard let period else {
        // 无时段修饰时按字面 24 小时制确定性解析，彻底消除墙钟漂移（例如“29号7点半”全天恒为 07:30）。
        return (rawHour, 0)
    }

    switch period {
    case .earlyMorning:
        if rawHour == 12 { return (0, 0) }
        return (0...11).contains(rawHour) ? (rawHour, 0) : nil
    case .morning:
        return (0...12).contains(rawHour) ? (rawHour, 0) : nil
    case .noon:
        if (1...5).contains(rawHour) { return (rawHour + 12, 0) }
        if (11...17).contains(rawHour) { return (rawHour, 0) }
        return nil
    case .afternoon:
        if (1...11).contains(rawHour) { return (rawHour + 12, 0) }
        if (12...23).contains(rawHour) { return (rawHour, 0) }
        return nil
    case .evening:
        if (1...11).contains(rawHour) { return (rawHour + 12, 0) }
        if rawHour == 12 || rawHour == 0 { return (0, 1) }
        return (13...23).contains(rawHour) ? (rawHour, 0) : nil
    }
}

private func parseChineseMinuteToken(_ token: String) -> Int? {
    let compact = token.replacingOccurrences(of: #"\s+"#, with: "", options: .regularExpression)
    if compact == "半" {
        return 30
    }
    if compact == "整" || compact == "正" {
        return 0
    }
    if compact.hasSuffix("刻") {
        let prefix = String(compact.dropLast())
        switch prefix {
        case "1", "一": return 15
        case "2", "二", "两": return 30
        case "3", "三": return 45
        default: return nil
        }
    }

    let stripped = compact.hasSuffix("分") ? String(compact.dropLast()) : compact
    guard !isOverlongASCIIDigits(stripped),
          let value = parseChineseCardinal(stripped),
          (0...59).contains(value) else {
        return nil
    }
    return value
}

private func firstOmittedMonthDayMatch(in raw: String) -> (day: Int, matchedText: String, range: Range<String.Index>)? {
    let pattern = #"([0-3]?\d|[０-３]?[０-９]|[零〇一二两兩三四五六七八九十廿卅]{1,4})(?:号|日)"#
    guard let regex = try? NSRegularExpression(pattern: pattern) else {
        return nil
    }

    let nsRange = NSRange(raw.startIndex..., in: raw)
    for match in regex.matches(in: raw, range: nsRange) {
        guard let fullRange = Range(match.range, in: raw),
              let tokenRange = Range(match.range(at: 1), in: raw) else {
            continue
        }

        if fullRange.lowerBound > raw.startIndex {
            let previous = raw[raw.index(before: fullRange.lowerBound)]
            let numeralSet = CharacterSet(charactersIn: "一二三四五六七八九十廿卅两兩〇零0123456789０１２３４５６７８９")
            if previous.unicodeScalars.allSatisfy({ numeralSet.contains($0) }) {
                continue
            }
            let precedingNonSpace = String(raw[..<fullRange.lowerBound])
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if let lastNonSpace = precedingNonSpace.last,
               lastNonSpace == "月" || lastNonSpace == "第" {
                continue
            }
        }

        let token = String(raw[tokenRange])
        guard let day = parseChineseDayOfMonthToken(token),
              (1...31).contains(day) else {
            continue
        }

        return (day: day, matchedText: String(raw[fullRange]), range: fullRange)
    }

    return nil
}

private func containsExplicitTimeCue(_ raw: String) -> Bool {
    let normalized = normalizeDeterministicTimeText(raw)
    let patterns = [
        #"(?<!\d)\d+\s*:\s*\d+"#,
        #"(?<![0-9一二两三四五六七八九十零〇第])(?:[0-9]+|[零〇一二两三四五六七八九十]{1,3})\s*"# + chineseClockHourUnitPattern,
        #"(?<!\d)\d+\s*(?:a\.?m\.?|p\.?m\.?)(?![A-Za-z])"#
    ]

    return patterns.contains { pattern in
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { return false }
        return regex.firstMatch(in: normalized, range: NSRange(normalized.startIndex..., in: normalized)) != nil
    }
}

private func parseChineseDayOfMonthToken(_ token: String) -> Int? {
    parseChineseCardinal(token)
}

private func parseChineseCardinal(_ token: String) -> Int? {
    let normalized = token
        .trimmingCharacters(in: .whitespacesAndNewlines)
        .replacingOccurrences(of: "两", with: "二")
        .replacingOccurrences(of: "兩", with: "二")
        .replacingOccurrences(of: "〇", with: "零")
        .replacingOccurrences(of: "０", with: "0")
        .replacingOccurrences(of: "１", with: "1")
        .replacingOccurrences(of: "２", with: "2")
        .replacingOccurrences(of: "３", with: "3")
        .replacingOccurrences(of: "４", with: "4")
        .replacingOccurrences(of: "５", with: "5")
        .replacingOccurrences(of: "６", with: "6")
        .replacingOccurrences(of: "７", with: "7")
        .replacingOccurrences(of: "８", with: "8")
        .replacingOccurrences(of: "９", with: "9")

    guard !normalized.isEmpty else {
        return nil
    }

    if normalized.unicodeScalars.allSatisfy({ CharacterSet.decimalDigits.contains($0) && $0.isASCII }),
       let value = Int(normalized) {
        return value
    }

    if normalized.hasPrefix("零"), normalized.count == 2 {
        let suffix = String(normalized.dropFirst())
        if let asciiDigit = Int(suffix), (0...9).contains(asciiDigit) {
            return asciiDigit
        }
        return chineseDigitValue(suffix)
    }

    if normalized.hasPrefix("卅") {
        let suffix = String(normalized.dropFirst())
        if suffix.isEmpty { return 30 }
        guard let ones = chineseDigitValue(suffix), (1...9).contains(ones) else { return nil }
        return 30 + ones
    }
    if normalized.hasPrefix("廿") {
        let suffix = String(normalized.dropFirst())
        if suffix.isEmpty { return 20 }
        guard let ones = chineseDigitValue(suffix), (1...9).contains(ones) else { return nil }
        return 20 + ones
    }
    if normalized == "十" {
        return 10
    }
    if normalized.contains("十") {
        guard normalized.filter({ $0 == "十" }).count == 1,
              let tenIndex = normalized.firstIndex(of: "十") else {
            return nil
        }
        let tensText = String(normalized[..<tenIndex])
        let onesText = String(normalized[normalized.index(after: tenIndex)...])

        let tens: Int
        if tensText.isEmpty {
            tens = 1
        } else {
            guard let parsedTens = chineseDigitValue(tensText), (1...9).contains(parsedTens) else {
                return nil
            }
            tens = parsedTens
        }

        let ones: Int
        if onesText.isEmpty {
            ones = 0
        } else {
            guard let parsedOnes = chineseDigitValue(onesText), (1...9).contains(parsedOnes) else {
                return nil
            }
            ones = parsedOnes
        }
        return tens * 10 + ones
    }

    return chineseDigitValue(normalized)
}

private func chineseDigitValue(_ text: String) -> Int? {
    switch text {
    case "零", "〇": return 0
    case "一": return 1
    case "二": return 2
    case "三": return 3
    case "四": return 4
    case "五": return 5
    case "六": return 6
    case "七": return 7
    case "八": return 8
    case "九": return 9
    default: return nil
    }
}

private func nextDate(
    matchingDay day: Int,
    hour: Int,
    minute: Int,
    second: Int,
    dayCarry: Int = 0,
    hasExplicitTime: Bool,
    anchor: Date,
    calendar: Calendar
) -> Date? {
    guard let currentMonthStart = calendar.dateInterval(of: .month, for: anchor)?.start else {
        return nil
    }

    let anchorDayStart = calendar.startOfDay(for: anchor)
    for monthOffset in 0...12 {
        guard let month = calendar.date(byAdding: .month, value: monthOffset, to: currentMonthStart) else {
            continue
        }
        let monthComponents = calendar.dateComponents([.year, .month], from: month)
        var components = DateComponents()
        components.calendar = calendar
        components.timeZone = calendar.timeZone
        components.year = monthComponents.year
        components.month = monthComponents.month
        components.day = day
        components.hour = hour
        components.minute = minute
        components.second = second

        guard let baseCandidate = calendar.date(from: components) else {
            continue
        }
        let check = calendar.dateComponents([.year, .month, .day], from: baseCandidate)
        guard check.year == components.year,
              check.month == components.month,
              check.day == day else {
            continue
        }

        let candidate: Date
        if dayCarry != 0 {
            guard let shifted = calendar.date(byAdding: .day, value: dayCarry, to: baseCandidate) else {
                continue
            }
            candidate = shifted
        } else {
            candidate = baseCandidate
        }

        if hasExplicitTime {
            if candidate > anchor {
                return candidate
            }
        } else if calendar.startOfDay(for: candidate) >= anchorDayStart {
            return candidate
        }
    }

    return nil
}
