import SwiftUI

/// Lightweight confirmation banner. Appears under the navigation bar for two
/// seconds; deliberately non-interactive so it never blocks a tap.
struct ToastView: View {
    let message: String

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "checkmark.circle.fill")
                .foregroundStyle(.white.opacity(0.92))
            Text(message)
                .font(.subheadline.weight(.medium))
                .foregroundStyle(.white)
                .lineLimit(2)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(.black.opacity(0.8), in: Capsule())
        .shadow(color: .black.opacity(0.18), radius: 8, y: 3)
        .accessibilityAddTraits(.isStaticText)
    }
}
