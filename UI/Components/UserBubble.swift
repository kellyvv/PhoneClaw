import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

// MARK: - 用户消息气泡

struct UserBubble: View, Equatable {
    let text: String
    let images: [UIImage]
    let audios: [ChatAudioAttachment]

    static func == (lhs: UserBubble, rhs: UserBubble) -> Bool {
        lhs.text == rhs.text
            && lhs.images.count == rhs.images.count
            && lhs.audios.map(\.id) == rhs.audios.map(\.id)
    }

    var body: some View {
        HStack {
            Spacer(minLength: Theme.bubbleMinSpacer)
            VStack(alignment: .trailing, spacing: 8) {
                ForEach(audios) { audio in
                    AudioAttachmentBubble(attachment: audio)
                }
                ForEach(Array(images.enumerated()), id: \.offset) { _, image in
                    Image(uiImage: image)
                        .resizable()
                        .scaledToFill()
                        .frame(width: 180, height: 180)
                        .clipShape(RoundedRectangle(cornerRadius: 18))
                }
                if !text.isEmpty {
                    Text(text)
                        .font(.system(size: 15, weight: .regular, design: .rounded))
                        .foregroundStyle(Theme.userText)
                        .lineSpacing(4)
                        .multilineTextAlignment(.leading)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 9)
                        .background(
                            Theme.userBubble,
                            in: RoundedRectangle(cornerRadius: 15, style: .continuous)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 15, style: .continuous)
                                .strokeBorder(Theme.userBubbleStroke, lineWidth: 1)
                        )
                }
            }
        }
    }
}
