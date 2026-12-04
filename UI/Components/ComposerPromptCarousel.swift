import SwiftUI

// MARK: - 输入框提示语轮播组件

struct ComposerPromptCarousel: View {
    let prompts: [String]
    @State private var index = 0

    private var promptIdentity: String {
        prompts.joined(separator: "\u{1F}")
    }

    private var currentPrompt: String {
        guard !prompts.isEmpty else { return tr("问点什么…", "Ask anything...", "なんでも聞いてください…") }
        return prompts[index % prompts.count]
    }

    var body: some View {
        ZStack(alignment: .leading) {
            Text(currentPrompt)
                .id("\(promptIdentity)-\(index)")
                .font(.system(size: UIScale.pillPlaceholderTextSize, weight: .regular, design: .rounded))
                .foregroundStyle(Theme.textTertiary.opacity(0.52))
                .lineLimit(1)
                .truncationMode(.tail)
                .transition(
                    .asymmetric(
                        insertion: .move(edge: .bottom).combined(with: .opacity),
                        removal: .move(edge: .top).combined(with: .opacity)
                    )
                )
        }
        .frame(maxWidth: .infinity, minHeight: UIScale.chipDiameter, alignment: .leading)
        .clipped()
        .task(id: promptIdentity) {
            await MainActor.run { index = 0 }
            guard prompts.count > 1 else { return }

            while !Task.isCancelled {
                do {
                    try await Task.sleep(nanoseconds: 2_700_000_000)
                } catch {
                    return
                }

                await MainActor.run {
                    withAnimation(.easeInOut(duration: 0.38)) {
                        index = (index + 1) % prompts.count
                    }
                }
            }
        }
    }
}
