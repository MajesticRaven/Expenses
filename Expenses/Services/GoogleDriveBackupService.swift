import AuthenticationServices
import CryptoKit
import Foundation
import Security
import UIKit

struct GoogleDriveAccount: Codable, Equatable {
    let email: String
    let displayName: String?
}

struct GoogleDriveBackupEnvelope: Codable, Equatable {
    static let currentSchemaVersion = 1

    var schemaVersion: Int
    var updatedAt: Date
    var backedUpAt: Date
    var budgets: [BudgetModel]
    var settings: AppSettings
    var selectedBudgetID: BudgetID

    private enum CodingKeys: String, CodingKey {
        case schemaVersion
        case updatedAt
        case backedUpAt
        case budgets
        case settings
        case selectedBudgetID
    }

    init(
        schemaVersion: Int = GoogleDriveBackupEnvelope.currentSchemaVersion,
        updatedAt: Date,
        backedUpAt: Date,
        budgets: [BudgetModel],
        settings: AppSettings,
        selectedBudgetID: BudgetID
    ) {
        self.schemaVersion = schemaVersion
        self.updatedAt = updatedAt
        self.backedUpAt = backedUpAt
        self.budgets = budgets
        self.settings = settings
        self.selectedBudgetID = selectedBudgetID
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        schemaVersion = try container.decodeIfPresent(Int.self, forKey: .schemaVersion) ?? 1
        updatedAt = try Self.decodeDate(from: container, forKey: .updatedAt)
        backedUpAt = try Self.decodeDateIfPresent(from: container, forKey: .backedUpAt) ?? updatedAt
        budgets = try container.decode([BudgetModel].self, forKey: .budgets)
        settings = try container.decode(AppSettings.self, forKey: .settings)
        selectedBudgetID = try container.decode(BudgetID.self, forKey: .selectedBudgetID)
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(schemaVersion, forKey: .schemaVersion)
        try container.encode(updatedAt.timeIntervalSince1970, forKey: .updatedAt)
        try container.encode(backedUpAt.timeIntervalSince1970, forKey: .backedUpAt)
        try container.encode(budgets, forKey: .budgets)
        try container.encode(settings, forKey: .settings)
        try container.encode(selectedBudgetID, forKey: .selectedBudgetID)
    }

    private static func decodeDate(
        from container: KeyedDecodingContainer<CodingKeys>,
        forKey key: CodingKeys
    ) throws -> Date {
        if let timestamp = try? container.decode(TimeInterval.self, forKey: key) {
            return Date(timeIntervalSince1970: timestamp)
        }

        return try container.decode(Date.self, forKey: key)
    }

    private static func decodeDateIfPresent(
        from container: KeyedDecodingContainer<CodingKeys>,
        forKey key: CodingKeys
    ) throws -> Date? {
        guard container.contains(key), !(try container.decodeNil(forKey: key)) else {
            return nil
        }

        return try decodeDate(from: container, forKey: key)
    }
}

@MainActor
final class GoogleDriveBackupService: NSObject, ASWebAuthenticationPresentationContextProviding {
    enum ServiceError: LocalizedError {
        case notConfigured
        case authenticationUnavailable
        case authorizationCancelled
        case authorizationFailed
        case invalidAuthorizationResponse
        case tokenExchangeFailed
        case notSignedIn
        case backupTooLarge
        case backupChanged
        case unsupportedBackupVersion(Int)
        case invalidBackupContents
        case invalidServerResponse(statusCode: Int, message: String?)

        var errorDescription: String? {
            switch self {
            case .notConfigured:
                return "Google OAuth is not configured."
            case .authenticationUnavailable:
                return "Unable to start Google authentication."
            case .authorizationCancelled:
                return "Google authentication was cancelled."
            case .authorizationFailed:
                return "Google authentication failed."
            case .invalidAuthorizationResponse:
                return "Invalid Google authorization response."
            case .tokenExchangeFailed:
                return "Failed to exchange Google authorization token."
            case .notSignedIn:
                return "Not signed in to Google Drive."
            case .backupChanged:
                return "The Google Drive backup changed during sync. Try again."
            case .backupTooLarge:
                return "The Google Drive backup is too large."
            case let .unsupportedBackupVersion(version):
                return "The Google Drive backup uses unsupported schema version \(version)."
            case .invalidBackupContents:
                return "The Google Drive file is not a valid Expenses backup."
            case let .invalidServerResponse(statusCode, message):
                if let message, !message.isEmpty {
                    return "Google Drive error \(statusCode): \(message)"
                }
                return "Google Drive returned an invalid response (\(statusCode))."
            }
        }
    }

