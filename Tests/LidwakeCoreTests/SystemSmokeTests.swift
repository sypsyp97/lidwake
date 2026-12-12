import Foundation
import LidwakeCore
import Testing

extension LidwakeTests {
    /// Spec §6. The IORegistry check needs the machine conditions in VERIFY_SCENARIOS.md.
    @Suite struct SystemSmokeTests {
        @Test func powerAssertionHoldThenDoubleReleaseDoesNotCrash() throws {
            let assertion = PowerAssertion(name: "lidwake-test")
            try assertion.hold()
            assertion.release()
            assertion.release()
        }
    }
}
