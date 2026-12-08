import Foundation
import UIKit
import Network
import BackgroundTasks

final class AutoBackupManager {
    static let shared = AutoBackupManager()
    static let statusDidChangeNotification = NSNotification.Name("AutoBackupStatusDidChangeNotification")

    static let defaultRetryDelay: TimeInterval = 60.0
    static let defaultMaxRetries = 3
    static let refreshTaskIdentifier = "com.example.SimpleBrowser.autobackup.refresh"
    static let processingTaskIdentifier = "com.example.SimpleBrowser.autobackup.processing"

    private static let serverSecretAccount = "openlist_password_or_token"
    private static let backupEncryptionPasswordAccount = "openlist_backup_encryption_password"

    typealias BackupDataGenerator = (_ encryptionPassword: String?, _ completion: @escaping (Result<(fileName: String, data: Data), Error>) -> Void) -> Void

    private let lock = NSLock()
    private let configFileURL: URL
    private let credentialStore: BackupCredentialStoring
    private let client: OpenListClient
    private let retryDelay: TimeInterval
    private let maxAutomaticRetries: Int
    private let enableBackgroundTasks: Bool
    private let backupDataGenerator: BackupDataGenerator
    private let appNameProvider: () -> String
    private let nowProvider: () -> Date

    private var config: OpenListBackupConfig
    private var isUploading = false
    private var pendingRetryDate: Date?
    private var retryAttemptCount = 0
    private var scheduleTimer: Timer?
    private var retryTimer: Timer?
    private var hasStarted = false
    private var pathMonitor: NWPathMonitor?
    private var wasNetworkSatisfied: Bool?
    private var activeBackgroundTaskID: UIBackgroundTaskIdentifier = .invalid
    private var manualCompletionHandlers: [(Result<String, Error>) -> Void] = []

    convenience init() {
        let fm = FileManager.default
        let baseDir = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? fm.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let dir = baseDir.appendingPathComponent("SimpleBrowser", isDirectory: true)
        if !fm.fileExists(atPath: dir.path) {
            try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        let legacyService = (Bundle.main.bundleIdentifier ?? "com.example.SimpleBrowser") + ".OpenListBackup"
        self.init(
            configFileURL: dir.appendingPathComponent("auto_backup_config_v1.json"),
            credentialStore: SandboxCredentialStore(
                fileURL: dir.appendingPathComponent("auto_backup_credentials_v1.json"),
                legacyKeychainService: legacyService,
                legacyAccounts: [Self.serverSecretAccount, Self.backupEncryptionPasswordAccount]
            ),
            client: OpenListClient(),
            retryDelay: Self.defaultRetryDelay,
            maxAutomaticRetries: Self.defaultMaxRetries,
            enableBackgroundTasks: true,
            backupDataGenerator: { password, completion in
                BackupManager.shared.generateBackupData(encryptionPassword: password, completion: completion)
            },
            appNameProvider: { BackupManager.shared.currentApplicationName() },
            nowProvider: { Date() }
        )
    }

    init(
        configFileURL: URL,
        credentialStore: BackupCredentialStoring,
        client: OpenListClient,
        retryDelay: TimeInterval = AutoBackupManager.defaultRetryDelay,
        maxAutomaticRetries: Int = AutoBackupManager.defaultMaxRetries,
        enableBackgroundTasks: Bool = false,
        backupDataGenerator: @escaping BackupDataGenerator,
        appNameProvider: @escaping () -> String = { BackupManager.shared.currentApplicationName() },
        nowProvider: @escaping () -> Date = { Date() }
    ) {
        self.configFileURL = configFileURL
        self.credentialStore = credentialStore
        self.client = client
        self.retryDelay = retryDelay
        self.maxAutomaticRetries = max(1, maxAutomaticRetries)
        self.enableBackgroundTasks = enableBackgroundTasks
        self.backupDataGenerator = backupDataGenerator
        self.appNameProvider = appNameProvider
        self.nowProvider = nowProvider
        var loaded = Self.loadConfig(from: configFileURL)
        if loaded.backupCode.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            loaded.backupCode = OpenListBackupConfig.generateRandomCode()
            self.config = loaded
            saveConfigLocked()
        } else {
            self.config = loaded
        }
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
        scheduleTimer?.invalidate()
        retryTimer?.invalidate()
        pathMonitor?.cancel()
    }

