import SwiftUI

struct ProviderProblemRow: View {
    let providerName: String
    let message: String
    let isRefreshing: Bool
    let review: () -> Void
    let retry: () -> Void
    let pause: () -> Void
    var localize: (String.LocalizationValue) -> String = L

    @State private var confirmingPause = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label {
                Text(message)
                    .fixedSize(horizontal: false, vertical: true)
            } icon: {
                Image(systemName: "exclamationmark.triangle")
                    .accessibilityHidden(true)
            }
            .font(.caption)
            .foregroundStyle(.orange)

            ViewThatFits(in: .horizontal) {
                HStack(spacing: 6) { buttons }
                VStack(alignment: .leading, spacing: 6) { buttons }
            }
            .controlSize(.small)
            .buttonStyle(.bordered)
        }
        .confirmationDialog(
            localize("Pause \(providerName)?"), isPresented: $confirmingPause, titleVisibility: .visible
        ) {
            Button(localize("Pause")) { pause() }
            Button(localize("Cancel"), role: .cancel) {}
        } message: {
            Text(localize("This turns the provider off. Resume it in Settings under Providers."))
        }
    }

    @ViewBuilder
    private var buttons: some View {
        Button(localize("Review"), action: review)
            .accessibilityLabel(reviewLabel)
            .fixedSize()
        Button(isRefreshing ? localize("Retrying…") : localize("Retry"), action: retry)
            .accessibilityLabel(retryLabel)
            .disabled(isRefreshing)
            .fixedSize()
        Button(localize("Pause")) { confirmingPause = true }
            .accessibilityLabel(pauseLabel)
            .fixedSize()
    }

    var reviewLabel: String { localize("Review \(providerName) settings") }
    var retryLabel: String {
        isRefreshing ? localize("Retrying \(providerName)…") : localize("Retry \(providerName)")
    }
    var pauseLabel: String { localize("Pause \(providerName)") }
}
