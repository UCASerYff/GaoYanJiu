import AppKit
import SwiftUI

private struct ClosePortalWindowKey: EnvironmentKey {
    static let defaultValue: () -> Void = {}
}
extension EnvironmentValues {
    var closePortalWindow: () -> Void {
        get { self[ClosePortalWindowKey.self] }
        set { self[ClosePortalWindowKey.self] = newValue }
    }
}

@MainActor
final class PortalImportWindow: NSObject, NSWindowDelegate {
    static let shared = PortalImportWindow()
    private var controller: NSWindowController?
    private weak var activeStore: PaperStore?
    private var activePublisher: PublisherDefinition?
    private var activePortalID: String?
    private var lifetime: PortalImportLifetime?

    func show(publisher: PublisherDefinition?, portalID: String?, store: PaperStore, settings: AppSettings) {
        if let portalID, !store.portals.contains(where: { $0.id == portalID }) { return }
        if let window = controller?.window {
            let sameSelection = activePortalID == portalID && (portalID != nil || activePublisher == publisher)
            if activeStore !== store || !sameSelection {
                setContent(on: window, publisher: publisher, portalID: portalID, store: store, settings: settings)
            }
            if window.isMiniaturized { window.deminiaturize(nil) }
            window.makeKeyAndOrderFront(nil)
            return
        }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1280, height: 850),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable],
                              backing: .buffered, defer: false)
        window.title = AppLocalization.text("论文自动导入")
        window.minSize = NSSize(width: 920, height: 700)
        window.collectionBehavior.insert(.fullScreenPrimary)
        window.isReleasedWhenClosed = false
        window.delegate = self
        setContent(on: window, publisher: publisher, portalID: portalID, store: store, settings: settings)
        window.center()
        window.setFrameAutosaveName("PortalImportWindow")
        controller = NSWindowController(window: window)
        controller?.showWindow(nil)
    }

    private func setContent(on window: NSWindow, publisher: PublisherDefinition?, portalID: String?,
                            store: PaperStore, settings: AppSettings) {
        lifetime?.invalidate()
        let lifetime = PortalImportLifetime()
        self.lifetime = lifetime
        activeStore = store
        activePublisher = publisher
        activePortalID = portalID
        lifetime.onBrowserDetached = { [weak self, weak lifetime] in
            guard let self, let lifetime, self.lifetime === lifetime else { return }
            self.activePortalID = nil
        }
        let content = ImportSheetView(initialPublisher: publisher, portalID: portalID, lifetime: lifetime) { [weak self, weak lifetime] publisher in
            guard let self, let lifetime, self.lifetime === lifetime else { return }
            self.activePublisher = publisher
            self.activePortalID = nil
        }
            .environmentObject(store)
            .environmentObject(settings)
            .environment(\.locale, settings.language.locale)
            .environment(\.closePortalWindow, { [weak window] in window?.performClose(nil) })
        window.contentView = NSHostingView(rootView: content)
    }

    func close(portalID: String, store: PaperStore) {
        guard activeStore === store, activePortalID == portalID else { return }
        controller?.window?.close()
    }

    func windowWillClose(_ notification: Notification) {
        lifetime?.invalidate()
        lifetime = nil
        activeStore = nil
        activePublisher = nil
        activePortalID = nil
        controller = nil
    }
}
