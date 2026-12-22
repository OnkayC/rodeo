import Foundation
import LocalAuthentication
import Security
import Testing

@testable import Decisions

struct CredentialsTests {
    @Test(arguments: ["TYPESAFE_API_KEY", "GEMINI_API_KEY", "WORK_TYPESAFE_API_KEY", "LAB2_3_GEMINI_API_KEY"]) func environmentOverridesKeychain(_ key: String) throws {
        let selected = try Credentials.resolve(key, environment: [key: "from-env"]) { _ in
            Issue.record("An environment override must bypass Keychain")
            return "stored"
        }
        #expect(selected == "from-env")
    }

    @Test func scopedLookupDoesNotBorrowDefaultCredentials() throws {
        let key = "WORK_TYPESAFE_API_KEY"
        let environment = ["TYPESAFE_API_KEY": "personal", "WORK_GEMINI_API_KEY": "other-provider"]
        let selected = try Credentials.resolve(key, environment: environment) { account in [key: "work", "TYPESAFE_API_KEY": "stored-personal"][account] }
        #expect(selected == "work")

        let missing = try Credentials.resolve(key, environment: environment) { account in ["TYPESAFE_API_KEY": "stored-personal"][account] }
        #expect(missing == nil)
    }

    @Test func emptyOverrideAllowsKeychainLookup() throws {
        let selected = try Credentials.resolve("GEMINI_API_KEY", environment: ["GEMINI_API_KEY": ""]) { ["GEMINI_API_KEY": "stored"][$0] }
        #expect(selected == "stored")
    }

    private final class Keychain {
        var allowed = true
        var getStatus = errSecSuccess
        var disableStatus = errSecSuccess
        var restoreStatus = errSecSuccess
        var readStatus = errSecSuccess
        var interactionAtRead: [Bool] = []

        func lookup(_ key: String) throws -> String? {
            try Credentials.password(
                key,
                getInteractionAllowed: { state in
                    state = DarwinBoolean(allowed)
                    return getStatus
                },
                setInteractionAllowed: { state in
                    allowed = state
                    return state ? restoreStatus : disableStatus
                },
                copyMatching: { query, result in
                    interactionAtRead.append(allowed)
                    let context = query[kSecUseAuthenticationContext as String] as? LAContext
                    #expect(context?.interactionNotAllowed == true)
                    if readStatus == errSecSuccess { result = Data("stored".utf8) as CFData }
                    return readStatus
                })
        }
    }

    @Test(arguments: [errSecInteractionNotAllowed, errSecAuthFailed], [true, false]) func lockedOrDeniedKeychainFailsWithoutPrompting(_ status: OSStatus, _ initiallyAllowed: Bool) throws {
        let keychain = Keychain()
        keychain.allowed = initiallyAllowed
        keychain.readStatus = status
        do {
            _ = try Credentials.resolve("GEMINI_API_KEY", environment: [:], lookup: keychain.lookup)
            Issue.record("A locked or denied credential must not be treated as missing")
        } catch let error as DecisionError {
            #expect(error.code == "keychain_error")
            #expect(error.message.contains("OSStatus \(status)"))
        }
        #expect(keychain.interactionAtRead == [false])
        #expect(keychain.allowed == initiallyAllowed)
    }

    @Test(arguments: [errSecSuccess, errSecItemNotFound]) func passiveReadRestoresInteraction(_ status: OSStatus) throws {
        let keychain = Keychain()
        keychain.readStatus = status
        let value = try Credentials.resolve("GEMINI_API_KEY", environment: [:], lookup: keychain.lookup)
        #expect(value == (status == errSecSuccess ? "stored" : nil))
        #expect(keychain.interactionAtRead == [false])
        #expect(keychain.allowed)
    }

    @Test func interactionPolicyFailuresDoNotReturnCredentials() throws {
        for failure in [\Keychain.getStatus, \Keychain.disableStatus, \Keychain.restoreStatus] {
            let keychain = Keychain()
            keychain[keyPath: failure] = errSecNotAvailable
            do {
                _ = try Credentials.resolve("GEMINI_API_KEY", environment: [:], lookup: keychain.lookup)
                Issue.record("Returned a result despite a failed interaction policy change")
            } catch let error as DecisionError {
                #expect(error.code == "keychain_error")
                #expect(error.message.contains("OSStatus \(errSecNotAvailable)"))
            }
            #expect(keychain.interactionAtRead == (failure == \Keychain.restoreStatus ? [false] : []))
            #expect(keychain.allowed)
        }
    }

    @Test(arguments: [
        "PATH", "GITHUB_TOKEN", "TYPESAFE_BASE_URL", "OTHERGEMINI_API_KEY", "work_TYPESAFE_API_KEY", "WORK-GEMINI_API_KEY", "_TYPESAFE_API_KEY", "WORK__TYPESAFE_API_KEY", "2LAB_GEMINI_API_KEY",
        "GEMINI_API_KEY\n", "GEMINI_API_\u{212A}EY",
    ]) func invalidAccountsCannotReadEitherSource(_ key: String) {
        for environment in [[:], [key: "unrelated"]] {
            #expect(throws: DecisionError.self) {
                try Credentials.resolve(key, environment: environment) { _ in
                    Issue.record("Invalid account reached Keychain")
                    return nil
                }
            }
        }
    }

    @Test func malformedSecretIsNotReflectedOrReplaced() throws {
        let key = "GEMINI_API_KEY"
        do {
            _ = try Credentials.resolve(key, environment: [key: "private-marker\r\nOther: header"]) { _ in
                Issue.record("A malformed override must not silently select another credential")
                return "stored"
            }
            Issue.record("Accepted a multiline credential")
        } catch let error as DecisionError {
            #expect(error.code == "invalid_credential")
            #expect(!error.message.contains("private-marker"))
            #expect(!error.hint.contains("private-marker"))
        }
    }
}
