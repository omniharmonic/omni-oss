import OmniCore
import SwiftUI

/// Covers every scene, including the Mac Settings window. The underlying content and
/// its accessibility tree are unavailable until the local device owner authenticates.
///
/// Face ID / Touch ID starts by itself when a locked scene becomes active (a cold launch, or
/// back from the background), once per arming (`AppLock.unlockAutomatically`): a cancelled or
/// failed prompt leaves the Unlock button, and is not shown again until it is tapped or the app
/// leaves and returns.
public struct PrivacyLockCover: ViewModifier {
    @Environment(\.scenePhase) private var phase
    public init() {}

    public func body(content: Content) -> some View {
        content
            .disabled(PrivacyLock.shared.locked)
            .accessibilityHidden(PrivacyLock.shared.locked)
            .overlay {
                if PrivacyLock.shared.locked {
                    StatusScreen(symbol: "lock", title: "Omni is locked", message: PrivacyLock.shared.message) {
                        Button("Unlock") {
                            Task { await Self.unlock(automatically: false) }
                        }
                        .disabled(PrivacyLock.shared.busy)
                        .prominentButton()
                        .keyboardShortcut(.defaultAction)
                    }
                    .background(.background)
                }
            }
            .overlay {
                if PrivacyLock.shared.enabled && phase != .active {
                    Color.clear.background(.background).accessibilityHidden(true)
                }
            }
            .onAppear {
                if phase == .active { Task { await Self.unlock(automatically: true) } }
            }
            .onChange(of: phase) { _, phase in
                #if os(macOS)
                if phase != .active && !PrivacyLock.shared.busy { PrivacyLock.shared.lock() }
                #else
                if phase == .background { PrivacyLock.shared.lock() }
                #endif
                if phase == .active { Task { await Self.unlock(automatically: true) } }
            }
    }

    @MainActor private static func unlock(automatically: Bool) async {
        let lock = PrivacyLock.shared
        guard lock.locked else { return }
        if automatically { await lock.unlockAutomatically() } else { await lock.unlock() }
        if !lock.locked { NativeNotifications.shared.deliverPending() }
    }
}
