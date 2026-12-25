import Foundation
import Testing
@testable import WeakupCore

@Suite("Closed-Lid Localization Tests")
@MainActor
struct ClosedLidLocalizationTests {
    private let detailKeys = [
        "closed_lid_detail_missing_sleep_setting",
        "closed_lid_detail_sleep_not_confirmed",
        "closed_lid_detail_sleep_still_disabled",
        "closed_lid_detail_rule_not_verified",
        "closed_lid_detail_rule_not_removed",
        "closed_lid_detail_no_pending_request",
        "closed_lid_detail_marker_not_removed",
        "closed_lid_detail_marker_not_created",
        "closed_lid_detail_lock_unavailable",
        "closed_lid_detail_helper_rejected",
        "closed_lid_detail_launch_failed",
        "closed_lid_detail_exit_status"
    ]

    @Test("Every app-authored closed-lid failure has eight localized resources")
    func everyDetailHasTranslations() throws {
        let english = try strings(for: .english)
        #expect(Set(english.keys).isSuperset(of: detailKeys))
        let exitStatus = String(format: try #require(english["closed_lid_detail_exit_status"]), 42)
        #expect(exitStatus.contains("42"))
        let launchFailure = String(
            format: try #require(english["closed_lid_detail_launch_failed"]),
            "permission denied"
        )
        #expect(launchFailure.contains("permission denied"))

        for language in AppLanguage.allCases {
            let localized = try strings(for: language)
            for key in detailKeys {
                #expect(!(localized[key] ?? "").isEmpty, "Missing \(key) for \(language.rawValue)")
            }
        }
    }

    private func strings(for language: AppLanguage) throws -> [String: String] {
        let repository = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let url = repository.appendingPathComponent(
            "Sources/Weakup/\(language.rawValue).lproj/Localizable.strings"
        )
        let data = try Data(contentsOf: url)
        let propertyList = try PropertyListSerialization.propertyList(from: data, options: [], format: nil)
        return try #require(propertyList as? [String: String])
    }

    @Test("Failure detail accessor has text for every reason and preserves external diagnostics")
    func detailAccessorHandlesEveryReason() {
        let reasons: [ClosedLidFailureDetail] = [
            .missingSleepSetting, .sleepSettingNotConfirmed, .sleepSettingStillDisabled,
            .ruleNotVerified, .ruleNotRemoved, .operationNoLongerPending,
            .recoveryMarkerNotRemoved, .recoveryMarkerNotCreated("disk full"),
            .lockUnavailable, .helperRejectedRequest,
            .commandOutput("raw output"), .launchFailed("raw launch error"), .exitStatus(42)
        ]
        for reason in reasons {
            let text = L10n.shared.closedLidFailureDetail(reason)
            #expect(!text.isEmpty)
            #expect(!text.contains("closed_lid_detail"))
        }
        #expect(L10n.shared.closedLidFailureDetail(.commandOutput("pmset: raw diagnostic"))
            == "pmset: raw diagnostic")
    }
}
