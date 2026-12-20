@testable import Coder_Desktop
import Testing

struct AppDisplayVersionTests {
    @Test
    func displaysForkReleaseLabelInsteadOfNumericMarketingVersion() {
        #expect(AppDisplayVersion.label(
            info: ["ForkReleaseVersion": "0.8.6-rev.1", "CFBundleShortVersionString": "0.8.6"],
            fallback: "0.8.6"
        ) == "0.8.6-rev.1")
    }

    @Test
    func usesTheSuppliedVersionForAnUpstreamBuild() {
        #expect(AppDisplayVersion.label(info: [:], fallback: "0.8.6") == "0.8.6")
    }
}
