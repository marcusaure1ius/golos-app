import Testing
import Foundation
import Security
@testable import golos_meet

/// Xcode and the standalone runner both provide an isolated HOME.
/// Never use a login keychain outside that home, even for a test-only service.
@MainActor func withTestKeychain(_ run: () throws -> Void) throws {
    try #require(AppRuntime.isTestHost && Keychain.service.hasPrefix("golos-meet.tests."))
    let env = ProcessInfo.processInfo.environment
    let root = try #require(env["GOLOS_TEST_HOME"], "Missing test host HOME. Check the shared TestAction.")
    try #require(root.hasPrefix("/") && !root.contains("$("))
    let target = URL(fileURLWithPath: root, isDirectory: true)
    try #require(env["CFFIXED_USER_HOME"] == root && env["HOME"] == root)
    try #require(target.lastPathComponent.hasPrefix("host-home."))
    // In Xcode the folder may not exist until the first test. Resolve
    // /tmp and the directory flag only after creating that private leaf.
    try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true,
                                            attributes: [.posixPermissions: 0o700])
    let values = try target.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
    try #require(values.isDirectory == true && values.isSymbolicLink == false)
    let home = target.resolvingSymlinksInPath()
    try #require(home.lastPathComponent == target.lastPathComponent)
    try #require(home.path == FileManager.default.homeDirectoryForCurrentUser.resolvingSymlinksInPath().path)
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
