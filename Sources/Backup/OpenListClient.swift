import Foundation

private final class OpenListTrustSessionDelegate: NSObject, URLSessionDelegate {
    func urlSession(
        _ session: URLSession,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        if challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
           let serverTrust = challenge.protectionSpace.serverTrust {
            let host = challenge.protectionSpace.host.lowercased()
            if CertificateTrustStore.shared.isHostTrusted(host) {
                completionHandler(.useCredential, URLCredential(trust: serverTrust))
                return
            }
        }
        completionHandler(.performDefaultHandling, nil)
    }
}

final class OpenListClient {
    private static let trustDelegate = OpenListTrustSessionDelegate()
    private let session: URLSession
    private let tokenLock = NSLock()
    private var cachedTokens: [String: String] = [:]

    private static let pathHeaderAllowedCharacters = CharacterSet(
        charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~/"
    )

    init(session: URLSession? = nil) {
        if let session = session {
            self.session = session
        } else {
            let configuration = URLSessionConfiguration.default
            configuration.timeoutIntervalForRequest = 30
            configuration.timeoutIntervalForResource = 120
            configuration.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
            configuration.waitsForConnectivity = false
            configuration.allowsCellularAccess = true
            configuration.allowsExpensiveNetworkAccess = true
            configuration.allowsConstrainedNetworkAccess = true
            self.session = URLSession(configuration: configuration, delegate: Self.trustDelegate, delegateQueue: nil)
        }
    }

    static func normalizeServerURL(_ raw: String) -> URL? {
        var trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        if !trimmed.contains("://") {
            let lower = trimmed.lowercased()
            let hostPart = lower.components(separatedBy: "/").first?.components(separatedBy: ":").first ?? ""
            let isLocalOrIP = isIPv4Host(hostPart) ||
                hostPart == "localhost" ||
                hostPart.hasSuffix(".local") ||
                hostPart == "::1" ||
                hostPart == "[::1]" ||
                lower.contains(":")
            trimmed = (isLocalOrIP ? "http://" : "https://") + trimmed
        }

        while trimmed.hasSuffix("/") && trimmed.count > "https://".count {
            trimmed.removeLast()
        }

        guard let components = URLComponents(string: trimmed),
              let scheme = components.scheme?.lowercased(),
              (scheme == "http" || scheme == "https"),
              let host = components.host,
              !host.isEmpty else {
            return nil
        }

        return components.url
    }

    private static func isIPv4Host(_ host: String) -> Bool {
        let parts = host.split(separator: ".")
        guard parts.count == 4 else { return false }
        for part in parts {
            guard let value = Int(part), value >= 0, value <= 255 else { return false }
        }
        return true
    }

    static func detectProtocolMode(for serverURL: URL) -> OpenListUploadProtocolMode {
        let path = serverURL.path.lowercased()
        if path == "/dav" || path.hasSuffix("/dav") || path.contains("/dav/") {
            return .webDAV
        }
        return .openListAPI
    }

