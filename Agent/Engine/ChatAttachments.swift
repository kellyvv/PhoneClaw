import CoreImage
import Foundation
#if canImport(UIKit)
import UIKit
#endif

struct ChatImageAttachment: Identifiable, Codable {
    let id: UUID
    let data: Data
    private static let storageMaxDimension: CGFloat = 1_024
    private static let compressionQuality: CGFloat = 0.78

    init(id: UUID = UUID(), data: Data) {
        self.id = id
        self.data = data
    }

    // 签名用 PlatformImage (iOS = UIImage, macOS CLI = CIImage).
    // 保证 AgentEngine.processInput 里 images.compactMap(ChatImageAttachment.init(image:))
    // 在两个平台都能编译; macOS 下实际走 CLI 占位分支 (不测图像场景).
    init?(image: PlatformImage) {
        #if canImport(UIKit)
        let prepared = Self.preparedImage(image, maxDimension: Self.storageMaxDimension)
        if let jpeg = prepared.jpegData(compressionQuality: Self.compressionQuality) {
            self.id = UUID()
            self.data = jpeg
        } else if let png = prepared.pngData() {
            self.id = UUID()
            self.data = png
        } else {
            return nil
        }
        #else
        // macOS CLI: harness 不测图像输入, 不应走到这里
        return nil
        #endif
    }

    #if canImport(UIKit)
    static func preparedImage(_ image: UIImage, maxDimension: CGFloat = storageMaxDimension) -> UIImage {
        let originalSize = image.size
        let longestSide = max(originalSize.width, originalSize.height)
        guard longestSide > maxDimension, longestSide > 0 else {
            return image
        }

        let scale = maxDimension / longestSide
        let targetSize = CGSize(
            width: max(1, floor(originalSize.width * scale)),
            height: max(1, floor(originalSize.height * scale))
        )

        let format = UIGraphicsImageRendererFormat.default()
        format.opaque = false
        format.scale = 1
        let renderer = UIGraphicsImageRenderer(size: targetSize, format: format)
        return renderer.image { _ in
            image.draw(in: CGRect(origin: .zero, size: targetSize))
        }
    }

    var uiImage: UIImage? {
        UIImage(data: data)
    }
    #endif

    var ciImage: CIImage? {
        if let image = CIImage(
            data: data,
            options: [.applyOrientationProperty: true]
        ) {
            return image
        }
        #if canImport(UIKit)
        guard let uiImage else { return nil }
        if let ciImage = uiImage.ciImage {
            return ciImage
        }
        if let cgImage = uiImage.cgImage {
            return CIImage(cgImage: cgImage)
        }
        return CIImage(image: uiImage)
        #else
        // macOS CLI: CIImage(data:) 已失败, 没有 UIKit fallback
        return nil
        #endif
    }
}

struct ChatAudioAttachment: Identifiable, Codable {
    let id: UUID
    let wavData: Data
    let duration: TimeInterval
    let sampleRate: Double
    let waveform: [Float]

    init(
        id: UUID = UUID(),
        wavData: Data,
        duration: TimeInterval,
        sampleRate: Double,
        waveform: [Float]
    ) {
        self.id = id
        self.wavData = wavData
        self.duration = duration
        self.sampleRate = sampleRate
        self.waveform = waveform
    }

    init?(snapshot: AudioCaptureSnapshot) {
        guard snapshot.sampleRate > 0,
              (!snapshot.pcm.isEmpty || snapshot.rawFileData != nil) else { return nil }
        self.id = UUID()
        if let rawData = snapshot.rawFileData {
            // rawFileData 模式：录音文件的原始 WAV 字节
            self.wavData = rawData
            self.waveform = Array(repeating: Float(0.5), count: 36)  // 占位波形
        } else {
            self.wavData = WAVEncoder.encodePCM16(
                samples: snapshot.pcm,
                sampleRate: max(Int(snapshot.sampleRate.rounded()), 1),
                channelCount: 1,
                roundSamples: true
            )
            self.waveform = Self.makeWaveform(from: snapshot.pcm)
        }
        self.duration = snapshot.duration
        self.sampleRate = snapshot.sampleRate
    }

    var formattedDuration: String {
        let totalSeconds = Int(duration.rounded())
        if totalSeconds >= 60 {
            return "\(totalSeconds / 60)′\(String(format: "%02d", totalSeconds % 60))″"
        }
        return "\(totalSeconds)″"
    }

    private static func makeWaveform(from pcm: [Float], bucketCount: Int = 36) -> [Float] {
        guard !pcm.isEmpty else { return Array(repeating: 0.12, count: bucketCount) }
        let samplesPerBucket = max(pcm.count / bucketCount, 1)
        var levels: [Float] = []
        levels.reserveCapacity(bucketCount)

        var index = 0
        while index < pcm.count {
            let end = min(index + samplesPerBucket, pcm.count)
            let slice = pcm[index..<end]
            let peak = slice.reduce(Float.zero) { current, sample in
                max(current, abs(sample))
            }
            levels.append(peak)
            index = end
        }

        if levels.count < bucketCount, let last = levels.last {
            levels.append(contentsOf: Array(repeating: last, count: bucketCount - levels.count))
        }
        if levels.count > bucketCount {
            levels = Array(levels.prefix(bucketCount))
        }

        let maxLevel = max(levels.max() ?? 0, 0.001)
        return levels.map { max($0 / maxLevel, 0.08) }
    }
}
