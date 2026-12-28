import AppKit

extension NSMenu {
    @MainActor func withdrawNotificationContent() {
        cancelTrackingWithoutAnimation()
        // AppKit finishes tracking after the current callback. Withdraw the
        // item tree now, including any submenu that is already being tracked.
        removeItemsRecursively()
    }

    @MainActor private func removeItemsRecursively() {
        for item in items {
            item.submenu?.removeItemsRecursively()
        }
        removeAllItems()
    }
}