    private struct OAuthConfiguration {
        let clientID: String
        let redirectScheme: String

        var redirectURI: String {
            "\(redirectScheme):/oauth2redirect"
        }

        var isConfigured: Bool {
            clientID.isMeaningfullyConfigured && redirectScheme.isMeaningfullyConfigured
        }
    }

    private struct OAuthTokenSet: Codable {
        let accessToken: String
        let refreshToken: String
        let expirationDate: Date
        let idToken: String?
    }

    private struct TokenResponse: Decodable {
        let access_token: String
        let refresh_token: String?
        let expires_in: TimeInterval
        let id_token: String?
    }

    private struct UserInfoResponse: Decodable {
        let email: String
        let name: String?
    }

    private struct DriveFileListResponse: Decodable {
        let files: [DriveFile]
        let nextPageToken: String?
    }

    struct DriveFile: Decodable, Equatable {
        let id: String
        let version: String
        let size: String?
    }

    struct BackupRecord {
        let envelope: GoogleDriveBackupEnvelope
        let file: DriveFile
    }

    private struct DriveModifiedResponse: Decodable {
        let modifiedTime: String?
    }

    private struct GoogleAPIErrorEnvelope: Decodable {
        let error: GoogleAPIErrorPayload
    }

    private struct GoogleAPIErrorPayload: Decodable {
        let code: Int?
        let message: String?
        let status: String?
    }

    private enum Constants {
        static let accountDefaultsKey = "googleDriveAccount"
        static let lastBackupKey = "googleDriveLastBackupAt"
        static let tokenKeychainAccount = "googleDriveOAuthTokens"
        static let backupFileName = "expenses-state.json"
        static let driveScope = "https://www.googleapis.com/auth/drive.appdata"
        static let authScopes = "openid email profile \(driveScope)"
    }