    private static func loadConfig(from url: URL) -> OpenListBackupConfig {
        guard let data = try? Data(contentsOf: url) else {
            return .defaultConfig()
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return (try? decoder.decode(OpenListBackupConfig.self, from: data)) ?? .defaultConfig()
    }

    private func saveConfigLocked() {
        let dir = configFileURL.deletingLastPathComponent()
        if !FileManager.default.fileExists(atPath: dir.path) {
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        guard let data = try? encoder.encode(config) else { return }
        try? data.write(to: configFileURL, options: .atomic)
    }

    var currentConfig: OpenListBackupConfig {
        lock.lock()
        defer { lock.unlock() }
        return config
    }

    var currentBackupFileName: String {
        lock.lock()
        let code = config.backupCode
        lock.unlock()
        return OpenListBackupConfig.makeBackupFileName(appName: appNameProvider(), code: code)
    }

    var currentServerSecret: String {
        credentialStore.loadSecret(forAccount: Self.serverSecretAccount)
    }

    var currentBackupEncryptionPassword: String {
        credentialStore.loadSecret(forAccount: Self.backupEncryptionPasswordAccount)
    }

    var statusSnapshot: AutoBackupStatusSnapshot {
        lock.lock()
        defer { lock.unlock() }
        return makeSnapshotLocked()
    }

    private func makeSnapshotLocked() -> AutoBackupStatusSnapshot {
        let nextScheduledDate = computeNextScheduledDateLocked()
        return AutoBackupStatusSnapshot(
            config: config,
            isUploading: isUploading,
            nextScheduledDate: nextScheduledDate,
            pendingRetryDate: pendingRetryDate,
            retryAttemptCount: retryAttemptCount,
            isWaitingForRetry: pendingRetryDate != nil
        )
    }

    private func computeNextScheduledDateLocked() -> Date? {
        guard config.isEnabled else { return nil }
        if let retryDate = pendingRetryDate {
            return retryDate
        }
        guard let lastSuccess = config.lastSuccessDate else {
            return nowProvider()
        }
        return lastSuccess.addingTimeInterval(TimeInterval(config.intervalHours) * 3600.0)
    }

    private func postStatusChanged() {
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            NotificationCenter.default.post(name: Self.statusDidChangeNotification, object: self)
        }
    }

    func start() {
        lock.lock()
        if hasStarted {
            lock.unlock()
            return
        }
        hasStarted = true
        lock.unlock()

        if enableBackgroundTasks {
            registerBackgroundTasksIfPermitted()
            startNetworkMonitor()
        }

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleAppDidBecomeActive),
            name: UIApplication.didBecomeActiveNotification,
            object: nil
        )

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleAppDidEnterBackground),
            name: UIApplication.didEnterBackgroundNotification,
            object: nil
        )

        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { [weak self] in
            self?.evaluateScheduleIfNeeded()
        }
    }

    private func registerBackgroundTasksIfPermitted() {
        guard #available(iOS 13.0, *) else { return }
        let permitted = (Bundle.main.object(forInfoDictionaryKey: "BGTaskSchedulerPermittedIdentifiers") as? [String]) ?? []

        if permitted.contains(Self.refreshTaskIdentifier) {
            BGTaskScheduler.shared.register(forTaskWithIdentifier: Self.refreshTaskIdentifier, using: nil) { [weak self] task in
                guard let refreshTask = task as? BGAppRefreshTask else {
                    task.setTaskCompleted(success: false)
                    return
                }
                self?.handleBackgroundTask(refreshTask)
            }
        }

        if permitted.contains(Self.processingTaskIdentifier) {
            BGTaskScheduler.shared.register(forTaskWithIdentifier: Self.processingTaskIdentifier, using: nil) { [weak self] task in
                guard let processingTask = task as? BGProcessingTask else {
                    task.setTaskCompleted(success: false)
                    return
                }
                self?.handleBackgroundTask(processingTask)
            }
        }
    }

    @available(iOS 13.0, *)
    private func handleBackgroundTask(_ task: BGTask) {
        scheduleBackgroundTasksIfNeeded()

        task.expirationHandler = { [weak self] in
            self?.postStatusChanged()
        }

        let cfg = currentConfig
        guard cfg.isEnabled, OpenListClient.normalizeServerURL(cfg.serverURL) != nil else {
            task.setTaskCompleted(success: true)
            return
        }

        let dueDate = statusSnapshot.nextScheduledDate ?? nowProvider()
        guard nowProvider() >= dueDate else {
            task.setTaskCompleted(success: true)
            return
        }

        triggerUploadInternal(isManual: false, overrideConfig: nil, overrideSecret: nil, overrideBackupPassword: nil) { result in
            switch result {
            case .success:
                task.setTaskCompleted(success: true)
            case .failure:
                task.setTaskCompleted(success: false)
            }
        }
    }

    private func scheduleBackgroundTasksIfNeeded() {
        guard enableBackgroundTasks else { return }
        guard #available(iOS 13.0, *) else { return }
        let permitted = (Bundle.main.object(forInfoDictionaryKey: "BGTaskSchedulerPermittedIdentifiers") as? [String]) ?? []

        guard let targetDate = statusSnapshot.nextScheduledDate else {
            if permitted.contains(Self.refreshTaskIdentifier) {
                BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: Self.refreshTaskIdentifier)
            }
            if permitted.contains(Self.processingTaskIdentifier) {
                BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: Self.processingTaskIdentifier)
            }
            return
        }

        let beginDate = max(targetDate, nowProvider().addingTimeInterval(15))

        if permitted.contains(Self.refreshTaskIdentifier) {
            let request = BGAppRefreshTaskRequest(identifier: Self.refreshTaskIdentifier)
            request.earliestBeginDate = beginDate
            try? BGTaskScheduler.shared.submit(request)
        }

        if permitted.contains(Self.processingTaskIdentifier) {
            let request = BGProcessingTaskRequest(identifier: Self.processingTaskIdentifier)
            request.requiresNetworkConnectivity = true
            request.requiresExternalPower = false
            request.earliestBeginDate = beginDate
            try? BGTaskScheduler.shared.submit(request)
        }
    }

    private func startNetworkMonitor() {
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
            guard let self = self else { return }
            let satisfied = path.status == .satisfied
            self.lock.lock()
            let previous = self.wasNetworkSatisfied
            self.wasNetworkSatisfied = satisfied
            let hasError = self.config.lastErrorMessage != nil
            let enabled = self.config.isEnabled
            if previous == false && satisfied && enabled && hasError {
                self.retryAttemptCount = 0
            }
            self.lock.unlock()

            if previous == false && satisfied && enabled && hasError {
                DispatchQueue.main.async {
                    self.evaluateScheduleIfNeeded()
                }
            }
        }
        monitor.start(queue: DispatchQueue(label: "SimpleBrowser.AutoBackupNetworkMonitor"))
        pathMonitor = monitor
    }

    @objc private func handleAppDidBecomeActive() {
        evaluateScheduleIfNeeded()
    }

    @objc private func handleAppDidEnterBackground() {
        scheduleBackgroundTasksIfNeeded()
        lock.lock()
        let uploading = isUploading
        let hasRetry = pendingRetryDate != nil
        lock.unlock()
        if uploading || hasRetry {
            beginBackgroundProtectionIfNeeded()
        }
    }

    private func beginBackgroundProtectionIfNeeded() {
        guard enableBackgroundTasks else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            guard self.activeBackgroundTaskID == .invalid else { return }
            self.activeBackgroundTaskID = UIApplication.shared.beginBackgroundTask(withName: "OpenListAutoBackup") { [weak self] in
                self?.endBackgroundProtectionIfNeeded()
            }
        }
    }

    private func endBackgroundProtectionIfNeeded() {
        guard enableBackgroundTasks else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            if self.activeBackgroundTaskID != .invalid {
                UIApplication.shared.endBackgroundTask(self.activeBackgroundTaskID)
                self.activeBackgroundTaskID = .invalid
            }
        }
    }

    func updateConfiguration(
        isEnabled: Bool,
        serverURL: String,
        username: String,
        passwordOrToken: String,
        remoteDirectory: String,
        intervalHours: Int,
        backupPassword: String,
        triggerIfDue: Bool = true
    ) {
        let clampedInterval = min(max(intervalHours, 1), 8760)
        let cleanServer = serverURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanUser = username.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanSecret = passwordOrToken.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedDir = OpenListClient.normalizeRemoteDirectory(remoteDirectory)
        let previousSecret = currentServerSecret

        credentialStore.saveSecret(cleanSecret, forAccount: Self.serverSecretAccount)
        credentialStore.saveSecret(backupPassword, forAccount: Self.backupEncryptionPasswordAccount)

        lock.lock()
        let endpointChanged = config.serverURL != cleanServer ||
            config.username != cleanUser ||
            previousSecret != cleanSecret ||
            config.remoteDirectory != normalizedDir
        config.isEnabled = isEnabled
        config.serverURL = cleanServer
        config.username = cleanUser
        config.remoteDirectory = normalizedDir
        config.intervalHours = clampedInterval
        if endpointChanged {
            config.lastErrorMessage = nil
            pendingRetryDate = nil
            retryAttemptCount = 0
        } else if !isEnabled {
            pendingRetryDate = nil
            retryAttemptCount = 0
        }
        saveConfigLocked()
        lock.unlock()

        if endpointChanged, let url = OpenListClient.normalizeServerURL(cleanServer) {
            client.clearCachedToken(
                baseURL: url,
                username: cleanUser,
                passwordOrToken: cleanSecret
            )
        }

        DispatchQueue.main.async { [weak self] in
            self?.cancelTimersOnMainThread()
            self?.postStatusChanged()
            self?.scheduleBackgroundTasksIfNeeded()
            if triggerIfDue && isEnabled {
                self?.evaluateScheduleIfNeeded()
            }
        }
    }

    func exportTransferString(
        overrideConfig: OpenListBackupConfig? = nil,
        passwordOrToken: String? = nil,
        backupPassword: String? = nil
    ) throws -> String {
        let effectiveConfig = overrideConfig ?? currentConfig
        let effectiveSecret = passwordOrToken ?? currentServerSecret
        let effectiveBackupPassword = backupPassword ?? currentBackupEncryptionPassword
        let payload = OpenListBackupTransferPayload(
            isEnabled: effectiveConfig.isEnabled,
            serverURL: effectiveConfig.serverURL,
            username: effectiveConfig.username,
            passwordOrToken: effectiveSecret,
            remoteDirectory: effectiveConfig.remoteDirectory,
            intervalHours: effectiveConfig.intervalHours,
            backupPassword: effectiveBackupPassword
        )
        return try payload.encodeToTransferString()
    }

    @discardableResult
    func importTransferString(
        _ rawText: String,
        triggerIfDue: Bool = true
    ) throws -> OpenListBackupTransferPayload {
        let payload = try OpenListBackupTransferPayload.decode(from: rawText)
        updateConfiguration(
            isEnabled: payload.isEnabled,
            serverURL: payload.serverURL,
            username: payload.username,
            passwordOrToken: payload.passwordOrToken,
            remoteDirectory: payload.remoteDirectory,
            intervalHours: payload.intervalHours,
            backupPassword: payload.backupPassword,
            triggerIfDue: triggerIfDue
        )
        return payload
    }

    func testConnection(
        serverURL: String,
        username: String,
        passwordOrToken: String,
        remoteDirectory: String,
        completion: @escaping (Result<String, Error>) -> Void
    ) {
        client.testConnection(
            serverURLString: serverURL,
            username: username,
            passwordOrToken: passwordOrToken,
            remoteDirectory: remoteDirectory
        ) { result in
            DispatchQueue.main.async {
                completion(result)
            }
        }
    }

    func triggerManualBackup(
        overrideConfig: OpenListBackupConfig? = nil,
        passwordOrToken: String? = nil,
        backupPassword: String? = nil,
        completion: ((Result<String, Error>) -> Void)? = nil
    ) {
        if let overrideConfig = overrideConfig {
            let cleanSecret = (passwordOrToken ?? currentServerSecret).trimmingCharacters(in: .whitespacesAndNewlines)
            let effectiveBackupPassword = backupPassword ?? currentBackupEncryptionPassword
            updateConfiguration(
                isEnabled: overrideConfig.isEnabled,
                serverURL: overrideConfig.serverURL,
                username: overrideConfig.username,
                passwordOrToken: cleanSecret,
                remoteDirectory: overrideConfig.remoteDirectory,
                intervalHours: overrideConfig.intervalHours,
                backupPassword: effectiveBackupPassword,
                triggerIfDue: false
            )
        }

        triggerUploadInternal(
            isManual: true,
            overrideConfig: nil,
            overrideSecret: nil,
            overrideBackupPassword: nil,
            completion: completion
        )
    }

    func evaluateScheduleIfNeeded() {
        let evaluateWork = { [weak self] in
            guard let self = self else { return }
            self.lock.lock()
            let isCurrentlyUploading = self.isUploading
            let enabled = self.config.isEnabled
            let server = self.config.serverURL
            let retryDate = self.pendingRetryDate
            let nextDate = self.computeNextScheduledDateLocked()
            self.lock.unlock()

            guard !isCurrentlyUploading else { return }

            if let retryDate = retryDate {
                let remaining = retryDate.timeIntervalSince(self.nowProvider())
                if remaining <= 0 {
                    self.triggerUploadInternal(isManual: false, overrideConfig: nil, overrideSecret: nil, overrideBackupPassword: nil, completion: nil)
                } else {
                    self.scheduleRetryTimerOnMainThread(delay: remaining)
                }
                return
            }

            guard enabled, OpenListClient.normalizeServerURL(server) != nil, let targetDate = nextDate else {
                self.cancelTimersOnMainThread()
                self.scheduleBackgroundTasksIfNeeded()
                return
            }

            let delay = targetDate.timeIntervalSince(self.nowProvider())
            if delay <= 0 {
                self.triggerUploadInternal(isManual: false, overrideConfig: nil, overrideSecret: nil, overrideBackupPassword: nil, completion: nil)
            } else {
                self.scheduleRegularTimerOnMainThread(delay: delay)
                self.scheduleBackgroundTasksIfNeeded()
            }
        }

        if Thread.isMainThread {
            evaluateWork()
        } else {
            DispatchQueue.main.async(execute: evaluateWork)
        }
    }

    private func triggerUploadInternal(
        isManual: Bool,
        overrideConfig: OpenListBackupConfig?,
        overrideSecret: String?,
        overrideBackupPassword: String?,
        completion: ((Result<String, Error>) -> Void)?
    ) {
        lock.lock()
        if isUploading {
            if let completion = completion {
                manualCompletionHandlers.append(completion)
            }
            lock.unlock()
            return
        }

        if config.backupCode.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            config.backupCode = OpenListBackupConfig.generateRandomCode()
            saveConfigLocked()
        }

        let effectiveConfig = overrideConfig ?? config
        let candidateCode = effectiveConfig.backupCode.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveCode = candidateCode.isEmpty ? config.backupCode : candidateCode
        let targetFileName = OpenListBackupConfig.makeBackupFileName(appName: appNameProvider(), code: effectiveCode)
        let effectiveSecret = overrideSecret ?? currentServerSecret
        let effectiveEncryptionPassword = overrideBackupPassword ?? currentBackupEncryptionPassword

        guard OpenListClient.normalizeServerURL(effectiveConfig.serverURL) != nil else {
            let err = OpenListClientError.invalidServerURL
            if isManual {
                config.lastAttemptDate = nowProvider()
                config.lastErrorMessage = err.localizedDescription
                saveConfigLocked()
            }
            lock.unlock()
            postStatusChanged()
            DispatchQueue.main.async {
                completion?(.failure(err))
            }
            return
        }

        isUploading = true
        pendingRetryDate = nil
        if isManual {
            retryAttemptCount = 0
        }
        if let completion = completion {
            manualCompletionHandlers.append(completion)
        }
        lock.unlock()

        DispatchQueue.main.async { [weak self] in
            self?.cancelTimersOnMainThread()
        }
        beginBackgroundProtectionIfNeeded()
        postStatusChanged()

        backupDataGenerator(effectiveEncryptionPassword.isEmpty ? nil : effectiveEncryptionPassword) { [weak self] packResult in
            guard let self = self else { return }
            switch packResult {
            case .failure(let error):
                self.finishUploadAttempt(with: .failure(error), fileName: nil)
            case .success(let payload):
                self.client.uploadFile(
                    data: payload.data,
                    fileName: targetFileName,
                    serverURLString: effectiveConfig.serverURL,
                    username: effectiveConfig.username,
                    passwordOrToken: effectiveSecret,
                    remoteDirectory: effectiveConfig.remoteDirectory
                ) { [weak self] uploadResult in
                    self?.finishUploadAttempt(with: uploadResult, fileName: targetFileName)
                }
            }
        }
    }

    private func finishUploadAttempt(with result: Result<String, Error>, fileName: String?) {
        let now = nowProvider()

        lock.lock()
        isUploading = false
        let callbacks = manualCompletionHandlers
        manualCompletionHandlers.removeAll()

        switch result {
        case .success:
            config.lastSuccessDate = now
            config.lastAttemptDate = now
            config.lastErrorMessage = nil
            if let fileName = fileName {
                config.lastUploadedFileName = fileName
            }
            pendingRetryDate = nil
            retryAttemptCount = 0
            saveConfigLocked()
            let nextRegularDelay = config.isEnabled ? TimeInterval(config.intervalHours) * 3600.0 : nil
            lock.unlock()

            DispatchQueue.main.async { [weak self] in
                guard let self = self else { return }
                self.cancelTimersOnMainThread()
                if let delay = nextRegularDelay {
                    self.scheduleRegularTimerOnMainThread(delay: delay)
                }
                self.scheduleBackgroundTasksIfNeeded()
                self.endBackgroundProtectionIfNeeded()
                self.postStatusChanged()
                for callback in callbacks {
                    callback(result)
                }
            }

        case .failure(let error):
            config.lastAttemptDate = now
            config.lastErrorMessage = error.localizedDescription

            let allowedRetries: Int
            if let openListError = error as? OpenListClientError, openListError.isAuthenticationOrPermissionError {
                allowedRetries = 1
            } else {
                allowedRetries = maxAutomaticRetries
            }

            let shouldScheduleRetry = retryAttemptCount < allowedRetries
            if shouldScheduleRetry {
                retryAttemptCount += 1
                pendingRetryDate = now.addingTimeInterval(retryDelay)
            } else {
                pendingRetryDate = nil
            }
            saveConfigLocked()
            let scheduledDelay = shouldScheduleRetry ? retryDelay : nil
            let regularDelay = (!shouldScheduleRetry && config.isEnabled) ? TimeInterval(config.intervalHours) * 3600.0 : nil
            lock.unlock()

            DispatchQueue.main.async { [weak self] in
                guard let self = self else { return }
                self.cancelTimersOnMainThread()
                if let retryDelay = scheduledDelay {
                    self.scheduleRetryTimerOnMainThread(delay: retryDelay)
                } else {
                    if let regularDelay = regularDelay {
                        self.scheduleRegularTimerOnMainThread(delay: regularDelay)
                    }
                    self.endBackgroundProtectionIfNeeded()
                }
                self.scheduleBackgroundTasksIfNeeded()
                self.postStatusChanged()
                for callback in callbacks {
                    callback(result)
                }
            }
        }
    }

    private func cancelTimersOnMainThread() {
        scheduleTimer?.invalidate()
        scheduleTimer = nil
        retryTimer?.invalidate()
        retryTimer = nil
    }

    private func scheduleRegularTimerOnMainThread(delay: TimeInterval) {
        scheduleTimer?.invalidate()
        let safeDelay = max(1.0, delay)
        scheduleTimer = Timer.scheduledTimer(withTimeInterval: safeDelay, repeats: false) { [weak self] _ in
            self?.evaluateScheduleIfNeeded()
        }
    }

    private func scheduleRetryTimerOnMainThread(delay: TimeInterval) {
        retryTimer?.invalidate()
        let safeDelay = max(0.05, delay)
        retryTimer = Timer.scheduledTimer(withTimeInterval: safeDelay, repeats: false) { [weak self] _ in
            self?.triggerUploadInternal(isManual: false, overrideConfig: nil, overrideSecret: nil, overrideBackupPassword: nil, completion: nil)
        }
    }
}
