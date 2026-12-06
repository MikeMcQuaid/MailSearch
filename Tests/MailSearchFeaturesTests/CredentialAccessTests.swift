import MailSearchDomain
@testable import MailSearchFeatures
import Testing

@MainActor
@Test
func `verification is bounded and forwards cancellation`() async {
    let client = Client(held: true)
    let credentials = Credentials()
    let settings = Settings()
    let model = SearchModel(
        source: Accounts([]),
        client: client,
        credentials: credentials,
        settings: settings,
        flagger: Flagger(),
        previewer: Previewer(),
    )
    let task = Task {
        try await model.configure(account("a"), connection: testConnection, password: "fixture")
    }
    await client.waitFor("verification")
    await #expect(throws: SearchFailure.verificationInProgress) {
        try await model.configure(account("b"), connection: testConnection, password: "fixture")
    }
    task.cancel()
    await client.release("verification")
    await #expect(throws: CancellationError.self) { try await task.value }
    #expect(await client.verifiedConnection == nil)
    #expect(await credentials.values.isEmpty)
    #expect(settings.accounts.isEmpty)
}

@MainActor
@Test
func `saving never reads passwords back and refreshing only checks metadata`() async throws {
    let credentials = Credentials()
    let model = SearchModel(
        source: Accounts([account("a")]),
        client: Client(),
        credentials: credentials,
        settings: Settings(),
        flagger: Flagger(),
        previewer: Previewer(),
    )
    try await model.configure(account("a"), connection: testConnection, password: "fixture-secret")
    #expect(await credentials.passwordReads == 0)
    await model.refresh()
    await model.refresh()
    #expect(model.credentialAccounts == ["a"])
    #expect(await credentials.passwordReads == 0)
    #expect(model.error == nil)
}

@MainActor
@Test
func `iCloud login trims pasted whitespace and preserves app password hyphens`() async throws {
    let credentials = Credentials()
    let model = SearchModel(
        source: Accounts([]),
        client: Client(),
        credentials: credentials,
        settings: Settings(),
        flagger: Flagger(),
        previewer: Previewer(),
    )
    let connection = ConnectionSettings(host: "imap.mail.me.com", port: 993, username: "primary@me.com", security: .tls)
    var pasted = connection
    pasted.username = " primary@me.com "
    try await model.configure(account("cloud"), connection: pasted, password: " abcd-efgh-ijkl-mnop\n")
    #expect(model.connection(for: account("cloud")) == connection)
    #expect(await credentials.password(for: connection.credentialKey(accountID: "cloud")) == "abcd-efgh-ijkl-mnop")
}

@MainActor
@Test
func `search diagnostics retain the login actually used after editing settings`() async throws {
    let credentials = Credentials()
    let model = SearchModel(
        source: Accounts([account("a")]),
        client: Client(),
        credentials: credentials,
        settings: Settings(),
        flagger: Flagger(),
        previewer: Previewer(),
    )
    await model.refresh()
    try await model.configure(account("a"), connection: testConnection, password: "original")
    model.queryText = "fixture"
    model.submit()
    await model.waitForSearch()
    var corrected = testConnection
    corrected.username = "primary@me.com"
    try await model.configure(account("a"), connection: corrected, password: "fixture")
    #expect(model.connection(for: account("a")) == corrected)
    #expect(model.statuses["a"]?.connection == testConnection)
    #expect(await credentials.password(for: testConnection.credentialKey(accountID: "a")) == "original")
    model.submit()
    await model.waitForSearch()
    #expect(model.statuses["a"]?.connection == corrected)
    await model.refresh()
    #expect(await credentials.values == [corrected.credentialKey(accountID: "a"): "fixture"])
}

