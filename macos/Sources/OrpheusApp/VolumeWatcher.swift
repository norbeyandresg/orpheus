import AppKit
import Foundation

@MainActor
final class VolumeWatcher {
    nonisolated(unsafe) private var tokens: [NSObjectProtocol] = []

    init(onChange: @escaping @MainActor () -> Void) {
        let nc = NSWorkspace.shared.notificationCenter
        for name in [
            NSWorkspace.didMountNotification,
            NSWorkspace.didUnmountNotification,
            NSWorkspace.didRenameVolumeNotification,
        ] {
            let token = nc.addObserver(forName: name, object: nil, queue: .main) { _ in
                Task { @MainActor in
                    onChange()
                }
            }
            tokens.append(token)
        }
    }

    deinit {
        let nc = NSWorkspace.shared.notificationCenter
        for token in tokens {
            nc.removeObserver(token)
        }
    }
}
