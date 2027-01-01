import Foundation

/// The app and CLI can describe a card without opening auth stores or creating usage scanners.
@MainActor
protocol CatalogProvider: ProviderRuntime {
    static func descriptors(for provider: Provider) -> [WidgetDescriptor]
}

extension CatalogProvider {
    var widgetDescriptors: [WidgetDescriptor] { Self.descriptors(for: provider) }
}

protocol SingleCardProvider: CatalogProvider {
    static var card: Provider { get }
}

extension SingleCardProvider {
    var provider: Provider { Self.card }
}

/// The one-shot reader passes these to the same registry and refresh engine as the app.
/// Only a cache miss, a forced refresh or a credential probe needs the actual runtime.
@MainActor
final class ProviderRegistration: ProviderRuntime {
    let provider: Provider
    private let descriptors: @MainActor (Provider) -> [WidgetDescriptor]
    private let build: @MainActor (Provider) -> ProviderRuntime
    private var launchSnapshot: ProviderSnapshot?
    private(set) var loaded: ProviderRuntime?

    init<Runtime: CatalogProvider>(_ provider: Provider, build: @escaping @MainActor (Provider) -> Runtime) {
        self.provider = provider
        self.descriptors = { Runtime.descriptors(for: $0) }
        self.build = build
    }

    var widgetDescriptors: [WidgetDescriptor] { descriptors(provider) }

    var runtime: ProviderRuntime {
        if let loaded { return loaded }
        let instance = build(provider)
        precondition(instance.provider == provider)
        loaded = instance
        if let launchSnapshot {
            instance.adoptLaunchSnapshot(launchSnapshot)
            self.launchSnapshot = nil
        }
        return instance
    }

    func adoptLaunchSnapshot(_ snapshot: ProviderSnapshot) {
        if let loaded { loaded.adoptLaunchSnapshot(snapshot) }
        else { launchSnapshot = snapshot }
    }

    func refresh() async -> ProviderSnapshot { await runtime.refresh() }
    func hasLocalCredentials() async -> Bool { await runtime.hasLocalCredentials() }
}
