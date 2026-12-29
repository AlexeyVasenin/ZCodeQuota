import Foundation
import os

/// Reads the current Zcode quota snapshot.
nonisolated protocol QuotaService: Sendable {
    func fetchQuota() async throws -> QuotaSnapshot
}

/// `QuotaService` implementation against
/// `https://api.z.ai/api/monitor/usage/quota/limit`.
///
/// Header mapping:
/// - `Authorization: Bearer <oauth:zai:access_token decrypted>` (the coding
///   plan token; the zcode JWT is NOT valid on this endpoint)
/// - `Bigmodel-Target-Type: PERSONAL`
nonisolated final class ZaiQuotaService: QuotaService {
    private let endpoint: URL
    private let urlSession: URLSession
    private let credentialStore: any ZcodeCredentialStore
    private let logger = Logger(subsystem: "dev.zcode-quota", category: "QuotaService")

    /// Diagnostic logging for the quota payload (no tokens are ever logged —
    /// the response body contains only usage data).
    private static let log = Logger(subsystem: "dev.zcode-quota", category: "quota")

    init(
        endpoint: URL = ZaiQuotaService.usageEndpoint,
        urlSession: URLSession = .shared,
        credentialStore: any ZcodeCredentialStore = KeychainZcodeCredentialStore()
    ) {
        self.endpoint = endpoint
        self.urlSession = urlSession
        self.credentialStore = credentialStore
    }

    func fetchQuota() async throws -> QuotaSnapshot {
        let tokens = try credentialStore.resolveTokens()
        guard let codingPlan = tokens.codingPlan else {
            throw QuotaError.codingPlanTokenMissing
        }
        let request = makeRequest(codingPlan: codingPlan)

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await urlSession.data(for: request)
        } catch {
            // Never log the request or its headers: they contain the tokens.
            logger.error("Quota request failed: \(error.localizedDescription, privacy: .public)")
            throw QuotaError.network(error.localizedDescription)
        }

        // Body contains only quota data (used/remaining/limits/level).
        Self.log.debug("usage response body: \(String(decoding: data, as: UTF8.self), privacy: .public)")

        if let http = response as? HTTPURLResponse, http.statusCode != 200 {
            if http.statusCode == 401 || http.statusCode == 403 {
                throw QuotaError.unauthorized
            }
            throw QuotaError.httpStatus(http.statusCode)
        }

        return try QuotaParser.parse(data)
    }

    /// Builds the quota request. Pure and exposed for tests so the header
    /// mapping can be asserted without any network activity.
    func makeRequest(codingPlan: String) -> URLRequest {
        var request = URLRequest(url: endpoint, timeoutInterval: 15)
        request.httpMethod = "GET"
        request.setValue("Bearer \(codingPlan)", forHTTPHeaderField: "Authorization")
        request.setValue("PERSONAL", forHTTPHeaderField: "Bigmodel-Target-Type")
        return request
    }

    /// The verified quota endpoint. The literal is fixed and valid, so the
    /// `fatalError` branch is unreachable in practice.
    private static let usageEndpoint: URL = {
        guard let url = URL(string: "https://api.z.ai/api/monitor/usage/quota/limit") else {
            fatalError("Invalid hardcoded usage endpoint URL")
        }
        return url
    }()
}