    private let session: URLSession
    private let userDefaults: UserDefaults
    private let keychain: KeychainStore
    private let configuration: OAuthConfiguration
    private let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }()
    private let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }()

    private var authSession: ASWebAuthenticationSession?
    private var credentialGeneration = 0
    private var isSigningIn = false

    init(
        session: URLSession = .shared,
        userDefaults: UserDefaults = .standard,
        bundle: Bundle = .main
    ) {
        self.session = session
        self.userDefaults = userDefaults
        self.keychain = KeychainStore(service: "\(bundle.bundleIdentifier ?? "org.example.expenses").google-drive")
        self.configuration = OAuthConfiguration(
            clientID: bundle.object(forInfoDictionaryKey: "GoogleOAuthClientID") as? String ?? "",
            redirectScheme: bundle.object(forInfoDictionaryKey: "GoogleOAuthRedirectScheme") as? String ?? ""
        )
        super.init()
    }

    var isConfigured: Bool {
        configuration.isConfigured
    }

    var cachedAccount: GoogleDriveAccount? {
        guard let data = userDefaults.data(forKey: Constants.accountDefaultsKey) else {
            return nil
        }

        return try? decoder.decode(GoogleDriveAccount.self, from: data)
    }

    var cachedLastBackupAt: Date? {
        guard let timestamp = userDefaults.object(forKey: Constants.lastBackupKey) as? TimeInterval else {
            return nil
        }

        return Date(timeIntervalSince1970: timestamp)
    }

    func signIn() async throws -> GoogleDriveAccount {
        guard isConfigured else {
            throw ServiceError.notConfigured
        }

        guard !isSigningIn else { throw ServiceError.authenticationUnavailable }
        isSigningIn = true
        defer { isSigningIn = false }
        let generation = credentialGeneration
        let state = Self.randomURLSafeString(length: 32)
        let codeVerifier = Self.randomURLSafeString(length: 64)
        let codeChallenge = Self.codeChallenge(from: codeVerifier)

        var components = URLComponents(string: "https://accounts.google.com/o/oauth2/v2/auth")
        components?.queryItems = [
            URLQueryItem(name: "client_id", value: configuration.clientID),
            URLQueryItem(name: "redirect_uri", value: configuration.redirectURI),
            URLQueryItem(name: "response_type", value: "code"),
            URLQueryItem(name: "scope", value: Constants.authScopes),
            URLQueryItem(name: "code_challenge", value: codeChallenge),
            URLQueryItem(name: "code_challenge_method", value: "S256"),
            URLQueryItem(name: "access_type", value: "offline"),
            URLQueryItem(name: "prompt", value: "consent"),
            URLQueryItem(name: "state", value: state)
        ]

        guard let url = components?.url else {
            throw ServiceError.authenticationUnavailable
        }

        let callbackURL = try await authenticate(with: url)
        let callbackComponents = URLComponents(url: callbackURL, resolvingAgainstBaseURL: false)
        let returnedState = callbackComponents?.queryItems?.first(where: { $0.name == "state" })?.value
        let authCode = callbackComponents?.queryItems?.first(where: { $0.name == "code" })?.value
        let authError = callbackComponents?.queryItems?.first(where: { $0.name == "error" })?.value

        if authError != nil {
            throw ServiceError.authorizationFailed
        }

        guard returnedState == state, let authCode else {
            throw ServiceError.invalidAuthorizationResponse
        }

        let tokenResponse = try await exchangeAuthorizationCode(authCode, codeVerifier: codeVerifier)
        guard let refreshToken = tokenResponse.refresh_token else {
            throw ServiceError.tokenExchangeFailed
        }

        let tokenSet = OAuthTokenSet(
            accessToken: tokenResponse.access_token,
            refreshToken: refreshToken,
            expirationDate: Date().addingTimeInterval(tokenResponse.expires_in),
            idToken: tokenResponse.id_token
        )

        let account = try await resolvedAccount(from: tokenSet)
        guard generation == credentialGeneration else { throw ServiceError.authorizationCancelled }
        let previousAccount = cachedAccount
        try saveTokens(tokenSet)
        credentialGeneration += 1
        if previousAccount?.email.caseInsensitiveCompare(account.email) != .orderedSame {
            userDefaults.removeObject(forKey: Constants.lastBackupKey)
        }
        persistAccount(account)
        return account
    }

    func signOut() async {
        credentialGeneration += 1
        authSession?.cancel()
        let token = existingTokens()?.refreshToken
        keychain.delete(account: Constants.tokenKeychainAccount)
        userDefaults.removeObject(forKey: Constants.accountDefaultsKey)
        userDefaults.removeObject(forKey: Constants.lastBackupKey)

        if let token {
            var request = URLRequest(url: URL(string: "https://oauth2.googleapis.com/revoke")!)
            request.httpMethod = "POST"
            request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
            request.httpBody = Self.formEncodedBody(["token": token])
            _ = try? await session.data(for: request)
        }
    }

    func fetchLatestBackup() async throws -> BackupRecord? {
        let generation = credentialGeneration
        let accessToken = try await validAccessToken()
        guard let file = try await fetchBackupFile(accessToken: accessToken) else { return nil }
        if let size = file.size.flatMap(Int64.init), size > Int64(LocalBackupService.maximumBackupSize) {
            throw ServiceError.backupTooLarge
        }
        var request = URLRequest(url: URL(string: "https://www.googleapis.com/drive/v3/files/\(file.id)?alt=media")!)
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        request.setValue("bytes=0-\(LocalBackupService.maximumBackupSize)", forHTTPHeaderField: "Range")

        let (temporaryURL, response) = try await session.download(for: request)
        defer { try? FileManager.default.removeItem(at: temporaryURL) }
        try validate(response: response)
        guard generation == credentialGeneration else { throw ServiceError.notSignedIn }
        let data: Data
        do {
            data = try LocalBackupService.readBackupData(at: temporaryURL)
        } catch LocalBackupService.BackupError.fileTooLarge {
            throw ServiceError.backupTooLarge
        }
        return BackupRecord(envelope: try validatedBackupEnvelope(from: data), file: file)
    }

    func uploadBackup(_ envelope: GoogleDriveBackupEnvelope, replacing expectedFile: DriveFile?) async throws -> Date {
        let generation = credentialGeneration
        let accessToken = try await validAccessToken()
        let existingFile = try await fetchBackupFile(accessToken: accessToken)
        guard generation == credentialGeneration else { throw ServiceError.notSignedIn }
        guard existingFile == expectedFile else { throw ServiceError.backupChanged }
        let encodedEnvelope = try encoder.encode(envelope)
        guard encodedEnvelope.count <= LocalBackupService.maximumBackupSize else {
            throw ServiceError.backupTooLarge
        }
        let modifiedAt = try await uploadBackupData(
            encodedEnvelope,
            accessToken: accessToken,
            existingFileID: existingFile?.id
        )
        guard generation == credentialGeneration else { throw ServiceError.notSignedIn }
        persistLastBackupAt(modifiedAt)
        return modifiedAt
    }

    func rememberSuccessfulSync(at date: Date) {
        persistLastBackupAt(date)
    }

    func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap(\.windows)
            .first(where: \.isKeyWindow) ?? ASPresentationAnchor()
    }

    private func authenticate(with url: URL) async throws -> URL {
        try await withCheckedThrowingContinuation { continuation in
            let session = ASWebAuthenticationSession(
                url: url,
                callbackURLScheme: configuration.redirectScheme
            ) { callbackURL, error in
                self.authSession = nil

                if let error = error as? ASWebAuthenticationSessionError,
                   error.code == .canceledLogin {
                    continuation.resume(throwing: ServiceError.authorizationCancelled)
                    return
                }

                if let error {
                    continuation.resume(throwing: error)
                    return
                }

                guard let callbackURL else {
                    continuation.resume(throwing: ServiceError.invalidAuthorizationResponse)
                    return
                }

                continuation.resume(returning: callbackURL)
            }

            session.presentationContextProvider = self
            session.prefersEphemeralWebBrowserSession = false
            authSession = session

            guard session.start() else {
                authSession = nil
                continuation.resume(throwing: ServiceError.authenticationUnavailable)
                return
            }
        }
    }

    private func exchangeAuthorizationCode(
        _ code: String,
        codeVerifier: String
    ) async throws -> TokenResponse {
        var request = URLRequest(url: URL(string: "https://oauth2.googleapis.com/token")!)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.httpBody = Self.formEncodedBody([
            "client_id": configuration.clientID,
            "code": code,
            "code_verifier": codeVerifier,
            "grant_type": "authorization_code",
            "redirect_uri": configuration.redirectURI
        ])

        let (data, response) = try await session.data(for: request)
        try validate(response: response, data: data)
        return try decoder.decode(TokenResponse.self, from: data)
    }

    private func refreshTokensIfNeeded() async throws -> OAuthTokenSet {
        let generation = credentialGeneration
        guard isConfigured else {
            throw ServiceError.notConfigured
        }

        guard let tokenSet = existingTokens() else {
            throw ServiceError.notSignedIn
        }

        if tokenSet.expirationDate.timeIntervalSinceNow > 120 {
            return tokenSet
        }

        var request = URLRequest(url: URL(string: "https://oauth2.googleapis.com/token")!)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.httpBody = Self.formEncodedBody([
            "client_id": configuration.clientID,
            "refresh_token": tokenSet.refreshToken,
            "grant_type": "refresh_token"
        ])

        let (data, response) = try await session.data(for: request)
        try validate(response: response, data: data)

        let tokenResponse = try decoder.decode(TokenResponse.self, from: data)
        let refreshedTokens = OAuthTokenSet(
            accessToken: tokenResponse.access_token,
            refreshToken: tokenResponse.refresh_token ?? tokenSet.refreshToken,
            expirationDate: Date().addingTimeInterval(tokenResponse.expires_in),
            idToken: tokenResponse.id_token ?? tokenSet.idToken
        )
        guard generation == credentialGeneration else { throw ServiceError.notSignedIn }
        try saveTokens(refreshedTokens)
        return refreshedTokens
    }

    private func validAccessToken() async throws -> String {
        let tokenSet = try await refreshTokensIfNeeded()
        return tokenSet.accessToken
    }

    private func resolvedAccount(from tokenSet: OAuthTokenSet) async throws -> GoogleDriveAccount {
        if let account = Self.account(fromIDToken: tokenSet.idToken) {
            return account
        }

        return try await fetchUserInfo(accessToken: tokenSet.accessToken)
    }

    private func fetchUserInfo(accessToken: String) async throws -> GoogleDriveAccount {
        var request = URLRequest(url: URL(string: "https://openidconnect.googleapis.com/v1/userinfo")!)
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")

        let (data, response) = try await session.data(for: request)
        try validate(response: response, data: data)
        let userInfo = try decoder.decode(UserInfoResponse.self, from: data)
        return GoogleDriveAccount(email: userInfo.email, displayName: userInfo.name)
    }

    private func fetchBackupFile(accessToken: String) async throws -> DriveFile? {
        var components = URLComponents(string: "https://www.googleapis.com/drive/v3/files")
        let query = [
            URLQueryItem(name: "spaces", value: "appDataFolder"),
            URLQueryItem(name: "fields", value: "nextPageToken,files(id,version,size)"),
            URLQueryItem(name: "q", value: "name='\(Constants.backupFileName)' and 'appDataFolder' in parents and trashed=false"),
            URLQueryItem(name: "orderBy", value: "modifiedTime desc"),
            URLQueryItem(name: "pageSize", value: "10")
        ]

        var token: String?
        repeat {
            components?.queryItems = query + (token.map { [URLQueryItem(name: "pageToken", value: $0)] } ?? [])
            guard let url = components?.url else {
                throw ServiceError.invalidServerResponse(statusCode: -1, message: "Unable to build Google Drive request.")
            }
            var request = URLRequest(url: url)
            request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
            let (data, response) = try await session.data(for: request)
            try validate(response: response, data: data)
            let payload = try decoder.decode(DriveFileListResponse.self, from: data)
            if let file = payload.files.first { return file }
            token = payload.nextPageToken
        } while token != nil
        return nil
    }

    private func uploadBackupData(
        _ data: Data,
        accessToken: String,
        existingFileID: String?
    ) async throws -> Date {
        let boundary = "Boundary-\(UUID().uuidString)"
        var request: URLRequest

        if let existingFileID {
            request = URLRequest(url: URL(string: "https://www.googleapis.com/upload/drive/v3/files/\(existingFileID)?uploadType=multipart&fields=modifiedTime")!)
            request.httpMethod = "PATCH"
        } else {
            request = URLRequest(url: URL(string: "https://www.googleapis.com/upload/drive/v3/files?uploadType=multipart&fields=modifiedTime")!)
            request.httpMethod = "POST"
        }

        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        request.setValue("multipart/related; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        request.httpBody = Self.multipartBody(
            boundary: boundary,
            metadataJSON: [
                "name": Constants.backupFileName,
                "parents": existingFileID == nil ? ["appDataFolder"] : nil
            ],
            fileData: data
        )

        let (responseData, response) = try await session.data(for: request)
        try validate(response: response, data: responseData)

        if let payload = try? decoder.decode(DriveModifiedResponse.self, from: responseData),
           let modifiedTime = payload.modifiedTime,
           let parsedDate = Self.driveDateFormatter.date(from: modifiedTime) ?? Self.driveFallbackDateFormatter.date(from: modifiedTime) {
            return parsedDate
        }

        return Date()
    }

    private func existingTokens() -> OAuthTokenSet? {
        guard let data = keychain.load(account: Constants.tokenKeychainAccount) else {
            return nil
        }

        return try? decoder.decode(OAuthTokenSet.self, from: data)
    }

    private func saveTokens(_ tokenSet: OAuthTokenSet) throws {
        let data = try encoder.encode(tokenSet)
        try keychain.save(data, account: Constants.tokenKeychainAccount)
    }

    private func persistAccount(_ account: GoogleDriveAccount) {
        guard let data = try? encoder.encode(account) else { return }
        userDefaults.set(data, forKey: Constants.accountDefaultsKey)
    }

    private func persistLastBackupAt(_ date: Date) {
        userDefaults.set(date.timeIntervalSince1970, forKey: Constants.lastBackupKey)
    }

    private func validate(response: URLResponse, data: Data? = nil) throws {
        guard let httpResponse = response as? HTTPURLResponse,
              (200 ... 299).contains(httpResponse.statusCode) else {
            let statusCode = (response as? HTTPURLResponse)?.statusCode ?? -1
            let message = data.flatMap { data -> String? in
                if let payload = try? decoder.decode(GoogleAPIErrorEnvelope.self, from: data) {
                    return payload.error.message ?? payload.error.status
                }

                return String(data: data, encoding: .utf8)?
                    .trimmingCharacters(in: .whitespacesAndNewlines)
            }

            throw ServiceError.invalidServerResponse(statusCode: statusCode, message: message)
        }
    }

    private func validatedBackupEnvelope(from data: Data) throws -> GoogleDriveBackupEnvelope {
        guard data.count <= LocalBackupService.maximumBackupSize else {
            throw ServiceError.backupTooLarge
        }

        let envelope: GoogleDriveBackupEnvelope
        do {
            envelope = try decoder.decode(GoogleDriveBackupEnvelope.self, from: data)
        } catch {
            throw ServiceError.invalidBackupContents
        }

        guard envelope.schemaVersion > 0,
              envelope.schemaVersion <= GoogleDriveBackupEnvelope.currentSchemaVersion else {
            throw ServiceError.unsupportedBackupVersion(envelope.schemaVersion)
        }

        let localEnvelope = AppBackupEnvelope(
            schemaVersion: envelope.schemaVersion,
            createdAt: envelope.backedUpAt,
            updatedAt: envelope.updatedAt,
            budgets: envelope.budgets,
            settings: envelope.settings,
            selectedBudgetID: envelope.selectedBudgetID
        )
        guard LocalBackupService.hasValidContents(localEnvelope) else {
            throw ServiceError.invalidBackupContents
        }

        return envelope
    }

    private static func account(fromIDToken idToken: String?) -> GoogleDriveAccount? {
        guard let idToken else { return nil }
        let parts = idToken.split(separator: ".")
        guard parts.count >= 2 else { return nil }
        guard let payloadData = Data(base64URLEncoded: String(parts[1])),
              let payload = try? JSONSerialization.jsonObject(with: payloadData) as? [String: Any],
              let email = payload["email"] as? String else {
            return nil
        }

        return GoogleDriveAccount(
            email: email,
            displayName: payload["name"] as? String
        )
    }

    private static func formEncodedBody(_ values: [String: String]) -> Data? {
        values
            .map { key, value in
                let allowed = CharacterSet.urlQueryAllowed.subtracting(CharacterSet(charactersIn: "&+="))
                let encodedValue = value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
                let encodedKey = key.addingPercentEncoding(withAllowedCharacters: allowed) ?? key
                return "\(encodedKey)=\(encodedValue)"
            }
            .joined(separator: "&")
            .data(using: .utf8)
    }

    private static func multipartBody(
        boundary: String,
        metadataJSON: [String: Any?],
        fileData: Data
    ) -> Data {
        let metadata = metadataJSON.compactMapValues { $0 }
        let metadataData = (try? JSONSerialization.data(withJSONObject: metadata, options: [])) ?? Data()
        var body = Data()

        body.appendString("--\(boundary)\r\n")
        body.appendString("Content-Type: application/json; charset=UTF-8\r\n\r\n")
        body.append(metadataData)
        body.appendString("\r\n")
        body.appendString("--\(boundary)\r\n")
        body.appendString("Content-Type: application/json\r\n\r\n")
        body.append(fileData)
        body.appendString("\r\n")
        body.appendString("--\(boundary)--\r\n")
        return body
    }

    private static func randomURLSafeString(length: Int) -> String {
        let characters = Array("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~")
        return String((0 ..< length).compactMap { _ in characters.randomElement() })
    }

    private static func codeChallenge(from verifier: String) -> String {
        let digest = SHA256.hash(data: Data(verifier.utf8))
        return Data(digest).base64URLEncodedString()
    }

    private static let driveDateFormatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()

    private static let driveFallbackDateFormatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter
    }()
}

