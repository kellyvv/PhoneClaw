import CoreImage
import Foundation
import PhoneClawCore
#if canImport(UIKit)
import UIKit
#endif

typealias ChatImageAttachment = PhoneClawCore.ChatImageAttachment
typealias ChatAudioAttachment = PhoneClawCore.ChatAudioAttachment

extension ChatImageAttachment {
    private static let storageMaxDimension: CGFloat = 1_024
    private static let compressionQuality: CGFloat = 0.78

    // 签名用 PlatformImage (iOS = UIImage, macOS CLI = CIImage).
    init?(image: PlatformImage) {
        #if canImport(UIKit)
        let prepared = Self.preparedImage(image, maxDimension: Self.storageMaxDimension)
        if let jpeg = prepared.jpegData(compressionQuality: Self.compressionQuality) {
            self.init(id: UUID(), data: jpeg)
        } else if let png = prepared.pngData() {
            self.init(id: UUID(), data: png)
        } else {
            return nil
        }
        #else
        return nil
        #endif
    }

    #if canImport(UIKit)
    static func preparedImage(_ image: UIImage, maxDimension: CGFloat = storageMaxDimension) -> UIImage {
        let originalSize = image.size
        let longestSide = max(originalSize.width, originalSize.height)
        guard maxDimension.isFinite, maxDimension > 0, longestSide > maxDimension, longestSide > 0 else {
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
        return nil
        #endif
    }
}

extension ChatAudioAttachment {
    init?(snapshot: AudioCaptureSnapshot) {
        guard snapshot.sampleRate.isFinite,
              snapshot.sampleRate > 0,
              snapshot.sampleRate <= Double(Int32.max),
              (!snapshot.pcm.isEmpty || (snapshot.rawFileData?.isEmpty == false)) else { return nil }
        let wavBytes: Data
        let waveformValues: [Float]
        if let rawData = snapshot.rawFileData, !rawData.isEmpty {
            wavBytes = rawData
            waveformValues = Array(repeating: Float(0.5), count: 36)
        } else {
            wavBytes = WAVEncoder.encodePCM16(
                samples: snapshot.pcm,
                sampleRate: max(Int(snapshot.sampleRate.rounded()), 1),
                channelCount: 1,
                roundSamples: true
            )
            waveformValues = Self.makeWaveform(from: snapshot.pcm)
        }
        self.init(
            id: UUID(),
            wavData: wavBytes,
            duration: snapshot.duration,
            sampleRate: snapshot.sampleRate,
            waveform: waveformValues
        )
    }

    var formattedDuration: String {
        let safeDuration = duration.isFinite ? min(max(0, duration), Double(Int.max / 2)) : 0
        let totalSeconds = Int(safeDuration.rounded())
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
                sample.isFinite ? max(current, abs(sample)) : current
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
