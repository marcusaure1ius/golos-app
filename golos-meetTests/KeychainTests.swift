import Testing
import Foundation
import Security
@testable import golos_meet

/// The standalone runner deliberately has a new HOME without a login keychain.
/// Create one only there. Never switch a user's default or open personal items.
@MainActor func withTestKeychain(_ run: () throws -> Void) throws {
    try #require(AppRuntime.isTestHost && Keychain.service.hasPrefix("golos-meet.tests."))
    let env = ProcessInfo.processInfo.environment
    guard let root = env["GOLOS_TEST_HOME"] else { return try run() }
    let home = URL(fileURLWithPath: root, isDirectory: true).resolvingSymlinksInPath()
    try #require(env["CFFIXED_USER_HOME"] == root && env["HOME"] == root)
    try #require(home.lastPathComponent.hasPrefix("host-home."))
    try #require(home == FileManager.default.homeDirectoryForCurrentUser.resolvingSymlinksInPath())
    var current: SecKeychain?
    try #require(SecKeychainCopyDefault(&current) == errSecNoDefaultKeychain)
    let directory = home.appendingPathComponent("Library/Keychains", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                            attributes: [.posixPermissions: 0o700])
    try #require(directory == directory.resolvingSymlinksInPath())
    let path = directory.appendingPathComponent("login.keychain").path
    var created: SecKeychain?
    let password = Array(UUID().uuidString.utf8)
    let status = password.withUnsafeBytes {
        SecKeychainCreate(path, UInt32($0.count), $0.baseAddress, false, nil, &created)
    }
    try #require(status == errSecSuccess)
    let fixture = try #require(created)
    defer { #expect(SecKeychainDelete(fixture) == errSecSuccess) }
    try #require(SecKeychainCopyDefault(&current) == errSecSuccess)
    try #require(CFEqual(fixture, current))
    try run()
}

@MainActor @Suite struct KeychainTests {
    @Test func setGetDeleteRoundTrip() throws {
        try withTestKeychain { roundTrip() }
    }

    private func roundTrip() {
        let acct = "test-\(UUID().uuidString)"
        defer { Keychain.delete(account: acct) }
        #expect(Keychain.get(account: acct) == nil)
        Keychain.set("sk-or-v1-secret", account: acct)
        #expect(Keychain.get(account: acct) == "sk-or-v1-secret")
        Keychain.set("updated", account: acct)            // перезапись
        #expect(Keychain.get(account: acct) == "updated")
        Keychain.set(nil, account: acct)                  // nil == удалить
        #expect(Keychain.get(account: acct) == nil)
    }
}