private struct KeychainStore {
    struct KeychainError: LocalizedError {
        let status: OSStatus

        var errorDescription: String? {
            (SecCopyErrorMessageString(status, nil) as String?)
                ?? "Keychain operation failed (\(status))."
        }
    }

    let service: String

    func save(_ data: Data, account: String) throws {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]

        let updatedAttributes: [String: Any] = [
            kSecValueData as String: data
        ]
        let updateStatus = SecItemUpdate(query as CFDictionary, updatedAttributes as CFDictionary)
        if updateStatus == errSecSuccess {
            return
        }
        guard updateStatus == errSecItemNotFound else {
            throw KeychainError(status: updateStatus)
        }

        var attributes = query
        attributes[kSecValueData as String] = data
        attributes[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        let addStatus = SecItemAdd(attributes as CFDictionary, nil)
        guard addStatus == errSecSuccess else {
            throw KeychainError(status: addStatus)
        }
    }

    func load(account: String) -> Data? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]

        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess else { return nil }
        return result as? Data
    }

    func delete(account: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]

        SecItemDelete(query as CFDictionary)
    }
}

private extension Data {
    mutating func appendString(_ string: String) {
        append(Data(string.utf8))
    }

    init?(base64URLEncoded string: String) {
        var base64 = string
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")

        let remainder = base64.count % 4
        if remainder != 0 {
            base64.append(String(repeating: "=", count: 4 - remainder))
        }

        self.init(base64Encoded: base64)
    }

    func base64URLEncodedString() -> String {
        base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}

private extension String {
    var isMeaningfullyConfigured: Bool {
        let trimmed = trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        let lowercased = trimmed.lowercased()
        return !trimmed.hasPrefix("YOUR_")
            && !trimmed.contains("REPLACE_ME")
            && !lowercased.contains("placeholder")
    }
}