    static func normalizeRemoteDirectory(_ raw: String) -> String {
        let replaced = raw
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "\\", with: "/")
        let components = replaced.split(separator: "/").map(String.init).filter { !$0.isEmpty && $0 != "." }
        if components.isEmpty {
            return "/"
        }
        return "/" + components.joined(separator: "/")
    }

    static func fullRemoteFilePath(directory: String, fileName: String) -> String {
        let normalizedDir = normalizeRemoteDirectory(directory)
        let cleanFileName = (fileName as NSString).lastPathComponent.trimmingCharacters(in: .whitespacesAndNewlines)
        if normalizedDir == "/" {
            return "/\(cleanFileName)"
        }
        return "\(normalizedDir)/\(cleanFileName)"
    }

    static func encodeOpenListPathHeader(_ path: String) -> String {
        let normalized = path.hasPrefix("/") ? path : "/\(path)"
        return normalized.addingPercentEncoding(withAllowedCharacters: pathHeaderAllowedCharacters) ?? normalized
    }

    private func endpointURL(base: URL, components pathComponents: [String]) -> URL {
        var result = base
        for component in pathComponents {
            result.appendPathComponent(component)
        }
        return result
    }

    private func tokenCacheKey(baseURL: URL, username: String, passwordOrToken: String) -> String {
        "\(baseURL.absoluteString)|\(username)|\(passwordOrToken.hashValue)"
    }

    func clearCachedToken(baseURL: URL, username: String, passwordOrToken: String) {
        let key = tokenCacheKey(baseURL: baseURL, username: username, passwordOrToken: passwordOrToken)
        tokenLock.lock()
        cachedTokens.removeValue(forKey: key)
        tokenLock.unlock()
    }

    func testConnection(
        serverURLString: String,
        username: String,
        passwordOrToken: String,
        remoteDirectory: String,
        completion: @escaping (Result<String, Error>) -> Void
    ) {
        guard let baseURL = Self.normalizeServerURL(serverURLString) else {
            completion(.failure(OpenListClientError.invalidServerURL))
            return
        }

        let cleanUsername = username.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanSecret = passwordOrToken.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedDir = Self.normalizeRemoteDirectory(remoteDirectory)

        if Self.detectProtocolMode(for: baseURL) == .webDAV {
            testWebDAVConnection(
                baseURL: baseURL,
                username: cleanUsername,
                secret: cleanSecret,
                remoteDirectory: normalizedDir,
                completion: completion
            )
            return
        }

        guard !cleanSecret.isEmpty else {
            completion(.failure(OpenListClientError.missingCredentials))
            return
        }

        authenticateOpenListAPI(
            baseURL: baseURL,
            username: cleanUsername,
            secret: cleanSecret,
            forceRefresh: true
        ) { [weak self] authResult in
            guard let self = self else { return }
            switch authResult {
            case .failure(let error):
                completion(.failure(error))
            case .success(let token):
                self.verifyCurrentUser(baseURL: baseURL, token: token) { userResult in
                    switch userResult {
                    case .failure(let error):
                        completion(.failure(error))
                    case .success(let resolvedUsername):
                        self.checkOpenListDirectory(baseURL: baseURL, token: token, path: normalizedDir) { dirResult in
                            switch dirResult {
                            case .success(let exists):
                                if exists {
                                    completion(.success("连接成功，当前账号 \(resolvedUsername)，目标目录已就绪"))
                                } else {
                                    completion(.success("连接成功，当前账号 \(resolvedUsername)，目标目录将在上传时自动创建"))
                                }
                            case .failure(let error):
                                if case OpenListClientError.targetPathIsNotDirectory = error {
                                    completion(.failure(error))
                                } else if case OpenListClientError.storageNotFound = error {
                                    completion(.failure(error))
                                } else {
                                    completion(.success("连接成功，当前账号 \(resolvedUsername)"))
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    func uploadFile(
        data: Data,
        fileName: String,
        serverURLString: String,
        username: String,
        passwordOrToken: String,
        remoteDirectory: String,
        completion: @escaping (Result<String, Error>) -> Void
    ) {
        guard let baseURL = Self.normalizeServerURL(serverURLString) else {
            completion(.failure(OpenListClientError.invalidServerURL))
            return
        }

        let cleanUsername = username.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanSecret = passwordOrToken.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedDir = Self.normalizeRemoteDirectory(remoteDirectory)
        let fullPath = Self.fullRemoteFilePath(directory: normalizedDir, fileName: fileName)

        if Self.detectProtocolMode(for: baseURL) == .webDAV {
            uploadViaWebDAV(
                data: data,
                baseURL: baseURL,
                username: cleanUsername,
                secret: cleanSecret,
                normalizedDirectory: normalizedDir,
                fullPath: fullPath,
                completion: completion
            )
            return
        }

        guard !cleanSecret.isEmpty else {
            completion(.failure(OpenListClientError.missingCredentials))
            return
        }

        performOpenListAPIUpload(
            data: data,
            baseURL: baseURL,
            username: cleanUsername,
            secret: cleanSecret,
            normalizedDirectory: normalizedDir,
            fullPath: fullPath,
            allowTokenRetry: !cleanUsername.isEmpty,
            skipDirectoryCheck: false,
            completion: completion
        )
    }

    private func performOpenListAPIUpload(
        data: Data,
        baseURL: URL,
        username: String,
        secret: String,
        normalizedDirectory: String,
        fullPath: String,
        allowTokenRetry: Bool,
        skipDirectoryCheck: Bool,
        completion: @escaping (Result<String, Error>) -> Void
    ) {
        authenticateOpenListAPI(
            baseURL: baseURL,
            username: username,
            secret: secret,
            forceRefresh: false
        ) { [weak self] authResult in
            guard let self = self else { return }
            switch authResult {
            case .failure(let error):
                completion(.failure(error))
            case .success(let token):
                let uploadStep: () -> Void = {
                    self.putOpenListFile(
                        data: data,
                        baseURL: baseURL,
                        token: token,
                        fullPath: fullPath
                    ) { putResult in
                        switch putResult {
                        case .success:
                            completion(.success(fullPath))
                        case .failure(let error):
                            if allowTokenRetry, self.isUnauthorizedAPIError(error) {
                                self.clearCachedToken(baseURL: baseURL, username: username, passwordOrToken: secret)
                                self.performOpenListAPIUpload(
                                    data: data,
                                    baseURL: baseURL,
                                    username: username,
                                    secret: secret,
                                    normalizedDirectory: normalizedDirectory,
                                    fullPath: fullPath,
                                    allowTokenRetry: false,
                                    skipDirectoryCheck: true,
                                    completion: completion
                                )
                                return
                            }
                            completion(.failure(error))
                        }
                    }
                }

                if skipDirectoryCheck {
                    uploadStep()
                    return
                }

                self.ensureOpenListDirectory(
                    baseURL: baseURL,
                    token: token,
                    directory: normalizedDirectory
                ) { dirResult in
                    switch dirResult {
                    case .failure(let error):
                        if allowTokenRetry, self.isUnauthorizedAPIError(error) {
                            self.clearCachedToken(baseURL: baseURL, username: username, passwordOrToken: secret)
                            self.performOpenListAPIUpload(
                                data: data,
                                baseURL: baseURL,
                                username: username,
                                secret: secret,
                                normalizedDirectory: normalizedDirectory,
                                fullPath: fullPath,
                                allowTokenRetry: false,
                                skipDirectoryCheck: false,
                                completion: completion
                            )
                            return
                        }
                        completion(.failure(error))
                    case .success:
                        uploadStep()
                    }
                }
            }
        }
    }

    private func isUnauthorizedAPIError(_ error: Error) -> Bool {
        if case OpenListClientError.apiError(let code, _) = error {
            return code == 401
        }
        if case OpenListClientError.httpError(let statusCode, _) = error {
            return statusCode == 401
        }
        if case OpenListClientError.authenticationFailed(let statusCode, _) = error {
            return statusCode == 401
        }
        return false
    }

    private func authenticateOpenListAPI(
        baseURL: URL,
        username: String,
        secret: String,
        forceRefresh: Bool,
        completion: @escaping (Result<String, Error>) -> Void
    ) {
        if username.isEmpty {
            completion(.success(secret))
            return
        }

        let cacheKey = tokenCacheKey(baseURL: baseURL, username: username, passwordOrToken: secret)
        if !forceRefresh {
            tokenLock.lock()
            let existing = cachedTokens[cacheKey]
            tokenLock.unlock()
            if let existing = existing, !existing.isEmpty {
                completion(.success(existing))
                return
            }
        }

        let loginURL = endpointURL(base: baseURL, components: ["api", "auth", "login"])
        var request = URLRequest(url: loginURL)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")

        let payload: [String: String] = [
            "username": username,
            "password": secret
        ]
        request.httpBody = try? JSONSerialization.data(withJSONObject: payload, options: [])

        session.dataTask(with: request) { [weak self] data, response, error in
            guard let self = self else { return }
            if let error = error {
                completion(.failure(error))
                return
            }

            let parsed = self.parseOpenListAPIResponse(data: data, response: response)
            switch parsed {
            case .success(let json):
                if let dataObj = json["data"] as? [String: Any],
                   let token = dataObj["token"] as? String,
                   !token.isEmpty {
                    self.tokenLock.lock()
                    self.cachedTokens[cacheKey] = token
                    self.tokenLock.unlock()
                    completion(.success(token))
                } else {
                    completion(.failure(OpenListClientError.invalidResponse))
                }
            case .failure(let apiError):
                if case OpenListClientError.apiError(let code, let message) = apiError {
                    if code == 402 {
                        completion(.failure(OpenListClientError.twoFactorRequired))
                    } else if code == 401 || code == 403 || code == 429 {
                        completion(.failure(OpenListClientError.authenticationFailed(statusCode: code, message: message)))
                    } else {
                        completion(.failure(apiError))
                    }
                } else {
                    completion(.failure(apiError))
                }
            }
        }.resume()
    }

    private func verifyCurrentUser(
        baseURL: URL,
        token: String,
        completion: @escaping (Result<String, Error>) -> Void
    ) {
        let meURL = endpointURL(base: baseURL, components: ["api", "me"])
        var request = URLRequest(url: meURL)
        request.httpMethod = "GET"
        request.setValue(token, forHTTPHeaderField: "Authorization")

        session.dataTask(with: request) { [weak self] data, response, error in
            guard let self = self else { return }
            if let error = error {
                completion(.failure(error))
                return
            }
            let parsed = self.parseOpenListAPIResponse(data: data, response: response)
            switch parsed {
            case .success(let json):
                let userObj = json["data"] as? [String: Any]
                let username = (userObj?["username"] as? String) ?? "已登录"
                if let role = userObj?["role"] as? Int, role == 1 {
                    completion(.failure(OpenListClientError.authenticationFailed(statusCode: 401, message: "Token 无效或当前为访客身份")))
                    return
                }
                completion(.success(username))
            case .failure(let error):
                completion(.failure(error))
            }
        }.resume()
    }

    private func checkOpenListDirectory(
        baseURL: URL,
        token: String,
        path: String,
        completion: @escaping (Result<Bool, Error>) -> Void
    ) {
        if path == "/" {
            completion(.success(true))
            return
        }

        let getURL = endpointURL(base: baseURL, components: ["api", "fs", "get"])
        var request = URLRequest(url: getURL)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(token, forHTTPHeaderField: "Authorization")
        request.httpBody = try? JSONSerialization.data(withJSONObject: ["path": path], options: [])

        session.dataTask(with: request) { [weak self] data, response, error in
            guard let self = self else { return }
            if let error = error {
                completion(.failure(error))
                return
            }
            let parsed = self.parseOpenListAPIResponse(data: data, response: response)
            switch parsed {
            case .success(let json):
                if let item = json["data"] as? [String: Any],
                   let isDir = item["is_dir"] as? Bool,
                   !isDir {
                    completion(.failure(OpenListClientError.targetPathIsNotDirectory))
                    return
                }
                completion(.success(true))
            case .failure(let err):
                if let openListErr = err as? OpenListClientError {
                    if openListErr.isAuthenticationOrPermissionError {
                        completion(.failure(err))
                        return
                    }
                    if case .apiError(_, let message) = openListErr,
                       message.lowercased().contains("storage not found") {
                        completion(.failure(OpenListClientError.storageNotFound(path: path)))
                        return
                    }
                }
                completion(.success(false))
            }
        }.resume()
    }

    private func ensureOpenListDirectory(
        baseURL: URL,
        token: String,
        directory: String,
        completion: @escaping (Result<Void, Error>) -> Void
    ) {
        if directory == "/" {
            completion(.success(()))
            return
        }

        checkOpenListDirectory(baseURL: baseURL, token: token, path: directory) { [weak self] checkResult in
            guard let self = self else { return }
            switch checkResult {
            case .success(true):
                completion(.success(()))
            case .failure(let error):
                completion(.failure(error))
            case .success(false):
                let segments = directory.split(separator: "/").map(String.init).filter { !$0.isEmpty }
                var pathsToCreate: [String] = []
                var current = ""
                for segment in segments {
                    current += "/\(segment)"
                    pathsToCreate.append(current)
                }
                self.createOpenListDirectoriesSequentially(
                    baseURL: baseURL,
                    token: token,
                    paths: pathsToCreate,
                    index: 0,
                    completion: completion
                )
            }
        }
    }

    private func createOpenListDirectoriesSequentially(
        baseURL: URL,
        token: String,
        paths: [String],
        index: Int,
        completion: @escaping (Result<Void, Error>) -> Void
    ) {
        guard index < paths.count else {
            completion(.success(()))
            return
        }

        let targetPath = paths[index]
        let mkdirURL = endpointURL(base: baseURL, components: ["api", "fs", "mkdir"])
        var request = URLRequest(url: mkdirURL)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(token, forHTTPHeaderField: "Authorization")
        request.httpBody = try? JSONSerialization.data(withJSONObject: ["path": targetPath], options: [])

        session.dataTask(with: request) { [weak self] data, response, error in
            guard let self = self else { return }
            if let error = error {
                completion(.failure(error))
                return
            }

            let parsed = self.parseOpenListAPIResponse(data: data, response: response)
            switch parsed {
            case .success:
                self.createOpenListDirectoriesSequentially(
                    baseURL: baseURL,
                    token: token,
                    paths: paths,
                    index: index + 1,
                    completion: completion
                )
            case .failure(let err):
                if let openListErr = err as? OpenListClientError, openListErr.isAuthenticationOrPermissionError {
                    completion(.failure(err))
                    return
                }
                self.createOpenListDirectoriesSequentially(
                    baseURL: baseURL,
                    token: token,
                    paths: paths,
                    index: index + 1,
                    completion: completion
                )
            }
        }.resume()
    }

    private func putOpenListFile(
        data: Data,
        baseURL: URL,
        token: String,
        fullPath: String,
        completion: @escaping (Result<Void, Error>) -> Void
    ) {
        let putURL = endpointURL(base: baseURL, components: ["api", "fs", "put"])
        var request = URLRequest(url: putURL)
        request.httpMethod = "PUT"
        request.setValue(token, forHTTPHeaderField: "Authorization")
        request.setValue(Self.encodeOpenListPathHeader(fullPath), forHTTPHeaderField: "File-Path")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("\(data.count)", forHTTPHeaderField: "Content-Length")
        request.setValue("true", forHTTPHeaderField: "Overwrite")
        request.httpBody = data

        session.dataTask(with: request) { [weak self] respData, response, error in
            guard let self = self else { return }
            if let error = error {
                completion(.failure(error))
                return
            }
            let parsed = self.parseOpenListAPIResponse(data: respData, response: response)
            switch parsed {
            case .success:
                completion(.success(()))
            case .failure(let err):
                completion(.failure(err))
            }
        }.resume()
    }

    private func parseOpenListAPIResponse(
        data: Data?,
        response: URLResponse?
    ) -> Result<[String: Any], Error> {
        guard let httpResponse = response as? HTTPURLResponse else {
            return .failure(OpenListClientError.invalidResponse)
        }

        let json = data.flatMap { try? JSONSerialization.jsonObject(with: $0, options: []) as? [String: Any] }

        guard (200...299).contains(httpResponse.statusCode) else {
            let msg = (json?["message"] as? String) ?? HTTPURLResponse.localizedString(forStatusCode: httpResponse.statusCode)
            if httpResponse.statusCode == 401 || httpResponse.statusCode == 403 {
                return .failure(OpenListClientError.authenticationFailed(statusCode: httpResponse.statusCode, message: msg))
            }
            return .failure(OpenListClientError.httpError(statusCode: httpResponse.statusCode, message: msg))
        }

        guard let json = json, let code = json["code"] as? Int else {
            return .failure(OpenListClientError.invalidResponse)
        }

        if code == 200 {
            return .success(json)
        }

        let message = (json["message"] as? String) ?? "OpenList 返回错误"
        return .failure(OpenListClientError.apiError(code: code, message: message))
    }

    private func webDAVAuthorizationHeader(username: String, secret: String) -> String? {
        if !username.isEmpty {
            let raw = "\(username):\(secret)"
            return "Basic " + Data(raw.utf8).base64EncodedString()
        }
        if !secret.isEmpty {
            return "Bearer \(secret)"
        }
        return nil
    }

    private func webDAVURL(baseURL: URL, path: String) -> URL {
        let segments = path.split(separator: "/").map(String.init).filter { !$0.isEmpty }
        var target = baseURL
        for segment in segments {
            target.appendPathComponent(segment)
        }
        return target
    }

    private func testWebDAVConnection(
        baseURL: URL,
        username: String,
        secret: String,
        remoteDirectory: String,
        completion: @escaping (Result<String, Error>) -> Void
    ) {
        let targetURL = webDAVURL(baseURL: baseURL, path: remoteDirectory)
        var request = URLRequest(url: targetURL)
        request.httpMethod = "PROPFIND"
        request.setValue("0", forHTTPHeaderField: "Depth")
        if let authHeader = webDAVAuthorizationHeader(username: username, secret: secret) {
            request.setValue(authHeader, forHTTPHeaderField: "Authorization")
        }

        session.dataTask(with: request) { [weak self] _, response, error in
            if let error = error {
                completion(.failure(error))
                return
            }
            guard let http = response as? HTTPURLResponse else {
                completion(.failure(OpenListClientError.invalidResponse))
                return
            }
            if http.statusCode == 401 || http.statusCode == 403 {
                completion(.failure(OpenListClientError.authenticationFailed(statusCode: http.statusCode, message: "WebDAV 认证或权限校验失败")))
                return
            }
            if (200...299).contains(http.statusCode) || http.statusCode == 207 {
                completion(.success("WebDAV 连接成功，目标目录已就绪"))
                return
            }
            if http.statusCode == 404 {
                self?.probeWebDAVRoot(baseURL: baseURL, username: username, secret: secret, completion: completion)
                return
            }
            completion(.failure(OpenListClientError.httpError(statusCode: http.statusCode, message: "WebDAV 响应异常")))
        }.resume()
    }

    private func probeWebDAVRoot(
        baseURL: URL,
        username: String,
        secret: String,
        completion: @escaping (Result<String, Error>) -> Void
    ) {
        var request = URLRequest(url: baseURL)
        request.httpMethod = "PROPFIND"
        request.setValue("0", forHTTPHeaderField: "Depth")
        if let authHeader = webDAVAuthorizationHeader(username: username, secret: secret) {
            request.setValue(authHeader, forHTTPHeaderField: "Authorization")
        }

        session.dataTask(with: request) { _, response, error in
            if let error = error {
                completion(.failure(error))
                return
            }
            guard let http = response as? HTTPURLResponse else {
                completion(.failure(OpenListClientError.invalidResponse))
                return
            }
            if http.statusCode == 401 || http.statusCode == 403 {
                completion(.failure(OpenListClientError.authenticationFailed(statusCode: http.statusCode, message: "WebDAV 认证或权限校验失败")))
                return
            }
            if (200...299).contains(http.statusCode) || http.statusCode == 207 {
                completion(.success("WebDAV 连接成功，目标目录将在上传时自动创建"))
                return
            }
            completion(.failure(OpenListClientError.httpError(statusCode: http.statusCode, message: "WebDAV 响应异常")))
        }.resume()
    }

    private func uploadViaWebDAV(
        data: Data,
        baseURL: URL,
        username: String,
        secret: String,
        normalizedDirectory: String,
        fullPath: String,
        completion: @escaping (Result<String, Error>) -> Void
    ) {
        let segments = normalizedDirectory.split(separator: "/").map(String.init).filter { !$0.isEmpty }
        var pathsToCreate: [String] = []
        var current = ""
        for segment in segments {
            current += "/\(segment)"
            pathsToCreate.append(current)
        }

        createWebDAVDirectoriesSequentially(
            baseURL: baseURL,
            username: username,
            secret: secret,
            paths: pathsToCreate,
            index: 0
        ) { [weak self] mkResult in
            guard let self = self else { return }
            switch mkResult {
            case .failure(let error):
                completion(.failure(error))
            case .success:
                let fileURL = self.webDAVURL(baseURL: baseURL, path: fullPath)
                var request = URLRequest(url: fileURL)
                request.httpMethod = "PUT"
                request.setValue("application/json", forHTTPHeaderField: "Content-Type")
                request.setValue("\(data.count)", forHTTPHeaderField: "Content-Length")
                if let authHeader = self.webDAVAuthorizationHeader(username: username, secret: secret) {
                    request.setValue(authHeader, forHTTPHeaderField: "Authorization")
                }
                request.httpBody = data

                self.session.dataTask(with: request) { _, response, error in
                    if let error = error {
                        completion(.failure(error))
                        return
                    }
                    guard let http = response as? HTTPURLResponse else {
                        completion(.failure(OpenListClientError.invalidResponse))
                        return
                    }
                    if http.statusCode == 401 || http.statusCode == 403 {
                        completion(.failure(OpenListClientError.authenticationFailed(statusCode: http.statusCode, message: "WebDAV 认证或写入权限不足")))
                        return
                    }
                    if (200...299).contains(http.statusCode) {
                        completion(.success(fullPath))
                        return
                    }
                    completion(.failure(OpenListClientError.httpError(statusCode: http.statusCode, message: "WebDAV 上传失败")))
                }.resume()
            }
        }
    }

    private func createWebDAVDirectoriesSequentially(
        baseURL: URL,
        username: String,
        secret: String,
        paths: [String],
        index: Int,
        completion: @escaping (Result<Void, Error>) -> Void
    ) {
        guard index < paths.count else {
            completion(.success(()))
            return
        }

        let dirURL = webDAVURL(baseURL: baseURL, path: paths[index])
        var request = URLRequest(url: dirURL)
        request.httpMethod = "MKCOL"
        if let authHeader = webDAVAuthorizationHeader(username: username, secret: secret) {
            request.setValue(authHeader, forHTTPHeaderField: "Authorization")
        }

        session.dataTask(with: request) { [weak self] _, response, error in
            guard let self = self else { return }
            if let error = error {
                completion(.failure(error))
                return
            }
            guard let http = response as? HTTPURLResponse else {
                completion(.failure(OpenListClientError.invalidResponse))
                return
            }
            if http.statusCode == 401 || http.statusCode == 403 {
                completion(.failure(OpenListClientError.authenticationFailed(statusCode: http.statusCode, message: "WebDAV 认证或创建目录权限不足")))
                return
            }
            if (200...299).contains(http.statusCode) || http.statusCode == 405 {
                self.createWebDAVDirectoriesSequentially(
                    baseURL: baseURL,
                    username: username,
                    secret: secret,
                    paths: paths,
                    index: index + 1,
                    completion: completion
                )
                return
            }
            completion(.failure(OpenListClientError.httpError(statusCode: http.statusCode, message: "WebDAV 创建目录失败")))
        }.resume()
    }
}
