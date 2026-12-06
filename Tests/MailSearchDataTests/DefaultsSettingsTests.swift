import Foundation
import MailSearchData
import MailSearchDomain
import Testing

@MainActor
@Test
func `removing the last saved setting releases only the accounts preference`() throws {
    let suite = "MailSearchTests.\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    defaults.set("fixture", forKey: "unrelated")
    let settings = DefaultsSettings(defaults: defaults)
    settings.accounts["retired"] = AccountSettings(enabled: false)
    #expect(DefaultsSettings(defaults: defaults).accounts["retired"]?.enabled == false)
    settings.accounts = [:]
    #expect(defaults.object(forKey: "accounts") == nil)
    #expect(defaults.string(forKey: "unrelated") == "fixture")
}
