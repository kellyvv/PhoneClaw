import Foundation

// MARK: - 统一 RIFF WAV 编码器

enum WAVEncoder {
    /// 将 Float32 PCM 采样编码为 16-bit 小端 PCM RIFF WAV 数据。
    static func encodePCM16(
        samples: [Float],
        sampleRate: Int,
        channelCount: Int = 1,
        roundSamples: Bool = true
    ) -> Data {
        let safeSampleRate = max(sampleRate, 1)
        let safeChannelCount = max(channelCount, 1)
        let bytesPerSample = MemoryLayout<Int16>.size
        let blockAlign = safeChannelCount * bytesPerSample
        let byteRate = safeSampleRate * blockAlign
        let dataSize = samples.count * bytesPerSample
        let chunkSize = 36 + dataSize

        var data = Data()
        data.reserveCapacity(44 + dataSize)

        // RIFF 头
        data.append(contentsOf: [0x52, 0x49, 0x46, 0x46])
        appendLittleEndian(UInt32(chunkSize), to: &data)
        data.append(contentsOf: [0x57, 0x41, 0x56, 0x45])

        // fmt 子块
        data.append(contentsOf: [0x66, 0x6D, 0x74, 0x20])
        appendLittleEndian(UInt32(16), to: &data)
        appendLittleEndian(UInt16(1), to: &data)
        appendLittleEndian(UInt16(safeChannelCount), to: &data)
        appendLittleEndian(UInt32(safeSampleRate), to: &data)
        appendLittleEndian(UInt32(byteRate), to: &data)
        appendLittleEndian(UInt16(blockAlign), to: &data)
        appendLittleEndian(UInt16(bytesPerSample * 8), to: &data)

        // data 子块
        data.append(contentsOf: [0x64, 0x61, 0x74, 0x61])
        appendLittleEndian(UInt32(dataSize), to: &data)

        for sample in samples {
            // NaN 会绕过 min/max 比较并导致 Int16(scaled) 运行时崩溃；非有限值安全映射为 0 或饱和端值。
            let limited: Float
            if sample.isNaN {
                limited = 0.0
            } else {
                limited = min(max(sample, -1.0), 1.0)
            }
            let scaled = limited * Float(Int16.max)
            let pcmSample = roundSamples ? Int16(scaled.rounded()) : Int16(scaled)
            appendLittleEndian(pcmSample, to: &data)
        }

        return data
    }

    private static func appendLittleEndian<T: FixedWidthInteger>(_ value: T, to data: inout Data) {
        var littleEndian = value.littleEndian
        withUnsafeBytes(of: &littleEndian) { bytes in
            data.append(contentsOf: bytes)
        }
    }
}
