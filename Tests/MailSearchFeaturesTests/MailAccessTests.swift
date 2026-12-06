import MailSearchDomain
@testable import MailSearchFeatures
import Testing

// MARK: - FailedMail

private struct FailedMail: MailAccountSource {
    let failure: MailAutomationFailure

    func accounts() throws -> [MailAccount] {
        throw failure
    }
}

@MainActor
@Test(arguments: [-1_743, -1_712, -10_004, -600, -1_708])
func `discovery retains specific Mail errors`(code: Int) async {
    let mail = FailedMail(failure: MailAutomationFailure(code: code))
    let settings = Settings()
    let credentials = Credentials()
    let key = testConnection.credentialKey(accountID: "kept")
    settings.accounts["kept"] = AccountSettings(enabled: false, connection: testConnection)
    await credentials.save(password: "fixture", for: key)
    let discovery = SearchModel(
        source: mail,
        client: Client(),
        credentials: credentials,
        settings: settings,
        flagger: Flagger(),
        previewer: Previewer(),
    )
    await discovery.refresh()
    #expect(discovery.error == mail.failure.errorDescription)
    #expect(settings.accounts["kept"]?.enabled == false)
    #expect(await credentials.values == [key: "fixture"])
}
