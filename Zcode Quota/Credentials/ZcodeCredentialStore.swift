import CryptoKit
import Foundation
import Security

/// Resolves the tokens needed to call the Zcode usage API.
///
/// Implemented by reading the Zcode CLI credentials file (values may be
/// encrypted) and the matching encryption key from the macOS Keychain.
nonisolated protocol ZcodeCredentialStore: Sendable {
    /// - Returns: the decrypted `oauth:zai:access_token` coding-plan token
    ///   (required — the quota endpoint's `Authorization` bearer; a missing
    ///   or empty value throws `QuotaError.codingPlanTokenMissing`) and the
    ///   best-effort `zcodejwttoken` (`nil` when missing, empty, or not
    ///   decryptable — the quota endpoint does not use it).
    func resolveTokens() throws -> (jwt: String?, codingPlan: String?)
}

/// Where the Zcode CLI stores its credentials and encryption metadata.
nonisolated enum ZcodeCredentialsLocation {
    static let defaultFileURL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent(".zcode/v2/credentials.json")
    static let tokenKey = "zcodejwttoken"
    static let codingPlanTokenKey = "oauth:zai:access_token"
    static let keychainService = "ZCode Credential Encryption"

    /// The Keychain account under which the credentials encryption key is
    /// stored: the full 64-character lowercase SHA-256 hex of the credentials
    /// file's absolute path.
    static func keychainAccount(forPath path: String) -> String {
        let digest = SHA256.hash(data: Data(path.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }
}

/// Decrypts Zcode credential values.
///
/// Values are either plaintext or AES-256-GCM envelopes of the shape
/// `enc:v2:<source>:<fingerprint>:<iv>.<tag>.<ciphertext>` where every
/// base64url-encoded segment is unpadded. `enc:v1` (environment-key based)
/// is not supported.
nonisolated enum ZcodeEncryptedValue {
    private static let encryptedPrefix = "enc:"
    private static let v2Prefix = "enc:v2:"

    /// Resolves one raw credentials-file value into its plaintext token.
    ///
    /// - Non-`enc:` values are returned trimmed as-is (defensive passthrough).
    /// - `enc:` values that are not `enc:v2:` throw
    ///   `QuotaError.unsupportedLegacyCredentials`.
    /// - `enc:v2:` values are decrypted with the given key.
    static func decrypt(_ rawValue: String, key: SymmetricKey?) throws -> String {
        // Tolerate stray whitespace/newlines around envelope values.
        let value = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard value.hasPrefix(encryptedPrefix) else {
            return value
        }
        guard value.hasPrefix(v2Prefix) else {
            throw QuotaError.unsupportedLegacyCredentials("only enc:v2 credentials are supported")
        }
        guard let key else {
            throw QuotaError.decryptionFailed("no encryption key available")
        }

        let parts = String(value.dropFirst(v2Prefix.count))
            .split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 3 else {
            throw QuotaError.decryptionFailed("unexpected envelope part count (\(parts.count))")
        }
        // parts[0] is the key source; only the "os" (Keychain) source exists here.
        guard parts[0] == "os" else {
            throw QuotaError.unsupportedLegacyCredentials("encryption source '\(parts[0])' is not supported")
        }
        // parts[1] is the key fingerprint — informational only.

        let segments = parts[2].split(separator: ".", omittingEmptySubsequences: false)
        guard segments.count == 3 else {
            throw QuotaError.decryptionFailed("unexpected payload segment count (\(segments.count))")
        }
        guard let nonce = base64URLDecode(String(segments[0])), nonce.count == 12 else {
            throw QuotaError.decryptionFailed("invalid nonce")
        }
        guard let tag = base64URLDecode(String(segments[1])), tag.count == 16 else {
            throw QuotaError.decryptionFailed("invalid tag")
        }
        guard let ciphertext = base64URLDecode(String(segments[2])) else {
            throw QuotaError.decryptionFailed("invalid ciphertext")
        }

        do {
            let sealedBox = try AES.GCM.SealedBox(combined: nonce + ciphertext + tag)
            let clear = try AES.GCM.open(sealedBox, using: key)
            guard let token = String(data: clear, encoding: .utf8), !token.isEmpty else {
                throw QuotaError.decryptionFailed("decrypted value is not a valid token")
            }
            return token
        } catch let quotaError as QuotaError {
            throw quotaError
        } catch {
            throw QuotaError.decryptionFailed("AES-GCM open failed: \(error.localizedDescription)")
        }
    }

    /// Decodes unpadded base64url (`-`/`_`, no padding) into Data.
    static func base64URLDecode(_ string: String) -> Data? {
        var base64 = string
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        while base64.count % 4 != 0 {
            base64 += "="
        }
        return Data(base64Encoded: base64)
    }
}

/// `ZcodeCredentialStore` backed by the real credentials file and Keychain.
///
/// Credentials and the Keychain key are re-read on every `resolveTokens()`
/// call (cheap, and safe against token rotation).
nonisolated struct KeychainZcodeCredentialStore: ZcodeCredentialStore {
    private let fileURL: URL
    private let keychainService: String

    init(
        fileURL: URL = ZcodeCredentialsLocation.defaultFileURL,
        keychainService: String = ZcodeCredentialsLocation.keychainService
    ) {
        self.fileURL = fileURL
        self.keychainService = keychainService
    }

    func resolveTokens() throws -> (jwt: String?, codingPlan: String?) {
        let rawValues = try readCredentialFile()

        // Coding-plan token: required by the quota endpoint.
        let codingPlanKey = ZcodeCredentialsLocation.codingPlanTokenKey
        let rawCodingPlan: String
        switch rawValues[codingPlanKey] {
        case let value as String:
            rawCodingPlan = value.trimmingCharacters(in: .whitespacesAndNewlines)
        case nil:
            throw QuotaError.codingPlanTokenMissing
        default:
            throw QuotaError.tokenKeyMissing("credentials entry is not a string: \(codingPlanKey)")
        }
        guard !rawCodingPlan.isEmpty else {
            throw QuotaError.codingPlanTokenMissing
        }

        // Zcode JWT: best-effort — a missing, empty, or undecryptable value
        // just yields nil (the quota endpoint does not use it).
        let rawJWT = (rawValues[ZcodeCredentialsLocation.tokenKey] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

        // Only touch the Keychain when there is actually something to decrypt.
        let codingPlanEncrypted = rawCodingPlan.hasPrefix("enc:")
        let jwtEncrypted = rawJWT.hasPrefix("enc:")
        let key: SymmetricKey?
        if codingPlanEncrypted || jwtEncrypted {
            do {
                key = try Self.readEncryptionKey(forPath: fileURL.path, service: keychainService)
            } catch {
                if codingPlanEncrypted {
                    throw error
                }
                key = nil // an unavailable key only downgrades the JWT to nil
            }
        } else {
            key = nil
        }

        let codingPlan = try ZcodeEncryptedValue.decrypt(rawCodingPlan, key: key)
        var jwt = try? ZcodeEncryptedValue.decrypt(rawJWT, key: key)
        if jwt?.isEmpty == true {
            jwt = nil
        }
        return (jwt, codingPlan)
    }

    /// Reads the credentials file into its raw JSON entries.
    private func readCredentialFile() throws -> [String: Any] {
        guard FileManager.default.fileExists(atPath: fileURL.path) else {
            throw QuotaError.credentialsFileMissing(path: fileURL.path)
        }
        do {
            let data = try Data(contentsOf: fileURL)
            let object = try JSONSerialization.jsonObject(with: data)
            guard let rawDictionary = object as? [String: Any] else {
                throw QuotaError.credentialsUnreadable("root is not a JSON object")
            }
            return rawDictionary
        } catch let quotaError as QuotaError {
            throw quotaError
        } catch {
            throw QuotaError.credentialsUnreadable(error.localizedDescription)
        }
    }

    /// Loads the AES-256 key stored as a base64url string in a Keychain
    /// generic password (account = SHA-256 hex of the credentials path).
    ///
    /// Note: on the first access macOS prompts the user for permission to
    /// read the ZCode Keychain item ("Always Allow" persists the grant).
    /// That one-time prompt is expected behavior, not an error.
    private static func readEncryptionKey(forPath path: String, service: String) throws -> SymmetricKey {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: ZcodeCredentialsLocation.keychainAccount(forPath: path),
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        guard status == errSecSuccess else {
            if status == errSecItemNotFound {
                throw QuotaError.keychainKeyMissing
            }
            throw QuotaError.keychainReadFailed("SecItemCopyMatching returned status \(status)")
        }
        guard let data = item as? Data,
              let encoded = String(data: data, encoding: .utf8),
              let key = ZcodeEncryptedValue.base64URLDecode(encoded),
              key.count == 32 else {
            throw QuotaError.keychainReadFailed("unexpected key format")
        }
        return SymmetricKey(data: key)
    }
}
