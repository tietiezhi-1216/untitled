import Foundation
import Testing
@testable import UntitledFeatureCapture

@Suite(.serialized) @MainActor
struct CaptureDisplayLayoutTests {
    @Test func spanningSelectionRequiresSharedSpacesAcrossDisplays() {
        let name = "CaptureDisplayLayoutTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }

        defaults.removeObject(forKey: "spans-displays")
        #expect(!CaptureDisplayLayout.canSpanDisplays(defaults: defaults))

        defaults.set(true, forKey: "spans-displays")
        #expect(CaptureDisplayLayout.canSpanDisplays(defaults: defaults))

        defaults.set(false, forKey: "spans-displays")
        #expect(!CaptureDisplayLayout.canSpanDisplays(defaults: defaults))
    }
}
