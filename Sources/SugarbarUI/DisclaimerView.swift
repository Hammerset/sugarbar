import SwiftUI

public struct DisclaimerView: View {
    private let onAcknowledge: () -> Void

    public init(onAcknowledge: @escaping () -> Void) {
        self.onAcknowledge = onAcknowledge
    }

    #if os(macOS)
    private static let intro = "Sugarbar shows glucose readings from your LibreLinkUp follower account in the menu bar."
    #else
    private static let intro = "Sugarbar shows glucose readings from your LibreLinkUp follower account."
    #endif

    public var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 10) {
                Image(systemName: "drop.fill")
                    .font(.largeTitle)
                    .foregroundStyle(.red)
                Text("Welcome to Sugarbar")
                    .font(.title2.bold())
            }

            Text(Self.intro)

            Text("It is not a medical device and is for information only. Readings can be delayed, stale, or wrong, and a suggested dose is only a calculation from the settings you entered. Check every number and make your own treatment decisions — confirm glucose with your FreeStyle Libre 3 app or a fingerstick.")
                .foregroundStyle(.secondary)

            HStack {
                Spacer()
                Button("I Understand", action: onAcknowledge)
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(24)
        #if os(macOS)
        .frame(width: 420)
        #endif
    }
}
