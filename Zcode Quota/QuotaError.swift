import Foundation

/// Errors surfaced while loading the Zcode quota.
nonisolated enum QuotaError: Error, Equatable, LocalizedError {
    /// `~/.zcode/v2/credentials.json` does not exist (not signed in with the Zcode CLI).
    case credentialsFileMissing(path: String)
    /// A credentials entry exists but is not a usable string value.
    case tokenKeyMissing(String)
    /// The credentials file has no `oauth:zai:access_token` entry, which the
    /// quota endpoint requires.
    case codingPlanTokenMissing
    /// The credentials file exists but could not be read or parsed.
    case credentialsUnreadable(String)
    /// The ZCode encryption key is not in the Keychain yet.
    case keychainKeyMissing
    /// The Keychain could not be read.
    case keychainReadFailed(String)
    /// A `enc:v2` credential value could not be decrypted.
    case decryptionFailed(String)
    /// The credentials use an unsupported legacy encryption (`enc:v1`, env keys).
    case unsupportedLegacyCredentials(String)
    /// The API rejected the credentials (HTTP 401/403).
    case unauthorized
    /// Any other non-success HTTP status.
    case httpStatus(Int)
    /// The API answered with a non-zero top-level `code`.
    case api(code: Int, message: String)
    /// A 2xx response whose body could not be decoded.
    case malformedResponse(String)
    /// Transport-level failure (offline, DNS, timeout, ...).
    case network(String)

    /// True when the remedy is to (re)authenticate with the Zcode CLI or app.
    var isCredentialIssue: Bool {
        switch self {
        case .credentialsFileMissing, .tokenKeyMissing, .codingPlanTokenMissing,
             .credentialsUnreadable, .keychainKeyMissing, .keychainReadFailed,
             .decryptionFailed, .unsupportedLegacyCredentials:
            true
        case .unauthorized, .httpStatus, .api, .malformedResponse, .network:
            false
        }
    }

    /// Short, user-facing description used verbatim in the menu.
    var userMessage: String {
        switch self {
        case .credentialsFileMissing(let path):
            "Zcode credentials not found at \(path). Sign in with the Zcode CLI, then refresh."
        case .tokenKeyMissing(let detail):
            "Zcode credentials entry is invalid (\(detail)). Sign in again with the Zcode CLI."
        case .codingPlanTokenMissing:
            "Zcode credentials contain no coding-plan token. Open the ZCode app once to sign in, then refresh."
        case .credentialsUnreadable(let detail):
            "Could not read Zcode credentials: \(detail)"
        case .keychainKeyMissing:
            "Zcode encryption key not found in the Keychain. Open the ZCode app once so credentials exist, then refresh."
        case .keychainReadFailed(let detail):
            "Could not read the Zcode encryption key from the Keychain: \(detail). Open the ZCode app once, then refresh."
        case .decryptionFailed(let detail):
            "Could not decrypt Zcode credentials: \(detail). Open the ZCode app once to re-create them, then refresh."
        case .unsupportedLegacyCredentials(let detail):
            "Zcode credentials use an unsupported legacy format (\(detail)). Sign in again with a newer Zcode CLI."
        case .unauthorized:
            "Zcode rejected the credentials. They may have been re-issued by ZCode — try Refresh; if it persists, sign in again with the Zcode CLI."
        case .httpStatus(let status):
            "Quota service returned HTTP \(status)."
        case .api(let code, let message):
            "Quota API error \(code)\(message.isEmpty ? "" : ": \(message)")"
        case .malformedResponse(let detail):
            "Unexpected response from the quota service: \(detail)"
        case .network(let detail):
            "Network error: \(detail)"
        }
    }

    var errorDescription: String? { userMessage }
}
