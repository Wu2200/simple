import Foundation
import UIKit
import Security

enum OpenListUploadProtocolMode: Equatable {
    case openListAPI
    case webDAV
}

struct OpenListBackupConfig: Codable, Equatable {
    var isEnabled: Bool
    var serverURL: String
    var username: String
    var remoteDirectory: String
    var intervalHours: Int
    var backupCode: String
    var lastSuccessDate: Date?
    var lastAttemptDate: Date?
    var lastErrorMessage: String?
    var lastUploadedFileName: String?

    static let defaultIntervalHours = 24
    static let defaultRemoteDirectory = "/SimpleBrowserBackups"

    enum CodingKeys: String, CodingKey {
        case isEnabled
        case serverURL
        case username
        case remoteDirectory
        case intervalHours
        case backupCode
        case legacyBackupFileName = "backupFileName"
        case lastSuccessDate
        case lastAttemptDate
        case lastErrorMessage
        case lastUploadedFileName
    }

    static func generateRandomCode(length: Int = 6) -> String {
        let alphabet = Array("ABCDEFGHJKLMNPQRSTUVWXYZ23456789")
        var result = ""
        result.reserveCapacity(length)
        for _ in 0..<length {
            if let char = alphabet.randomElement() {
                result.append(char)
            }
        }
        return result
    }

