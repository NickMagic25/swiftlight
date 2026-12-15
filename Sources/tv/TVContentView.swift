#if os(tvOS)
import SwiftUI

/// Compile-foundation placeholder for the Apple TV destination.
///
/// The tvOS build compiles and links the same shared app module and libraries as the
/// Mac, iPhone and iPad builds. Host discovery, pairing, streaming, focus navigation
/// and remote/controller-first input belong to a later phase and are deliberately not
/// presented here. Keep this view free of feature behavior until that phase is designed.
struct TVContentView: View {
    var body: some View {
        VStack(spacing: 24) {
            Text("Swiftlight")
                .font(.title)
            Text("Streaming is not available on Apple TV in this build.")
                .font(.headline)
                .foregroundStyle(.secondary)
        }
        .padding(80)
        .accessibilityElement(children: .combine)
    }
}
#endif
