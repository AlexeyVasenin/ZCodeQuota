import CryptoKit
import Foundation
import Testing
@testable import Zcode_Quota

/// Builds an `enc:v2:os:<fingerprint>:<iv>.<tag>.<ciphertext>` envelope from
/// a CryptoKit sealed box, mirroring how the Zcode CLI stores values.
private func envelope(nonce: Data, tag: Data, ciphertext: Data,
                      fingerprint: String = "00112233445566778899aabbccddeeff") -> String {
    "enc:v2:os:" + fingerprint + ":"
        + base64URLEncode(nonce) + "."
        + base64URLEncode(tag) + "."
        + base64URLEncode(ciphertext)
}

private func base64URLEncode(_ data: Data) -> String {
    data.base64EncodedString()
        .replacingOccurrences(of: "+", with: "-")
        .replacingOccurrences(of: "/", with: "_")
        .replacingOccurrences(of: "=", with: "")
}

private func expectDecryptionFailed(_ rawValue: String, key: SymmetricKey?) {
    do {
        _ = try ZcodeEncryptedValue.decrypt(rawValue, key: key)
        Issue.record("expected decryptionFailed for: \(rawValue)")
    } catch let error as QuotaError {
        guard case .decryptionFailed = error else {
            Issue.record("expected decryptionFailed, got: \(error)")
            return
        }
    } catch {
        Issue.record("unexpected error type: \(error)")
    }
}

@Suite
struct ZcodeEncryptedValueTests {
    private static let key = SymmetricKey(size: .bits256)

    @Test
    func aesGCMRoundtripThroughEnvelope() throws {
        let token = "a-very-secret-quota-token"
        let sealed = try AES.GCM.seal(Data(token.utf8), using: Self.key)
        let nonce = sealed.nonce.withUnsafeBytes { Data($0) }
        let rawValue = envelope(nonce: nonce, tag: sealed.tag, ciphertext: sealed.ciphertext)

        #expect(try ZcodeEncryptedValue.decrypt(rawValue, key: Self.key) == token)
    }

    @Test
    func toleratesWhitespaceAroundEnvelope() throws {
        let token = "a-very-secret-quota-token"
        let sealed = try AES.GCM.seal(Data(token.utf8), using: Self.key)
        let nonce = sealed.nonce.withUnsafeBytes { Data($0) }
        let rawValue = envelope(nonce: nonce, tag: sealed.tag, ciphertext: sealed.ciphertext) + "\n"

        #expect(try ZcodeEncryptedValue.decrypt(rawValue, key: Self.key) == token)
    }

    @Test
    func tamperedTagFailsAuthentication() throws {
        let sealed = try AES.GCM.seal(Data("token".utf8), using: Self.key)
        let nonce = sealed.nonce.withUnsafeBytes { Data($0) }
        var tamperedTag = Data(sealed.tag)  // independent copy: slice has non-zero startIndex
        tamperedTag[tamperedTag.count - 1] ^= 0xFF
        let rawValue = envelope(nonce: nonce, tag: tamperedTag, ciphertext: sealed.ciphertext)

        expectDecryptionFailed(rawValue, key: Self.key)
    }

    @Test
    func rejectsWrongPartCount() {
        expectDecryptionFailed("enc:v2:os:only-one-piece", key: Self.key)
    }

    @Test
    func rejectsShortNonce() {
        expectDecryptionFailed(
            envelope(nonce: Data(repeating: 0x11, count: 11),
                     tag: Data(repeating: 0x22, count: 16),
                     ciphertext: Data(repeating: 0x33, count: 24)),
            key: Self.key)
    }

    @Test
    func rejectsShortTag() {
        expectDecryptionFailed(
            envelope(nonce: Data(repeating: 0x11, count: 12),
                     tag: Data(repeating: 0x22, count: 15),
                     ciphertext: Data(repeating: 0x33, count: 24)),
            key: Self.key)
    }