@MainActor
@Test
func `save verifies before changing credentials or settings`() async throws {
    let client = Client()
    let credentials = Credentials()
    let settings = Settings()
    let model = SearchModel(
        source: Accounts([]),
        client: client,
        credentials: credentials,
        settings: settings,
        flagger: Flagger(),
        previewer: Previewer(),
    )
    await #expect(throws: SearchFailure.authentication) {
        try await model.configure(account("draft"), connection: testConnection, password: "rejected")
    }
    #expect(await credentials.values.isEmpty)
    #expect(settings.accounts.isEmpty && model.settings.isEmpty)
    try await model.configure(account("draft"), connection: testConnection, password: "accepted")
    #expect(await client.verifiedPassword == "accepted")
    #expect(await credentials.password(for: testConnection.credentialKey(accountID: "draft")) == "accepted")
    var changed = testConnection
    changed.username = "incorrect"
    await #expect(throws: SearchFailure.authentication) {
        try await model.configure(account("draft"), connection: changed, password: "rejected")
    }
    #expect(model.connection(for: account("draft")) == testConnection)
    #expect(await credentials.password(for: testConnection.credentialKey(accountID: "draft")) == "accepted")
    #expect(try await credentials.contains(changed.credentialKey(accountID: "draft")) == false)
}

@MainActor
@Test
func `refresh removes retired accounts and preserves disabled accounts`() async throws {
    let credentials = Credentials()
    let settings = Settings()
    let source = Accounts([account("retired"), account("kept")])
    let model = SearchModel(
        source: source,
        client: Client(),
        credentials: credentials,
        settings: settings,
        flagger: Flagger(),
        previewer: Previewer(),
    )
    await model.refresh()
    for entry in model.accounts {
        try await model.configure(entry, connection: testConnection, password: "fixture")
    }
    model.setEnabled(false, account: account("kept"))
    model.showFlagged()
    await model.waitForSearch()
    try model.togglePreview(#require(model.results.rows.first?.id))
    await model.waitForPreview()
    await source.replace(with: [account("kept"), account("kept")])
    await model.refresh()
    #expect(model.error == SearchFailure.automation.rawValue)
    #expect(settings.accounts.count == 2 && model.results.rows.count == 1)
    #expect(await credentials.values.count == 2)
    await source.replace(with: [account("kept")])
    await model.refresh()
    #expect(settings.accounts.keys.sorted() == ["kept"])
    #expect(model.settings["kept"]?.enabled == false)
    #expect(await credentials.values.keys.sorted() == [testConnection.credentialKey(accountID: "kept")])
    #expect(model.results.rows.isEmpty && model.statuses.isEmpty)
    #expect(model.selection == nil && model.preview == nil)
    #expect(await credentials.passwordReads == 0)
    await source.replace(with: [])
    await model.refresh()
    #expect(settings.accounts.isEmpty)
    #expect(await credentials.values.isEmpty)
}

@MainActor
@Test
func `connection edits discard obsolete credentials`() async throws {
    let credentials = Credentials()
    let entry = account("edited")
    let model = SearchModel(
        source: Accounts([entry]),
        client: Client(),
        credentials: credentials,
        settings: Settings(),
        flagger: Flagger(),
        previewer: Previewer(),
    )
    await model.refresh()
    try await model.configure(entry, connection: testConnection, password: "fixture")
    var corrected = testConnection
    corrected.username = "corrected"
    try await model.configure(entry, connection: corrected, password: "")
    #expect(await credentials.values == [corrected.credentialKey(accountID: entry.id): "fixture"])
}

@MainActor
@Test(arguments: [false, true])
func `refresh retains a removed account password until its flag change finishes`(fails: Bool) async throws {
    let entry = account("retired")
    let source = Accounts([entry])
    let credentials = Credentials()
    let flagger = Flagger(failure: fails ? .flagUnconfirmed : nil, held: true)
    let model = SearchModel(
        source: source,
        client: Client(),
        credentials: credentials,
        settings: Settings(),
        flagger: flagger,
        previewer: Previewer(),
    )
    let key = testConnection.credentialKey(accountID: entry.id)
    await credentials.save(password: "fixture", for: key)
    await model.refresh()
    model.showFlagged()
    await model.waitForSearch()
    let id = try #require(model.results.rows.first?.id)
    let task = Task {
        await model.toggleFlag(id)
    }
    await flagger.wait()
    await source.replace(with: [])
    await model.refresh()
    #expect(model.accounts.isEmpty && model.results.rows.isEmpty)
    #expect(await credentials.password(for: key) == "fixture")
    await flagger.resume()
    await task.value
    await model.refresh()
    #expect(await credentials.storedKeys().isEmpty)
}
