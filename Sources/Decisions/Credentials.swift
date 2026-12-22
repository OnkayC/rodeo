import Darwin
import Foundation
import LocalAuthentication
import Security
import Synchronization

enum Credentials {
    // File-based Keychain interaction is process-wide. Explicit login and logout
    // must not inherit the temporary no-UI policy of a concurrent passive read.
    private static let keychainLock = Mutex(())

    static func isValidKey(_ key: String) -> Bool { key.utf8.allSatisfy { $0 < 128 } && key.wholeMatch(of: /(?:[A-Z][A-Z0-9]*(?:_[A-Z0-9]+)*_)?(?:TYPESAFE|GEMINI)_API_KEY/) != nil }

    static func resolve(_ key: String, environment: [String: String] = ProcessInfo.processInfo.environment) throws -> String? { try resolve(key, environment: environment, lookup: password) }

    static func resolve(_ key: String, environment: [String: String], lookup: (String) throws -> String?) throws -> String? {
        try validateKey(key)
        if let value = environment[key], !value.isEmpty { return try validatedSecret(value) }
        return try lookup(key).map(validatedSecret)
    }

    static func store(_ value: String, for key: String) throws {
        try validateKey(key)
        let data = Data(try validatedSecret(value).utf8)
        let query = item(key)
        var attributes = query
        attributes[kSecValueData as String] = data
        try keychainLock.withLock { _ in
            var status = SecItemAdd(attributes as CFDictionary, nil)
            if status == errSecDuplicateItem {
                let update = [kSecValueData as String: data]
                status = SecItemUpdate(query as CFDictionary, update as CFDictionary)
            }
            guard status == errSecSuccess else { throw keychainError(status) }
        }
    }

    static func remove(_ key: String) throws {
        try validateKey(key)
        let status = keychainLock.withLock { _ in SecItemDelete(item(key) as CFDictionary) }
        guard status == errSecSuccess || status == errSecItemNotFound else { throw keychainError(status) }
    }

    private static func validateKey(_ key: String) throws {
        guard isValidKey(key) else {
            throw DecisionError("invalid_arguments", "Invalid API key environment name", "Use TYPESAFE_API_KEY or GEMINI_API_KEY, optionally prefixed with a scope such as WORK_.")
        }
    }

    private static func item(_ key: String) -> [String: Any] { [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: "computer-decisions", kSecAttrAccount as String: key] }

    private static func password(_ key: String) throws -> String? {
        try password(
            key, getInteractionAllowed: { SecKeychainGetUserInteractionAllowed(&$0) }, setInteractionAllowed: SecKeychainSetUserInteractionAllowed,
            copyMatching: { SecItemCopyMatching($0 as CFDictionary, &$1) })
    }

    static func password(
        _ key: String, getInteractionAllowed: (inout DarwinBoolean) -> OSStatus, setInteractionAllowed: (Bool) -> OSStatus, copyMatching: ([String: Any], inout CFTypeRef?) -> OSStatus
    ) throws -> String? {
        let context = LAContext()
        context.interactionNotAllowed = true
        var query = item(key)
        query[kSecUseAuthenticationContext as String] = context
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        query[kSecReturnData as String] = true
        var result: CFTypeRef?
        let status = try keychainLock.withLock { _ in
            var allowed: DarwinBoolean = false
            let current = getInteractionAllowed(&allowed)
            guard current == errSecSuccess else { throw keychainError(current) }
            guard allowed.boolValue else { return copyMatching(query, &result) }

            // The Security calls return statuses, not errors. Restore before
            // interpreting any result, including a failed attempt to disable UI.
            let disabled = setInteractionAllowed(false)
            let read = disabled == errSecSuccess ? copyMatching(query, &result) : nil
            let restored = setInteractionAllowed(true)
            guard restored == errSecSuccess else { throw keychainError(restored) }
            guard let read else { throw keychainError(disabled) }
            return read
        }
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else { throw keychainError(status) }
        guard let data = result as? Data, let value = String(data: data, encoding: .utf8) else { throw keychainError(errSecDecode) }
        return value
    }

    private static func keychainError(_ status: OSStatus) -> DecisionError {
        DecisionError("keychain_error", "Cannot access the API key in Keychain (OSStatus \(status))", "Check Keychain access or set the API key in the environment.")
    }

    private static let maxSecretBytes = 8192

    private static func validatedSecret(_ value: String) throws -> String {
        guard !value.isEmpty, value.utf8.count <= maxSecretBytes, value.utf8.allSatisfy({ (0x21...0x7e).contains($0) }) else {
            throw DecisionError("invalid_credential", "Expected a single API key without whitespace")
        }
        return value
    }

    static func readSecret() throws -> String {
        let failure = DecisionError("invalid_credential", "Could not read an API key from stdin")
        if isatty(STDIN_FILENO) == 1 {
            // Darwin restores echo on interruption. Leave room to detect a truncated passphrase.
            return try withUnsafeTemporaryAllocation(of: CChar.self, capacity: maxSecretBytes + 2) { buffer in
                let bytes = buffer.baseAddress!
                defer { _ = memset_s(bytes, buffer.count, 0, buffer.count) }
                guard readpassphrase("API key: ", bytes, buffer.count, RPP_REQUIRE_TTY) != nil, let value = String(validatingCString: bytes) else { throw failure }
                return try validatedSecret(value)
            }
        }

        // Read only stdin when piped, even if the process also has a controlling terminal.
        var data = Data()
        defer { data.resetBytes(in: data.indices) }
        let limit = maxSecretBytes + 3  // CRLF plus one overflow byte
        do { while data.count < limit, let chunk = try FileHandle.standardInput.read(upToCount: limit - data.count), !chunk.isEmpty { data.append(chunk) } } catch { throw failure }
        if data.last == 10 { data.removeLast() }
        if data.last == 13 { data.removeLast() }
        guard let value = String(data: data, encoding: .utf8) else { throw failure }
        return try validatedSecret(value)
    }
}