    @Test
    func rejectsBadBase64() {
        expectDecryptionFailed("enc:v2:os:00:!!!.!!!.!!!", key: Self.key)
    }

    @Test
    func plaintextPassthroughIsTrimmed() throws {
        #expect(try ZcodeEncryptedValue.decrypt("  plain-token \n", key: nil) == "plain-token")
        #expect(try ZcodeEncryptedValue.decrypt("plain-token", key: Self.key) == "plain-token")
    }

    @Test
    func rejectsLegacyEnvelope() {
        do {
            _ = try ZcodeEncryptedValue.decrypt("enc:v1:whatever", key: Self.key)
            Issue.record("expected unsupportedLegacyCredentials")
        } catch let error as QuotaError {
            guard case .unsupportedLegacyCredentials = error else {
                Issue.record("expected unsupportedLegacyCredentials, got: \(error)")
                return
            }
        } catch {
            Issue.record("expected unsupportedLegacyCredentials, got: \(error)")
        }
    }
}

@Suite
struct ZcodeCredentialsLocationTests {
    @Test
    func keychainAccountIsLowercaseSHA256Hex() {
        // Well-known SHA-256 digests, encoded as lowercase hex.
        #expect(ZcodeCredentialsLocation.keychainAccount(forPath: "abc")
            == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
        #expect(ZcodeCredentialsLocation.keychainAccount(forPath: "")
            == "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855")
    }

    @Test
    func keychainAccountChangesWithPath() {
        let one = ZcodeCredentialsLocation.keychainAccount(forPath: "/users/a/.zcode/v2/credentials.json")
        let two = ZcodeCredentialsLocation.keychainAccount(forPath: "/users/b/.zcode/v2/credentials.json")
        #expect(one != two)
        #expect(one.count == 64)
        #expect(two.count == 64)
    }
}

@Suite
struct ZaiQuotaRequestTests {
    @Test
    func requestUsesCodingPlanBearerOnly() {
        let service = ZaiQuotaService()
        let request = service.makeRequest(codingPlan: "plan-token")

        #expect(request.httpMethod == "GET")
        #expect(request.timeoutInterval == 15)
        #expect(request.url?.absoluteString == "https://api.z.ai/api/monitor/usage/quota/limit")
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer plan-token")
        #expect(request.value(forHTTPHeaderField: "Bigmodel-Target-Type") == "PERSONAL")
        // The zcode JWT header must not be used on this endpoint.
        #expect(request.value(forHTTPHeaderField: "X-Bigmodel-Authorization") == nil)
    }

    @Test
    func missingCodingPlanTokenThrowsCredentialError() async {
        let service = ZaiQuotaService(
            credentialStore: MockCredentialStore(jwt: "jwt-token", codingPlan: nil)
        )

        await #expect(throws: QuotaError.codingPlanTokenMissing) {
            try await service.fetchQuota()
        }
    }
}

private nonisolated final class MockCredentialStore: ZcodeCredentialStore {
    private let jwt: String?
    private let codingPlan: String?

    init(jwt: String?, codingPlan: String?) {
        self.jwt = jwt
        self.codingPlan = codingPlan
    }

    func resolveTokens() throws -> (jwt: String?, codingPlan: String?) {
        (jwt, codingPlan)
    }
}

