import SwiftUI

extension EnvironmentValues {
    @Entry var cardDensityOverride: DensitySetting? = nil
}

/// The live cards follow Settings. An off-screen render can fix its density for the entire tree
/// without notifying the popover or mutating the user's preference.
@propertyWrapper
struct CardDensity: DynamicProperty {
    @Environment(\.cardDensityOverride) private var override
    @AppStorage(DensitySetting.key) private var saved = DensitySetting.regular

    var wrappedValue: DensitySetting { override ?? saved }
}