    static func extractBackupCode(fromLegacyFileName fileName: String) -> String? {
        var stem = fileName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !stem.isEmpty else { return nil }
        if stem.lowercased().hasSuffix(".json") {
            stem = String(stem.dropLast(5))
        }
        guard let markerRange = stem.range(of: "_Backup_", options: .backwards) else {
            return nil
        }
        let code = String(stem[markerRange.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !code.isEmpty,
              !code.contains("/"),
              !code.contains("\\"),
              !code.contains(".") else {
            return nil
        }
        return code
    }

    static func makeBackupFileName(
        appName: String = BackupManager.shared.currentApplicationName(),
        code: String
    ) -> String {
        let trimmedName = appName.trimmingCharacters(in: .whitespacesAndNewlines)
        let invalidCharacters = CharacterSet(charactersIn: "\\/:*?\"<>|")
        let sanitizedName = trimmedName.components(separatedBy: invalidCharacters).joined()
        let effectiveName = sanitizedName.isEmpty ? "SimpleBrowser" : sanitizedName
        let cleanCode = code.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveCode = cleanCode.isEmpty ? generateRandomCode() : cleanCode
        return "\(effectiveName)_Backup_\(effectiveCode).json"
    }

    func resolvedBackupFileName(
        appName: String = BackupManager.shared.currentApplicationName()
    ) -> String {
        Self.makeBackupFileName(appName: appName, code: backupCode)
    }

    static func defaultConfig() -> OpenListBackupConfig {
        OpenListBackupConfig(
            isEnabled: false,
            serverURL: "",
            username: "",
            remoteDirectory: defaultRemoteDirectory,
            intervalHours: defaultIntervalHours,
            backupCode: "",
            lastSuccessDate: nil,
            lastAttemptDate: nil,
            lastErrorMessage: nil,
            lastUploadedFileName: nil
        )
    }

    init(
        isEnabled: Bool,
        serverURL: String,
        username: String,
        remoteDirectory: String,
        intervalHours: Int,
        backupCode: String = "",
        lastSuccessDate: Date? = nil,
        lastAttemptDate: Date? = nil,
        lastErrorMessage: String? = nil,
        lastUploadedFileName: String? = nil
    ) {
        self.isEnabled = isEnabled
        self.serverURL = serverURL
        self.username = username
        self.remoteDirectory = remoteDirectory
        self.intervalHours = min(max(intervalHours, 1), 8760)
        self.backupCode = backupCode
        self.lastSuccessDate = lastSuccessDate
        self.lastAttemptDate = lastAttemptDate
        self.lastErrorMessage = lastErrorMessage
        self.lastUploadedFileName = lastUploadedFileName
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.isEnabled = try container.decodeIfPresent(Bool.self, forKey: .isEnabled) ?? false
        self.serverURL = try container.decodeIfPresent(String.self, forKey: .serverURL) ?? ""
        self.username = try container.decodeIfPresent(String.self, forKey: .username) ?? ""
        self.remoteDirectory = try container.decodeIfPresent(String.self, forKey: .remoteDirectory) ?? Self.defaultRemoteDirectory
        let decodedInterval = try container.decodeIfPresent(Int.self, forKey: .intervalHours) ?? Self.defaultIntervalHours
        self.intervalHours = min(max(decodedInterval, 1), 8760)
        let decodedCode = (try container.decodeIfPresent(String.self, forKey: .backupCode) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if !decodedCode.isEmpty {
            self.backupCode = decodedCode
        } else if let legacyFileName = try container.decodeIfPresent(String.self, forKey: .legacyBackupFileName),
                  let extracted = Self.extractBackupCode(fromLegacyFileName: legacyFileName) {
            self.backupCode = extracted
        } else {
            self.backupCode = ""
        }
        self.lastSuccessDate = try container.decodeIfPresent(Date.self, forKey: .lastSuccessDate)
        self.lastAttemptDate = try container.decodeIfPresent(Date.self, forKey: .lastAttemptDate)
        self.lastErrorMessage = try container.decodeIfPresent(String.self, forKey: .lastErrorMessage)
        self.lastUploadedFileName = try container.decodeIfPresent(String.self, forKey: .lastUploadedFileName)
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(isEnabled, forKey: .isEnabled)
        try container.encode(serverURL, forKey: .serverURL)
        try container.encode(username, forKey: .username)
        try container.encode(remoteDirectory, forKey: .remoteDirectory)
        try container.encode(intervalHours, forKey: .intervalHours)
        try container.encode(backupCode, forKey: .backupCode)
        try container.encodeIfPresent(lastSuccessDate, forKey: .lastSuccessDate)
        try container.encodeIfPresent(lastAttemptDate, forKey: .lastAttemptDate)
        try container.encodeIfPresent(lastErrorMessage, forKey: .lastErrorMessage)
        try container.encodeIfPresent(lastUploadedFileName, forKey: .lastUploadedFileName)
    }
}

struct AutoBackupStatusSnapshot: Equatable {
    let config: OpenListBackupConfig
    let isUploading: Bool
    let nextScheduledDate: Date?
    let pendingRetryDate: Date?
    let retryAttemptCount: Int
    let isWaitingForRetry: Bool
}

enum OpenListBackupTransferError: LocalizedError, Equatable {
    case emptyInput
    case invalidFormat
    case invalidServerURL
    case missingCredentials

    var errorDescription: String? {
        switch self {
        case .emptyInput:
            return "剪贴板为空，请先复制自动备份配置"
        case .invalidFormat:
            return "未检测到有效的自动备份配置"
        case .invalidServerURL:
            return "配置中的 OpenList 服务器地址无效"
        case .missingCredentials:
            return "配置中缺少 OpenList 密码或 API Token"
        }
    }
}

struct OpenListBackupTransferPayload: Codable, Equatable {
    static let formatIdentifier = "SimpleBrowserAutoBackupConfig"
    static let transferPrefix = "simplebrowser-autobackup://v1/"

    var format: String
    var version: Int
    var isEnabled: Bool
    var serverURL: String
    var username: String
    var passwordOrToken: String
    var remoteDirectory: String
    var intervalHours: Int
    var backupPassword: String

    init(
        isEnabled: Bool,
        serverURL: String,
        username: String,
        passwordOrToken: String,
        remoteDirectory: String,
        intervalHours: Int,
        backupPassword: String
    ) {
        self.format = Self.formatIdentifier
        self.version = 1
        self.isEnabled = isEnabled
        self.serverURL = serverURL.trimmingCharacters(in: .whitespacesAndNewlines)
        self.username = username.trimmingCharacters(in: .whitespacesAndNewlines)
        self.passwordOrToken = passwordOrToken.trimmingCharacters(in: .whitespacesAndNewlines)
        self.remoteDirectory = OpenListClient.normalizeRemoteDirectory(remoteDirectory)
        self.intervalHours = min(max(intervalHours, 1), 8760)
        self.backupPassword = backupPassword
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.format = try container.decodeIfPresent(String.self, forKey: .format) ?? ""
        self.version = try container.decodeIfPresent(Int.self, forKey: .version) ?? 1
        self.isEnabled = try container.decodeIfPresent(Bool.self, forKey: .isEnabled) ?? true
        let rawServer = try container.decodeIfPresent(String.self, forKey: .serverURL) ?? ""
        self.serverURL = rawServer.trimmingCharacters(in: .whitespacesAndNewlines)
        let rawUser = try container.decodeIfPresent(String.self, forKey: .username) ?? ""
        self.username = rawUser.trimmingCharacters(in: .whitespacesAndNewlines)
        let rawSecret = try container.decodeIfPresent(String.self, forKey: .passwordOrToken) ?? ""
        self.passwordOrToken = rawSecret.trimmingCharacters(in: .whitespacesAndNewlines)
        let rawDir = try container.decodeIfPresent(String.self, forKey: .remoteDirectory) ?? OpenListBackupConfig.defaultRemoteDirectory
        self.remoteDirectory = OpenListClient.normalizeRemoteDirectory(rawDir)
        let rawHours = try container.decodeIfPresent(Int.self, forKey: .intervalHours) ?? OpenListBackupConfig.defaultIntervalHours
        self.intervalHours = min(max(rawHours, 1), 8760)
        self.backupPassword = try container.decodeIfPresent(String.self, forKey: .backupPassword) ?? ""
    }

    func encodeToTransferString() throws -> String {
        guard OpenListClient.normalizeServerURL(serverURL) != nil else {
            throw OpenListBackupTransferError.invalidServerURL
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(self)
        let base64URL = data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        return Self.transferPrefix + base64URL
    }

    static func decode(from rawText: String) throws -> OpenListBackupTransferPayload {
        let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw OpenListBackupTransferError.emptyInput
        }

        let jsonData: Data
        if trimmed.hasPrefix(transferPrefix) {
            let encoded = String(trimmed.dropFirst(transferPrefix.count))
                .components(separatedBy: .whitespacesAndNewlines)
                .joined()
            var base64 = encoded
                .replacingOccurrences(of: "-", with: "+")
                .replacingOccurrences(of: "_", with: "/")
            let remainder = base64.count % 4
            if remainder != 0 {
                base64.append(String(repeating: "=", count: 4 - remainder))
            }
            guard let decodedData = Data(base64Encoded: base64) else {
                throw OpenListBackupTransferError.invalidFormat
            }
            jsonData = decodedData
        } else if trimmed.hasPrefix("{") {
            jsonData = Data(trimmed.utf8)
        } else {
            throw OpenListBackupTransferError.invalidFormat
        }

        guard let payload = try? JSONDecoder().decode(OpenListBackupTransferPayload.self, from: jsonData),
              payload.format == formatIdentifier else {
            throw OpenListBackupTransferError.invalidFormat
        }

        guard let serverURL = OpenListClient.normalizeServerURL(payload.serverURL) else {
            throw OpenListBackupTransferError.invalidServerURL
        }

        if payload.isEnabled &&
            OpenListClient.detectProtocolMode(for: serverURL) == .openListAPI &&
            payload.passwordOrToken.isEmpty {
            throw OpenListBackupTransferError.missingCredentials
        }

        return payload
    }
}

protocol BackupCredentialStoring: AnyObject {
    func saveSecret(_ value: String, forAccount account: String)
    func loadSecret(forAccount account: String) -> String
}

final class SandboxCredentialStore: BackupCredentialStoring {
    private let fileURL: URL
    private let legacyKeychainService: String?
    private let legacyAccounts: [String]
    private let lock = NSLock()
    private var storage: [String: String]

    init(
        fileURL: URL,
        legacyKeychainService: String? = nil,
        legacyAccounts: [String] = []
    ) {
        self.fileURL = fileURL
        self.legacyKeychainService = legacyKeychainService
        self.legacyAccounts = legacyAccounts
        if FileManager.default.fileExists(atPath: fileURL.path),
           let data = try? Data(contentsOf: fileURL),
           let decoded = try? JSONDecoder().decode([String: String].self, from: data) {
            self.storage = decoded
        } else {
            self.storage = [:]
            migrateLegacyKeychainIfNeededLocked()
        }
    }

    func saveSecret(_ value: String, forAccount account: String) {
        lock.lock()
        defer { lock.unlock() }

        if value.isEmpty {
            storage.removeValue(forKey: account)
            if let service = legacyKeychainService {
                Self.deleteLegacyKeychainSecret(service: service, account: account)
            }
        } else {
            storage[account] = value
        }
        persistLocked()
    }

    func loadSecret(forAccount account: String) -> String {
        lock.lock()
        defer { lock.unlock() }

        if let value = storage[account], !value.isEmpty {
            return value
        }

        if FileManager.default.fileExists(atPath: fileURL.path) {
            if let data = try? Data(contentsOf: fileURL),
               let decoded = try? JSONDecoder().decode([String: String].self, from: data) {
                storage = decoded
                return decoded[account] ?? ""
            }
            return ""
        }

        migrateLegacyKeychainIfNeededLocked()
        return storage[account] ?? ""
    }

    private func persistLocked() {
        let dir = fileURL.deletingLastPathComponent()
        if !FileManager.default.fileExists(atPath: dir.path) {
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(storage) else { return }
        try? data.write(to: fileURL, options: .atomic)
    }

    private func migrateLegacyKeychainIfNeededLocked() {
        guard !FileManager.default.fileExists(atPath: fileURL.path),
              let service = legacyKeychainService,
              !legacyAccounts.isEmpty else {
            return
        }

        var migratedAny = false
        for account in legacyAccounts {
            if let value = Self.loadLegacyKeychainSecret(service: service, account: account),
               !value.isEmpty {
                storage[account] = value
                migratedAny = true
            }
        }

        if migratedAny {
            persistLocked()
        }
    }

    private static func loadLegacyKeychainSecret(service: String, account: String) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]

        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess,
              let data = result as? Data,
              let value = String(data: data, encoding: .utf8) else {
            return nil
        }
        return value
    }

    private static func deleteLegacyKeychainSecret(service: String, account: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        SecItemDelete(query as CFDictionary)
    }
}

final class InMemoryCredentialStore: BackupCredentialStoring {
    private let lock = NSLock()
    private var storage: [String: String] = [:]

    func saveSecret(_ value: String, forAccount account: String) {
        lock.lock()
        defer { lock.unlock() }
        if value.isEmpty {
            storage.removeValue(forKey: account)
        } else {
            storage[account] = value
        }
    }

    func loadSecret(forAccount account: String) -> String {
        lock.lock()
        defer { lock.unlock() }
        return storage[account] ?? ""
    }
}

enum OpenListClientError: LocalizedError, Equatable {
    case invalidServerURL
    case missingCredentials
    case invalidResponse
    case twoFactorRequired
    case authenticationFailed(statusCode: Int, message: String)
    case httpError(statusCode: Int, message: String)
    case apiError(code: Int, message: String)
    case targetPathIsNotDirectory
    case storageNotFound(path: String)

    var isAuthenticationOrPermissionError: Bool {
        switch self {
        case .twoFactorRequired, .missingCredentials, .authenticationFailed:
            return true
        case .httpError(let code, _):
            return code == 401 || code == 403
        case .apiError(let code, _):
            return code == 401 || code == 402 || code == 403
        default:
            return false
        }
    }

    var errorDescription: String? {
        switch self {
        case .invalidServerURL:
            return "OpenList 服务器地址无效"
        case .missingCredentials:
            return "请填写 OpenList 登录用户名和密码，或直接填写 API Token"
        case .invalidResponse:
            return "OpenList 服务器返回了无法解析的响应"
        case .twoFactorRequired:
            return "账号已开启两步验证，请将用户名留空并在密码栏填入 API Token"
        case .authenticationFailed(_, let message):
            return message.isEmpty ? "OpenList 认证失败" : message
        case .httpError(let statusCode, let message):
            return message.isEmpty ? "服务器返回 HTTP \(statusCode)" : "服务器返回 HTTP \(statusCode): \(message)"
        case .apiError(let code, let message):
            return message.isEmpty ? "OpenList 返回错误码 \(code)" : message
        case .targetPathIsNotDirectory:
            return "指定的远程路径不是文件夹"
        case .storageNotFound(let path):
            return "未找到挂载存储：\(path)，请填写 OpenList 网页中显示的虚拟路径"
        }
    }
}