@Suite
struct KeychainZcodeCredentialStoreTests {
    /// Writes a throwaway credentials file and returns its URL. Callers are
    /// responsible for deleting it (defer). The real keychain and the real
    /// credentials file are never touched.
    private func temporaryCredentialsFile(_ json: String) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("zcode-quota-tests-\(UUID().uuidString).json")
        try Data(json.utf8).write(to: url)
        return url
    }

    @Test
    func resolvesPlaintextTokens() throws {
        let file = try temporaryCredentialsFile(
            #"{"zcodejwttoken": "the-jwt", "oauth:zai:access_token": "the-plan"}"#
        )
        defer { try? FileManager.default.removeItem(at: file) }

        let tokens = try KeychainZcodeCredentialStore(fileURL: file).resolveTokens()

        #expect(tokens.jwt == "the-jwt")
        #expect(tokens.codingPlan == "the-plan")
    }

    @Test
    func missingCodingPlanKeyThrows() throws {
        let file = try temporaryCredentialsFile(#"{"zcodejwttoken": "the-jwt"}"#)
        defer { try? FileManager.default.removeItem(at: file) }

        #expect(throws: QuotaError.codingPlanTokenMissing) {
            _ = try KeychainZcodeCredentialStore(fileURL: file).resolveTokens()
        }
    }

    @Test
    func emptyCodingPlanValueThrows() throws {
        let file = try temporaryCredentialsFile(
            #"{"zcodejwttoken": "the-jwt", "oauth:zai:access_token": "   "}"#
        )
        defer { try? FileManager.default.removeItem(at: file) }

        #expect(throws: QuotaError.codingPlanTokenMissing) {
            _ = try KeychainZcodeCredentialStore(fileURL: file).resolveTokens()
        }
    }

    @Test
    func missingFileThrows() {
        let missing = FileManager.default.temporaryDirectory
            .appendingPathComponent("zcode-quota-tests-missing-\(UUID().uuidString).json")

        #expect(throws: QuotaError.credentialsFileMissing(path: missing.path)) {
            _ = try KeychainZcodeCredentialStore(fileURL: missing).resolveTokens()
        }
    }

    @Test
    func encryptedCodingPlanWithoutKeychainItemThrowsKeyMissing() throws {
        // The keychain query derives service+account from the temp path, so no
        // item exists: errSecItemNotFound, prompt-free, no keychain writes.
        let file = try temporaryCredentialsFile(
            #"{"oauth:zai:access_token": "enc:v2:os:00112233445566778899aabbccddeeff:AAAA.BBBB.CCCC"}"#
        )
        defer { try? FileManager.default.removeItem(at: file) }

        #expect(throws: QuotaError.keychainKeyMissing) {
            _ = try KeychainZcodeCredentialStore(fileURL: file).resolveTokens()
        }
    }

    @Test
    func missingJwtKeyYieldsNilJwt() throws {
        let file = try temporaryCredentialsFile(
            #"{"oauth:zai:access_token": "the-plan"}"#
        )
        defer { try? FileManager.default.removeItem(at: file) }

        let tokens = try KeychainZcodeCredentialStore(fileURL: file).resolveTokens()

        #expect(tokens.jwt == nil)
        #expect(tokens.codingPlan == "the-plan")
    }

    @Test
    func whitespaceJwtYieldsNilJwt() throws {
        let file = try temporaryCredentialsFile(
            #"{"zcodejwttoken": "   ", "oauth:zai:access_token": "the-plan"}"#
        )
        defer { try? FileManager.default.removeItem(at: file) }

        let tokens = try KeychainZcodeCredentialStore(fileURL: file).resolveTokens()

        #expect(tokens.jwt == nil)
        #expect(tokens.codingPlan == "the-plan")
    }

    @Test
    func nonStringCodingPlanEntryThrows() throws {
        let file = try temporaryCredentialsFile(
            #"{"zcodejwttoken": "the-jwt", "oauth:zai:access_token": 123}"#
        )
        defer { try? FileManager.default.removeItem(at: file) }

        #expect(throws: QuotaError.tokenKeyMissing(
            "credentials entry is not a string: oauth:zai:access_token"
        )) {
            _ = try KeychainZcodeCredentialStore(fileURL: file).resolveTokens()
        }
    }

    @Test
    func nonStringJwtEntryYieldsNilJwt() throws {
        let file = try temporaryCredentialsFile(
            #"{"zcodejwttoken": 123, "oauth:zai:access_token": "the-plan"}"#
        )
        defer { try? FileManager.default.removeItem(at: file) }

        let tokens = try KeychainZcodeCredentialStore(fileURL: file).resolveTokens()

        #expect(tokens.jwt == nil)
        #expect(tokens.codingPlan == "the-plan")
    }
}
