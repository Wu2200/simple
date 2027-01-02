import XCTest
import CoreImage
import CryptoKit
import UIKit
import WebKit
@testable import SimpleBrowser

private final class MockOpenListURLProtocol: URLProtocol {
    static let lock = NSLock()
    static var requestHandler: ((URLRequest, Data?) throws -> (HTTPURLResponse, Data))?

    override class func canInit(with request: URLRequest) -> Bool {
        true
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        var bodyData = request.httpBody
        if bodyData == nil, let stream = request.httpBodyStream {
            stream.open()
            defer { stream.close() }
            var data = Data()
            let bufferSize = 4096
            let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: bufferSize)
            defer { buffer.deallocate() }
            while stream.hasBytesAvailable {
                let read = stream.read(buffer, maxLength: bufferSize)
                if read <= 0 {
                    break
                }
                data.append(buffer, count: read)
            }
            bodyData = data
        }

        Self.lock.lock()
        let handler = Self.requestHandler
        Self.lock.unlock()

        guard let handler = handler else {
            client?.urlProtocol(self, didFailWithError: NSError(domain: "MockOpenList", code: -1))
            return
        }

        do {
            let (response, data) = try handler(request, bodyData)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}

final class SimpleBrowserTests: XCTestCase {
    private func appendUInt16LE(_ value: UInt16, to data: inout Data) {
        var le = value.littleEndian
        withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
    }

    private func appendUInt32LE(_ value: UInt32, to data: inout Data) {
        var le = value.littleEndian
        withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
    }

    private func buildStoredZip(entries: [(name: String, content: Data)]) -> Data {
        var zipData = Data()
        var centralDirectory = Data()
        var localOffsets: [UInt32] = []

        for entry in entries {
            let nameData = Data(entry.name.utf8)
            let localOffset = UInt32(zipData.count)
            localOffsets.append(localOffset)

            appendUInt32LE(0x04034b50, to: &zipData)
            appendUInt16LE(20, to: &zipData)
            appendUInt16LE(0, to: &zipData)
            appendUInt16LE(0, to: &zipData)
            appendUInt16LE(0, to: &zipData)
            appendUInt16LE(0, to: &zipData)
            appendUInt32LE(0, to: &zipData)
            appendUInt32LE(UInt32(entry.content.count), to: &zipData)
            appendUInt32LE(UInt32(entry.content.count), to: &zipData)
            appendUInt16LE(UInt16(nameData.count), to: &zipData)
            appendUInt16LE(0, to: &zipData)
            zipData.append(nameData)
            zipData.append(entry.content)
        }

        let cdOffset = UInt32(zipData.count)
        for (index, entry) in entries.enumerated() {
            let nameData = Data(entry.name.utf8)
            appendUInt32LE(0x02014b50, to: &centralDirectory)
            appendUInt16LE(20, to: &centralDirectory)
            appendUInt16LE(20, to: &centralDirectory)
            appendUInt16LE(0, to: &centralDirectory)
            appendUInt16LE(0, to: &centralDirectory)
            appendUInt16LE(0, to: &centralDirectory)
            appendUInt16LE(0, to: &centralDirectory)
            appendUInt32LE(0, to: &centralDirectory)
            appendUInt32LE(UInt32(entry.content.count), to: &centralDirectory)
            appendUInt32LE(UInt32(entry.content.count), to: &centralDirectory)
            appendUInt16LE(UInt16(nameData.count), to: &centralDirectory)
            appendUInt16LE(0, to: &centralDirectory)
            appendUInt16LE(0, to: &centralDirectory)
            appendUInt16LE(0, to: &centralDirectory)
            appendUInt16LE(0, to: &centralDirectory)
            appendUInt32LE(0, to: &centralDirectory)
            appendUInt32LE(localOffsets[index], to: &centralDirectory)
            centralDirectory.append(nameData)
        }

        zipData.append(centralDirectory)
        appendUInt32LE(0x06054b50, to: &zipData)
        appendUInt16LE(0, to: &zipData)
        appendUInt16LE(0, to: &zipData)
        appendUInt16LE(UInt16(entries.count), to: &zipData)
        appendUInt16LE(UInt16(entries.count), to: &zipData)
        appendUInt32LE(UInt32(centralDirectory.count), to: &zipData)
        appendUInt32LE(cdOffset, to: &zipData)
        appendUInt16LE(0, to: &zipData)
        return zipData
    }

    private func makeMockOpenListSession() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockOpenListURLProtocol.self]
        return URLSession(configuration: config)
    }

    private func jsonHTTPResponse(url: URL, statusCode: Int = 200, object: [String: Any]) -> (HTTPURLResponse, Data) {
        let data = (try? JSONSerialization.data(withJSONObject: object, options: [])) ?? Data()
        let response = HTTPURLResponse(url: url, statusCode: statusCode, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/json"])!
        return (response, data)
    }

    func testZipExtractorBlocksPathTraversalAndSiblingPrefixBypass() throws {
        let fm = FileManager.default
        let sandbox = fm.temporaryDirectory.appendingPathComponent("ZipTest_\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: sandbox, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: sandbox) }

        let targetDir = sandbox.appendingPathComponent("extract", isDirectory: true)
        let siblingDir = sandbox.appendingPathComponent("extract_evil", isDirectory: true)
        let archiveURL = sandbox.appendingPathComponent("sample.zip")

        let zipData = buildStoredZip(entries: [
            (name: "nested/hello.txt", content: Data("ok".utf8)),
            (name: "../escaped.txt", content: Data("bad1".utf8)),
            (name: "../extract_evil/pwn.txt", content: Data("bad2".utf8)),
            (name: "/abs.txt", content: Data("bad3".utf8))
        ])
        try zipData.write(to: archiveURL)

        try ZipExtractor.unzip(archiveURL: archiveURL, destinationURL: targetDir)

        let extractedFile = targetDir.appendingPathComponent("nested/hello.txt")
        XCTAssertTrue(fm.fileExists(atPath: extractedFile.path))
        XCTAssertEqual(try Data(contentsOf: extractedFile), Data("ok".utf8))
        XCTAssertFalse(fm.fileExists(atPath: sandbox.appendingPathComponent("escaped.txt").path))
        XCTAssertFalse(fm.fileExists(atPath: siblingDir.appendingPathComponent("pwn.txt").path))
        XCTAssertFalse(fm.fileExists(atPath: targetDir.appendingPathComponent("abs.txt").path))
    }

    func testAdBlockRuleParsingAndValidation() {
        let manager = AdBlockManager.shared

        let blockResult = manager.parseRule("||ads.example.com^$script,third-party")
        XCTAssertFalse(blockResult.isUnsupported)
        XCTAssertFalse(blockResult.isException)
        let trigger = blockResult.networkRule?["trigger"] as? [String: Any]
        XCTAssertEqual(trigger?["resource-type"] as? [String], ["script"])
        XCTAssertEqual(trigger?["load-type"] as? [String], ["third-party"])

        let broadException = manager.parseRule("@@||*^")
        XCTAssertTrue(broadException.isUnsupported)
        XCTAssertNil(broadException.networkRule)

        let cosmetic = manager.parseRule("example.com,~sub.example.com##.ad-banner")
        XCTAssertFalse(cosmetic.isUnsupported)
        XCTAssertEqual(cosmetic.cosmeticRules.count, 1)
        XCTAssertEqual(cosmetic.cosmeticRules.first?.domains, ["example.com"])
        XCTAssertEqual(cosmetic.cosmeticRules.first?.excludedDomains, ["sub.example.com"])
        XCTAssertEqual(cosmetic.cosmeticRules.first?.selector, ".ad-banner")

        let scriptlet = manager.parseRule("example.com##+js(set, foo, true)")
        XCTAssertTrue(scriptlet.isUnsupported)

        XCTAssertFalse(manager.isValidWebKitPattern("https://example.com/(?<=a)b"))
        XCTAssertFalse(manager.isValidWebKitPattern("\\d+"))
        XCTAssertTrue(manager.isValidWebKitPattern("^[a-z]+://([^/:]+\\.)?example\\.com"))
        XCTAssertFalse(manager.isValidWebKitDomain("*.example.com"))
        XCTAssertTrue(manager.isValidWebKitDomain("sub.example.com"))
    }

    func testDomainRelationAndCookieBoundaryMatching() {
        XCTAssertEqual(DomainRelationEngine.rootDomain(of: "api.v2.example.com"), "example.com")
        XCTAssertEqual(DomainRelationEngine.rootDomain(of: "news.sina.com.cn"), "sina.com.cn")
        XCTAssertEqual(DomainRelationEngine.rootDomain(of: "www.bbc.co.uk"), "bbc.co.uk")
        XCTAssertEqual(DomainRelationEngine.rootDomain(of: "192.168.1.10"), "192.168.1.10")
        XCTAssertTrue(DomainRelationEngine.areDomainsAssociated("m.baidu.com", "tieba.baidu.com"))
        XCTAssertFalse(DomainRelationEngine.areDomainsAssociated("baidu.com", "google.com"))

        XCTAssertTrue(WebsiteCleaner.cookieDomain(".t.co", matchesRecordDomain: "t.co"))
        XCTAssertTrue(WebsiteCleaner.cookieDomain(".api.t.co", matchesRecordDomain: "t.co"))
        XCTAssertFalse(WebsiteCleaner.cookieDomain(".account.com", matchesRecordDomain: "t.co"))
        XCTAssertFalse(WebsiteCleaner.cookieDomain(".best.co", matchesRecordDomain: "t.co"))
    }

    func testUserScriptMetadataAndURLMatching() {
        let code = """
        // ==UserScript==
        // @name Example Script
        // @name:zh-CN 示例脚本
        // @namespace https://example.com
        // @version 1.2.3
        // @match https://*.example.com/app/*
        // @exclude https://admin.example.com/*
        // @run-at document-end
        // ==/UserScript==
        """

        let meta = UserScriptStore.shared.parseMetadata(from: code)
        XCTAssertEqual(meta.name, "示例脚本")
        XCTAssertEqual(meta.version, "1.2.3")
        XCTAssertEqual(meta.runAt, "document-end")
        XCTAssertTrue(UserScriptStore.shared.doesUrlMatchPattern(urlString: "https://sub.example.com/app/home", pattern: "https://*.example.com/app/*"))
        XCTAssertFalse(UserScriptStore.shared.doesUrlMatchPattern(urlString: "https://sub.example.com/other", pattern: "https://*.example.com/app/*"))

        let script = UserScript(
            id: "test-script",
            name: meta.name,
            matchPattern: meta.match,
            code: code,
            isEnabled: true,
            runAt: meta.runAt
        )
        XCTAssertTrue(UserScriptStore.shared.isScriptMatching(script: script, urlString: "https://sub.example.com/app/index"))
        XCTAssertFalse(UserScriptStore.shared.isScriptMatching(script: script, urlString: "https://admin.example.com/app/index"))
    }

    func testEncryptedBackupRoundTripAndTamperDetection() throws {
        let package = BrowserBackupPackage(
            version: 2,
            exportedAt: Date(timeIntervalSince1970: 1700000000),
            bookmarks: [BookmarkItem(id: "b1", title: "Example", urlString: "https://example.com")],
            homeShortcuts: [HomeShortcutItem(id: "s1", title: "Example", urlString: "https://example.com")],
            history: nil,
            cookies: nil,
            userScripts: [],
            scriptData: ["script1": "{\"flag\":true}"],
            customUserAgents: [],
            adBlockSubscriptions: [],
            customAdBlockRules: "||ads.example.com^",
            lockedCookieDomains: ["example.com"],
            searchEngine: SearchEngine.google.rawValue,
            trustedInsecureHosts: []
        )

        let plainEncoder = JSONEncoder()
        plainEncoder.dateEncodingStrategy = .iso8601
        let encodedPlain = try plainEncoder.encode(package)
        let plainObject = try JSONSerialization.jsonObject(with: encodedPlain) as? [String: Any]
        XCTAssertNil(plainObject?["appName"])

        var legacyObject = plainObject ?? [:]
        legacyObject["appName"] = "浏览器8"
        let legacyData = try JSONSerialization.data(withJSONObject: legacyObject)
        let inspectedLegacy = try BackupManager.shared.inspectBackupData(legacyData)
        guard case .plain(let decodedLegacy) = inspectedLegacy else {
            XCTFail("Expected legacy plain backup package")
            return
        }
        XCTAssertEqual(decodedLegacy.bookmarks.first?.urlString, "https://example.com")

        let encryptedData = try BackupManager.shared.encryptBackupPackage(package, password: "secret-password")
        let inspected = try BackupManager.shared.inspectBackupData(encryptedData)

        guard case .encrypted(var envelope) = inspected else {
            XCTFail("Expected encrypted backup envelope")
            return
        }

        let restored = try BackupManager.shared.decryptBackupEnvelope(envelope, password: "secret-password")
        XCTAssertEqual(restored.bookmarks.first?.urlString, "https://example.com")
        XCTAssertEqual(restored.customAdBlockRules, "||ads.example.com^")
        XCTAssertEqual(restored.lockedCookieDomains, ["example.com"])

        XCTAssertThrowsError(try BackupManager.shared.decryptBackupEnvelope(envelope, password: "wrong-password")) { error in
            if case CryptoKitError.authenticationFailure = error {
                return
            }
            XCTFail("Expected CryptoKitError.authenticationFailure, got \(error)")
        }

        envelope.ciphertext[0] ^= 0xff
        XCTAssertThrowsError(try BackupManager.shared.decryptBackupEnvelope(envelope, password: "secret-password"))
    }

    func testTabItemForwardFromHomeAndExplicitLoadReset() {
        let tab = TabItem()
        XCTAssertTrue(tab.isOnHome)
        XCTAssertFalse(tab.canNavigateForwardFromHome)

        let pageURL = URL(string: "https://example.com/article")!
        tab.prepareForExplicitLoad(url: pageURL)
        tab.title = "Example Article"
        XCTAssertFalse(tab.isOnHome)
        XCTAssertFalse(tab.canNavigateForwardFromHome)

        tab.navigateToHome()
        XCTAssertTrue(tab.isOnHome)
        XCTAssertEqual(tab.title, "主页")
        XCTAssertNil(tab.snapshot)
        XCTAssertTrue(tab.canNavigateForwardFromHome)

        tab.navigateToHome()
        XCTAssertTrue(tab.isOnHome)
        XCTAssertTrue(tab.canNavigateForwardFromHome)

        let forwardResult = tab.prepareForwardNavigationFromHome()
        XCTAssertEqual(forwardResult, .needsLoad(pageURL))
        XCTAssertFalse(tab.isOnHome)
        XCTAssertEqual(tab.url, pageURL)
        XCTAssertEqual(tab.title, "Example Article")
        XCTAssertFalse(tab.canNavigateForwardFromHome)

        tab.navigateToHome()
        XCTAssertTrue(tab.canNavigateForwardFromHome)

        let nextURL = URL(string: "https://example.org/new")!
        tab.prepareForExplicitLoad(url: nextURL)
        XCTAssertFalse(tab.isOnHome)
        XCTAssertEqual(tab.url, nextURL)
        XCTAssertFalse(tab.canNavigateForwardFromHome)
    }

    func testBrowserViewControllerBackToHomeAndForwardAgain() {
        let vc = BrowserViewController()
        vc.loadViewIfNeeded()

        vc.showHomeUI()
        XCTAssertGreaterThan(vc.homeView.alpha, 0.5)
        XCTAssertFalse(vc.backButton.isEnabled)
        XCTAssertFalse(vc.forwardButton.isEnabled)

        let pageURL = URL(string: "https://example.com/home-test")!
        vc.load(url: pageURL)
        XCTAssertLessThan(vc.homeView.alpha, 0.5)
        XCTAssertTrue(vc.backButton.isEnabled)
        XCTAssertFalse(vc.forwardButton.isEnabled)
        XCTAssertEqual(vc.activeTab.url, pageURL)

        vc.goBack()
        XCTAssertGreaterThan(vc.homeView.alpha, 0.5)
        XCTAssertTrue(vc.activeTab.isOnHome)
        XCTAssertEqual(vc.activeTab.title, "主页")
        XCTAssertFalse(vc.backButton.isEnabled)
        XCTAssertTrue(vc.forwardButton.isEnabled)

        vc.goForward()
        XCTAssertLessThan(vc.homeView.alpha, 0.5)
        XCTAssertFalse(vc.activeTab.isOnHome)
        XCTAssertEqual(vc.activeTab.url, pageURL)
        XCTAssertTrue(vc.backButton.isEnabled)
        XCTAssertFalse(vc.forwardButton.isEnabled)
    }

    func testAdBlockCosmeticScriptPreparationAndCustomRuleCompilation() {
        let manager = AdBlockManager.shared
        let metadata = AdBlockCompiledSourceMetadata(
            sourceId: "test-source",
            ruleListIdentifiers: [],
            ruleCount: 3,
            skippedRuleCount: 0,
            cosmeticRules: [
                AdBlockCosmeticRule(domains: [], excludedDomains: [], selector: ".global-ad"),
                AdBlockCosmeticRule(domains: ["example.com"], excludedDomains: ["sub.example.com"], selector: ".sponsored")
            ],
            cosmeticExceptions: [
                AdBlockCosmeticException(domains: ["example.com"], selector: ".allowed-ad")
            ],
            contentHash: "hash-test"
        )

        let bgExpectation = expectation(description: "prepare cosmetic scripts on background queue")
        var prepared: AdBlockManager.PreparedCosmeticScripts?
        DispatchQueue.global(qos: .userInitiated).async {
            prepared = manager.prepareCosmeticScripts(metadata: metadata)
            bgExpectation.fulfill()
        }
        wait(for: [bgExpectation], timeout: 5.0)

        XCTAssertNotNil(prepared)
        XCTAssertNotNil(prepared?.exceptionSource)
        XCTAssertEqual(prepared?.scriptSources.count, 1)
        XCTAssertGreaterThan(prepared?.totalChars ?? 0, 0)

        let originalRules = manager.getCustomRules()
        let wasEnabled = manager.isEnabled
        manager.isEnabled = true

        let saveExpectation = expectation(description: "save custom cosmetic rules")
        var saveSuccess = false
        manager.saveCustomRules("example.com##.ad-banner\nexample.com#@#.allow-banner") { success, _ in
            saveSuccess = success
            saveExpectation.fulfill()
        }
        wait(for: [saveExpectation], timeout: 10.0)

        XCTAssertTrue(saveSuccess)
        let activeScripts = manager.activeCosmeticScripts(for: "example.com")
        XCTAssertEqual(activeScripts.count, 3)
        XCTAssertTrue(activeScripts.allSatisfy { $0.injectionTime == .atDocumentStart })

        let restoreExpectation = expectation(description: "restore original custom rules")
        manager.saveCustomRules(originalRules) { _, _ in
            restoreExpectation.fulfill()
        }
        wait(for: [restoreExpectation], timeout: 10.0)
        manager.isEnabled = wasEnabled
    }

    func testTabItemHandlesBackgroundUserScriptsUpdatedNotification() {
        let tab = TabItem()
        let notifiedExpectation = expectation(description: "background notification handled on main thread")

        DispatchQueue.global(qos: .userInitiated).async {
            NotificationCenter.default.post(name: UserScriptStore.didUpdateScriptsNotification, object: nil)
            DispatchQueue.main.async {
                notifiedExpectation.fulfill()
            }
        }

        wait(for: [notifiedExpectation], timeout: 5.0)
        tab.destroy()
    }

    func testAutoBackupDefaultsAndPathNormalization() {
        let defaults = OpenListBackupConfig.defaultConfig()
        XCTAssertEqual(defaults.intervalHours, 24)
        XCTAssertFalse(defaults.isEnabled)
        XCTAssertEqual(defaults.remoteDirectory, "/SimpleBrowserBackups")
        XCTAssertEqual(AutoBackupManager.defaultRetryDelay, 60.0)

        XCTAssertEqual(OpenListClient.normalizeRemoteDirectory("  backups\\browser/  "), "/backups/browser")
        XCTAssertEqual(OpenListClient.normalizeRemoteDirectory("///"), "/")
        XCTAssertEqual(OpenListClient.fullRemoteFilePath(directory: "备份/浏览器", fileName: "backup.json"), "/备份/浏览器/backup.json")
        XCTAssertEqual(OpenListClient.encodeOpenListPathHeader("/备份/a b.json"), "/%E5%A4%87%E4%BB%BD/a%20b.json")

        let apiURL = OpenListClient.normalizeServerURL("192.168.1.10:5244/")
        XCTAssertEqual(apiURL?.absoluteString, "http://192.168.1.10:5244")
        XCTAssertEqual(OpenListClient.detectProtocolMode(for: apiURL!), .openListAPI)

        let davURL = OpenListClient.normalizeServerURL("https://pan.example.com/dav/")
        XCTAssertEqual(OpenListClient.detectProtocolMode(for: davURL!), .webDAV)
    }

    func testOpenListClientAPILoginMkdirAndTokenRefreshUpload() {
        let client = OpenListClient(session: makeMockOpenListSession())
        var loginCount = 0
        var mkdirPaths: [String] = []
        var putAttempts = 0
        var uploadedBody: Data?
        var uploadedFilePathHeader: String?
        var uploadedAuthHeader: String?

        MockOpenListURLProtocol.lock.lock()
        MockOpenListURLProtocol.requestHandler = { [self] request, body in
            let url = request.url!
            let path = url.path

            if path.hasSuffix("/api/auth/login") {
                loginCount += 1
                let token = loginCount == 1 ? "stale-jwt-token" : "fresh-jwt-token"
                return jsonHTTPResponse(url: url, object: ["code": 200, "message": "success", "data": ["token": token]])
            }

            if path.hasSuffix("/api/fs/get") {
                return jsonHTTPResponse(url: url, object: ["code": 500, "message": "object not found"])
            }

            if path.hasSuffix("/api/fs/mkdir") {
                if let body = body,
                   let json = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
                   let dirPath = json["path"] as? String {
                    mkdirPaths.append(dirPath)
                }
                return jsonHTTPResponse(url: url, object: ["code": 200, "message": "success"])
            }

            if path.hasSuffix("/api/fs/put") {
                putAttempts += 1
                let auth = request.value(forHTTPHeaderField: "Authorization")
                if putAttempts == 1 && auth == "stale-jwt-token" {
                    return jsonHTTPResponse(url: url, object: ["code": 401, "message": "token expired"])
                }
                uploadedAuthHeader = auth
                uploadedFilePathHeader = request.value(forHTTPHeaderField: "File-Path")
                uploadedBody = body
                return jsonHTTPResponse(url: url, object: ["code": 200, "message": "success"])
            }

            return jsonHTTPResponse(url: url, statusCode: 404, object: ["code": 404, "message": "not found"])
        }
        MockOpenListURLProtocol.lock.unlock()
        defer {
            MockOpenListURLProtocol.lock.lock()
            MockOpenListURLProtocol.requestHandler = nil
            MockOpenListURLProtocol.lock.unlock()
        }

        let payload = Data("{\"hello\":\"openlist\"}".utf8)
        let exp = expectation(description: "OpenList API upload with token refresh")
        var resultPath: String?
        var resultError: Error?

        client.uploadFile(
            data: payload,
            fileName: "Simple_Backup.json",
            serverURLString: "https://pan.example.com/sub",
            username: "admin",
            passwordOrToken: "secret",
            remoteDirectory: "浏览器/备份"
        ) { result in
            switch result {
            case .success(let path):
                resultPath = path
            case .failure(let error):
                resultError = error
            }
            exp.fulfill()
        }

        wait(for: [exp], timeout: 5.0)

        XCTAssertNil(resultError)
        XCTAssertEqual(resultPath, "/浏览器/备份/Simple_Backup.json")
        XCTAssertEqual(loginCount, 2)
        XCTAssertEqual(mkdirPaths, ["/浏览器", "/浏览器/备份"])
        XCTAssertEqual(putAttempts, 2)
        XCTAssertEqual(uploadedAuthHeader, "fresh-jwt-token")
        XCTAssertEqual(uploadedFilePathHeader, "/%E6%B5%8F%E8%A7%88%E5%99%A8/%E5%A4%87%E4%BB%BD/Simple_Backup.json")
        XCTAssertEqual(uploadedBody, payload)
    }

    func testOpenListClientWebDAVUpload() {
        let client = OpenListClient(session: makeMockOpenListSession())
        var mkcolURLs: [String] = []
        var putURL: String?
        var putAuth: String?

        MockOpenListURLProtocol.lock.lock()
        MockOpenListURLProtocol.requestHandler = { request, _ in
            let url = request.url!
            if request.httpMethod == "MKCOL" {
                mkcolURLs.append(url.path)
                return (HTTPURLResponse(url: url, statusCode: 201, httpVersion: "HTTP/1.1", headerFields: nil)!, Data())
            }
            if request.httpMethod == "PUT" {
                putURL = url.path
                putAuth = request.value(forHTTPHeaderField: "Authorization")
                return (HTTPURLResponse(url: url, statusCode: 201, httpVersion: "HTTP/1.1", headerFields: nil)!, Data())
            }
            return (HTTPURLResponse(url: url, statusCode: 405, httpVersion: "HTTP/1.1", headerFields: nil)!, Data())
        }
        MockOpenListURLProtocol.lock.unlock()
        defer {
            MockOpenListURLProtocol.lock.lock()
            MockOpenListURLProtocol.requestHandler = nil
            MockOpenListURLProtocol.lock.unlock()
        }

        let exp = expectation(description: "WebDAV upload")
        var uploadedPath: String?

        client.uploadFile(
            data: Data("{}".utf8),
            fileName: "backup.json",
            serverURLString: "https://pan.example.com/dav",
            username: "davuser",
            passwordOrToken: "davpass",
            remoteDirectory: "/Backups/Browser"
        ) { result in
            if case .success(let path) = result {
                uploadedPath = path
            }
            exp.fulfill()
        }

        wait(for: [exp], timeout: 5.0)

        XCTAssertEqual(uploadedPath, "/Backups/Browser/backup.json")
        XCTAssertEqual(mkcolURLs, ["/dav/Backups", "/dav/Backups/Browser"])
        XCTAssertEqual(putURL, "/dav/Backups/Browser/backup.json")
        let expectedBasic = "Basic " + Data("davuser:davpass".utf8).base64EncodedString()
        XCTAssertEqual(putAuth, expectedBasic)
    }

    func testAutoBackupFailureSchedulesRetryAndRecovers() throws {
        let fm = FileManager.default
        let tempDir = fm.temporaryDirectory.appendingPathComponent("AutoBackupTest_\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempDir) }

        let configURL = tempDir.appendingPathComponent("config.json")
        let credStore = InMemoryCredentialStore()
        let client = OpenListClient(session: makeMockOpenListSession())

        var uploadAttempt = 0
        let firstFailureExp = expectation(description: "first upload fails")
        let retrySuccessExp = expectation(description: "retry upload succeeds")

        MockOpenListURLProtocol.lock.lock()
        MockOpenListURLProtocol.requestHandler = { [self] request, _ in
            let url = request.url!
            if url.path.hasSuffix("/api/fs/get") {
                return jsonHTTPResponse(url: url, object: ["code": 200, "data": ["is_dir": true]])
            }
            if url.path.hasSuffix("/api/fs/put") {
                uploadAttempt += 1
                if uploadAttempt == 1 {
                    return jsonHTTPResponse(url: url, statusCode: 503, object: ["code": 503, "message": "temporary unavailable"])
                }
                return jsonHTTPResponse(url: url, object: ["code": 200, "message": "success"])
            }
            return jsonHTTPResponse(url: url, statusCode: 404, object: ["code": 404, "message": "not found"])
        }
        MockOpenListURLProtocol.lock.unlock()
        defer {
            MockOpenListURLProtocol.lock.lock()
            MockOpenListURLProtocol.requestHandler = nil
            MockOpenListURLProtocol.lock.unlock()
        }

        let manager = AutoBackupManager(
            configFileURL: configURL,
            credentialStore: credStore,
            client: client,
            retryDelay: 0.25,
            maxAutomaticRetries: 3,
            enableBackgroundTasks: false,
            backupDataGenerator: { _, completion in
                completion(.success(("SimpleBrowser_Backup_test.json", Data("{\"ok\":true}".utf8))))
            }
        )

        var sawFailureStatus = false
        let observer = NotificationCenter.default.addObserver(
            forName: AutoBackupManager.statusDidChangeNotification,
            object: manager,
            queue: .main
        ) { _ in
            let snap = manager.statusSnapshot
            if !snap.isUploading && snap.config.lastErrorMessage != nil && snap.isWaitingForRetry && !sawFailureStatus {
                sawFailureStatus = true
                XCTAssertNotNil(snap.pendingRetryDate)
                XCTAssertEqual(snap.retryAttemptCount, 1)
                firstFailureExp.fulfill()
            } else if !snap.isUploading && snap.config.lastSuccessDate != nil && snap.config.lastErrorMessage == nil && !snap.isWaitingForRetry {
                retrySuccessExp.fulfill()
            }
        }
        defer { NotificationCenter.default.removeObserver(observer) }

        manager.updateConfiguration(
            isEnabled: true,
            serverURL: "https://pan.example.com",
            username: "",
            passwordOrToken: "static-api-token",
            remoteDirectory: "/Backups",
            intervalHours: 24,
            backupPassword: "",
            triggerIfDue: true
        )

        wait(for: [firstFailureExp, retrySuccessExp], timeout: 5.0)

        let finalSnapshot = manager.statusSnapshot
        XCTAssertEqual(uploadAttempt, 2)
        XCTAssertNotNil(finalSnapshot.config.lastSuccessDate)
        XCTAssertNil(finalSnapshot.config.lastErrorMessage)
        XCTAssertFalse(finalSnapshot.isWaitingForRetry)
        XCTAssertFalse(finalSnapshot.config.backupCode.isEmpty)
        XCTAssertEqual(finalSnapshot.config.lastUploadedFileName, manager.currentBackupFileName)
    }

    func testAutoBackupUsesFixedRandomCodeFileNameAcrossUploadsAndInstances() throws {
        let fm = FileManager.default
        let tempDir = fm.temporaryDirectory.appendingPathComponent("AutoBackupFixedName_\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempDir) }

        let configURL1 = tempDir.appendingPathComponent("instance1_config.json")
        let configURL2 = tempDir.appendingPathComponent("instance2_config.json")
        let legacyConfigURL = tempDir.appendingPathComponent("legacy_config.json")

        var uploadedFilePaths: [String] = []
        var overwriteHeaders: [String?] = []

        MockOpenListURLProtocol.lock.lock()
        MockOpenListURLProtocol.requestHandler = { [self] request, _ in
            let url = request.url!
            if url.path.hasSuffix("/api/fs/get") {
                return jsonHTTPResponse(url: url, object: ["code": 200, "data": ["is_dir": true]])
            }
            if url.path.hasSuffix("/api/fs/put") {
                uploadedFilePaths.append(request.value(forHTTPHeaderField: "File-Path") ?? "")
                overwriteHeaders.append(request.value(forHTTPHeaderField: "Overwrite"))
                return jsonHTTPResponse(url: url, object: ["code": 200, "message": "success"])
            }
            return jsonHTTPResponse(url: url, statusCode: 404, object: ["code": 404, "message": "not found"])
        }
        MockOpenListURLProtocol.lock.unlock()
        defer {
            MockOpenListURLProtocol.lock.lock()
            MockOpenListURLProtocol.requestHandler = nil
            MockOpenListURLProtocol.lock.unlock()
        }

        let credStore1 = InMemoryCredentialStore()
        var dynamicAppName = "浏览器8"
        let manager1 = AutoBackupManager(
            configFileURL: configURL1,
            credentialStore: credStore1,
            client: OpenListClient(session: makeMockOpenListSession()),
            enableBackgroundTasks: false,
            backupDataGenerator: { _, completion in
                completion(.success(("IgnoredTimestamp_\(UUID().uuidString).json", Data("{\"v\":1}".utf8))))
            },
            appNameProvider: { dynamicAppName }
        )

        let fixedCode1 = manager1.currentConfig.backupCode
        let fixedName1 = manager1.currentBackupFileName
        XCTAssertEqual(fixedName1, "浏览器8_Backup_\(fixedCode1).json")

        manager1.updateConfiguration(
            isEnabled: true,
            serverURL: "https://pan.example.com",
            username: "",
            passwordOrToken: "token-1",
            remoteDirectory: "/Backups",
            intervalHours: 24,
            backupPassword: "",
            triggerIfDue: false
        )

        let uploadExp1 = expectation(description: "first upload")
        manager1.triggerManualBackup { result in
            if case .failure(let error) = result {
                XCTFail("Unexpected failure: \(error)")
            }
            uploadExp1.fulfill()
        }
        wait(for: [uploadExp1], timeout: 5.0)

        let uploadExp2 = expectation(description: "second upload")
        manager1.triggerManualBackup { result in
            if case .failure(let error) = result {
                XCTFail("Unexpected failure: \(error)")
            }
            uploadExp2.fulfill()
        }
        wait(for: [uploadExp2], timeout: 5.0)

        let relaunchedManager1 = AutoBackupManager(
            configFileURL: configURL1,
            credentialStore: credStore1,
            client: OpenListClient(session: makeMockOpenListSession()),
            enableBackgroundTasks: false,
            backupDataGenerator: { _, completion in
                completion(.success(("IgnoredTimestamp_\(UUID().uuidString).json", Data("{\"v\":2}".utf8))))
            },
            appNameProvider: { dynamicAppName }
        )
        XCTAssertEqual(relaunchedManager1.currentConfig.backupCode, fixedCode1)
        XCTAssertEqual(relaunchedManager1.currentBackupFileName, fixedName1)

        let uploadExp3 = expectation(description: "upload after relaunch")
        relaunchedManager1.triggerManualBackup { result in
            if case .failure(let error) = result {
                XCTFail("Unexpected failure: \(error)")
            }
            uploadExp3.fulfill()
        }
        wait(for: [uploadExp3], timeout: 5.0)

        XCTAssertEqual(uploadedFilePaths.count, 3)
        XCTAssertEqual(Set(uploadedFilePaths).count, 1)
        XCTAssertEqual(overwriteHeaders, ["true", "true", "true"])

        dynamicAppName = "浏览器9"
        XCTAssertEqual(relaunchedManager1.currentConfig.backupCode, fixedCode1)
        XCTAssertEqual(relaunchedManager1.currentBackupFileName, "浏览器9_Backup_\(fixedCode1).json")

        let uploadExp4 = expectation(description: "upload after app rename")
        relaunchedManager1.triggerManualBackup { result in
            if case .failure(let error) = result {
                XCTFail("Unexpected failure: \(error)")
            }
            uploadExp4.fulfill()
        }
        wait(for: [uploadExp4], timeout: 5.0)
        XCTAssertEqual(relaunchedManager1.currentConfig.lastUploadedFileName, "浏览器9_Backup_\(fixedCode1).json")

        let legacyConfigJSON = """
        {"isEnabled":false,"serverURL":"https://pan.example.com","username":"","remoteDirectory":"/Backups","intervalHours":24,"backupFileName":"浏览器8_Backup_K7P9M2.json"}
        """
        try Data(legacyConfigJSON.utf8).write(to: legacyConfigURL)
        let migratedManager = AutoBackupManager(
            configFileURL: legacyConfigURL,
            credentialStore: InMemoryCredentialStore(),
            client: OpenListClient(session: makeMockOpenListSession()),
            enableBackgroundTasks: false,
            backupDataGenerator: { _, completion in
                completion(.success(("unused.json", Data("{}".utf8))))
            },
            appNameProvider: { "浏览器9" }
        )
        XCTAssertEqual(migratedManager.currentConfig.backupCode, "K7P9M2")
        XCTAssertEqual(migratedManager.currentBackupFileName, "浏览器9_Backup_K7P9M2.json")

        let manager2 = AutoBackupManager(
            configFileURL: configURL2,
            credentialStore: InMemoryCredentialStore(),
            client: OpenListClient(session: makeMockOpenListSession()),
            enableBackgroundTasks: false,
            backupDataGenerator: { _, completion in
                completion(.success(("unused.json", Data("{}".utf8))))
            },
            appNameProvider: { "浏览器8" }
        )
        XCTAssertNotEqual(manager2.currentConfig.backupCode, fixedCode1)
    }

    func testOpenListTestConnectionReportsStorageNotFound() {
        let client = OpenListClient(session: makeMockOpenListSession())

        MockOpenListURLProtocol.lock.lock()
        MockOpenListURLProtocol.requestHandler = { [self] request, _ in
            let url = request.url!
            if url.path.hasSuffix("/api/me") {
                return jsonHTTPResponse(url: url, object: ["code": 200, "data": ["username": "tester", "role": 2]])
            }
            if url.path.hasSuffix("/api/fs/get") {
                return jsonHTTPResponse(url: url, object: ["code": 500, "message": "failed get storage: storage not found; rawPath: /storage/emulated/0/foo"])
            }
            return jsonHTTPResponse(url: url, statusCode: 404, object: ["code": 404, "message": "not found"])
        }
        MockOpenListURLProtocol.lock.unlock()
        defer {
            MockOpenListURLProtocol.lock.lock()
            MockOpenListURLProtocol.requestHandler = nil
            MockOpenListURLProtocol.lock.unlock()
        }

        let exp = expectation(description: "test connection reports storage not found")
        var receivedError: Error?
        client.testConnection(
            serverURLString: "https://pan.example.com",
            username: "",
            passwordOrToken: "token",
            remoteDirectory: "/storage/emulated/0/foo"
        ) { result in
            if case .failure(let error) = result {
                receivedError = error
            }
            exp.fulfill()
        }
        wait(for: [exp], timeout: 5.0)

        XCTAssertEqual(receivedError as? OpenListClientError, .storageNotFound(path: "/storage/emulated/0/foo"))
    }

    func testAutoBackupTransferExportImportPreservesPerInstanceFileName() throws {
        let fm = FileManager.default
        let tempDir = fm.temporaryDirectory.appendingPathComponent("AutoBackupTransfer_\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempDir) }

        let sourceManager = AutoBackupManager(
            configFileURL: tempDir.appendingPathComponent("source.json"),
            credentialStore: InMemoryCredentialStore(),
            client: OpenListClient(session: makeMockOpenListSession()),
            enableBackgroundTasks: false,
            backupDataGenerator: { _, completion in
                completion(.success(("unused.json", Data("{}".utf8))))
            }
        )

        let targetManager = AutoBackupManager(
            configFileURL: tempDir.appendingPathComponent("target.json"),
            credentialStore: InMemoryCredentialStore(),
            client: OpenListClient(session: makeMockOpenListSession()),
            enableBackgroundTasks: false,
            backupDataGenerator: { _, completion in
                completion(.success(("unused.json", Data("{}".utf8))))
            }
        )

        let sourceCode = sourceManager.currentConfig.backupCode
        let targetOriginalCode = targetManager.currentConfig.backupCode
        let targetOriginalFileName = targetManager.currentBackupFileName
        XCTAssertNotEqual(sourceCode, targetOriginalCode)

        sourceManager.updateConfiguration(
            isEnabled: true,
            serverURL: "http://192.168.2.116:5244",
            username: "1917431753",
            passwordOrToken: "my-secret-password",
            remoteDirectory: "/本机存储/SimpleBrowserBackups",
            intervalHours: 12,
            backupPassword: "enc-password-123",
            triggerIfDue: false
        )

        let exported = try sourceManager.exportTransferString()
        XCTAssertTrue(exported.hasPrefix(OpenListBackupTransferPayload.transferPrefix))

        let wrappedWithWhitespace = "\n  \(exported)\n"
        let importedPayload = try targetManager.importTransferString(wrappedWithWhitespace, triggerIfDue: false)

        XCTAssertEqual(importedPayload.serverURL, "http://192.168.2.116:5244")
        XCTAssertEqual(importedPayload.username, "1917431753")
        XCTAssertEqual(importedPayload.passwordOrToken, "my-secret-password")
        XCTAssertEqual(importedPayload.remoteDirectory, "/本机存储/SimpleBrowserBackups")
        XCTAssertEqual(importedPayload.intervalHours, 12)
        XCTAssertEqual(importedPayload.backupPassword, "enc-password-123")
        XCTAssertTrue(importedPayload.isEnabled)

        XCTAssertEqual(targetManager.currentConfig.serverURL, "http://192.168.2.116:5244")
        XCTAssertEqual(targetManager.currentConfig.username, "1917431753")
        XCTAssertEqual(targetManager.currentServerSecret, "my-secret-password")
        XCTAssertEqual(targetManager.currentConfig.remoteDirectory, "/本机存储/SimpleBrowserBackups")
        XCTAssertEqual(targetManager.currentConfig.intervalHours, 12)
        XCTAssertEqual(targetManager.currentBackupEncryptionPassword, "enc-password-123")
        XCTAssertTrue(targetManager.currentConfig.isEnabled)
        XCTAssertEqual(targetManager.currentConfig.backupCode, targetOriginalCode)
        XCTAssertEqual(targetManager.currentBackupFileName, targetOriginalFileName)
        XCTAssertNotEqual(targetManager.currentConfig.backupCode, sourceCode)

        let rawJSON = """
        {"format":"SimpleBrowserAutoBackupConfig","version":1,"isEnabled":false,"serverURL":"https://pan.example.com/dav","username":"dav","passwordOrToken":"pass","remoteDirectory":"备份","intervalHours":48,"backupPassword":""}
        """
        let decodedRaw = try OpenListBackupTransferPayload.decode(from: rawJSON)
        XCTAssertEqual(decodedRaw.remoteDirectory, "/备份")
        XCTAssertEqual(decodedRaw.intervalHours, 48)
        XCTAssertFalse(decodedRaw.isEnabled)

        XCTAssertThrowsError(try OpenListBackupTransferPayload.decode(from: "   ")) { error in
            XCTAssertEqual(error as? OpenListBackupTransferError, .emptyInput)
        }
        XCTAssertThrowsError(try OpenListBackupTransferPayload.decode(from: "random text")) { error in
            XCTAssertEqual(error as? OpenListBackupTransferError, .invalidFormat)
        }
        XCTAssertThrowsError(try OpenListBackupTransferPayload.decode(from: "{\"hello\":\"world\"}")) { error in
            XCTAssertEqual(error as? OpenListBackupTransferError, .invalidFormat)
        }
    }

    func testSandboxCredentialStorePersistsAcrossInstancesAndIsolatesClones() throws {
        let fm = FileManager.default
        let tempDir = fm.temporaryDirectory.appendingPathComponent("SandboxCredTest_\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempDir) }

        let clone1Dir = tempDir.appendingPathComponent("Clone1", isDirectory: true)
        let clone2Dir = tempDir.appendingPathComponent("Clone2", isDirectory: true)
        let clone1ConfigURL = clone1Dir.appendingPathComponent("auto_backup_config_v1.json")
        let clone1CredsURL = clone1Dir.appendingPathComponent("auto_backup_credentials_v1.json")
        let clone2ConfigURL = clone2Dir.appendingPathComponent("auto_backup_config_v1.json")
        let clone2CredsURL = clone2Dir.appendingPathComponent("auto_backup_credentials_v1.json")

        let manager1 = AutoBackupManager(
            configFileURL: clone1ConfigURL,
            credentialStore: SandboxCredentialStore(fileURL: clone1CredsURL),
            client: OpenListClient(session: makeMockOpenListSession()),
            enableBackgroundTasks: false,
            backupDataGenerator: { _, completion in
                completion(.success(("unused.json", Data("{}".utf8))))
            }
        )

        let manager2 = AutoBackupManager(
            configFileURL: clone2ConfigURL,
            credentialStore: SandboxCredentialStore(fileURL: clone2CredsURL),
            client: OpenListClient(session: makeMockOpenListSession()),
            enableBackgroundTasks: false,
            backupDataGenerator: { _, completion in
                completion(.success(("unused.json", Data("{}".utf8))))
            }
        )

        manager1.updateConfiguration(
            isEnabled: true,
            serverURL: "http://192.168.2.116:5244",
            username: "user1",
            passwordOrToken: "clone1-token-xyz",
            remoteDirectory: "/Backups",
            intervalHours: 24,
            backupPassword: "clone1-enc-password",
            triggerIfDue: false
        )

        manager2.updateConfiguration(
            isEnabled: true,
            serverURL: "http://192.168.2.116:5244",
            username: "user2",
            passwordOrToken: "clone2-token-abc",
            remoteDirectory: "/Backups",
            intervalHours: 12,
            backupPassword: "",
            triggerIfDue: false
        )

        let relaunchedManager1 = AutoBackupManager(
            configFileURL: clone1ConfigURL,
            credentialStore: SandboxCredentialStore(fileURL: clone1CredsURL),
            client: OpenListClient(session: makeMockOpenListSession()),
            enableBackgroundTasks: false,
            backupDataGenerator: { _, completion in
                completion(.success(("unused.json", Data("{}".utf8))))
            }
        )
        let relaunchedManager2 = AutoBackupManager(
            configFileURL: clone2ConfigURL,
            credentialStore: SandboxCredentialStore(fileURL: clone2CredsURL),
            client: OpenListClient(session: makeMockOpenListSession()),
            enableBackgroundTasks: false,
            backupDataGenerator: { _, completion in
                completion(.success(("unused.json", Data("{}".utf8))))
            }
        )

        XCTAssertEqual(relaunchedManager1.currentServerSecret, "clone1-token-xyz")
        XCTAssertEqual(relaunchedManager1.currentBackupEncryptionPassword, "clone1-enc-password")
        XCTAssertEqual(relaunchedManager2.currentServerSecret, "clone2-token-abc")
        XCTAssertEqual(relaunchedManager2.currentBackupEncryptionPassword, "")

        relaunchedManager1.updateConfiguration(
            isEnabled: true,
            serverURL: "http://192.168.2.116:5244",
            username: "user1",
            passwordOrToken: "clone1-token-xyz",
            remoteDirectory: "/Backups",
            intervalHours: 24,
            backupPassword: "",
            triggerIfDue: false
        )

        let afterClearManager1 = AutoBackupManager(
            configFileURL: clone1ConfigURL,
            credentialStore: SandboxCredentialStore(fileURL: clone1CredsURL),
            client: OpenListClient(session: makeMockOpenListSession()),
            enableBackgroundTasks: false,
            backupDataGenerator: { _, completion in
                completion(.success(("unused.json", Data("{}".utf8))))
            }
        )
        XCTAssertEqual(afterClearManager1.currentServerSecret, "clone1-token-xyz")
        XCTAssertEqual(afterClearManager1.currentBackupEncryptionPassword, "")
    }

    func testAutoBackupSettingsPasswordFieldsArePlaintext() {
        let vc = AutoBackupSettingsViewController()
        vc.loadViewIfNeeded()

        let passwordCell = vc.tableView(vc.tableView, cellForRowAt: IndexPath(row: 2, section: 1))
        let passwordField = passwordCell.contentView.subviews.compactMap { $0 as? UITextField }.first
        XCTAssertNotNil(passwordField)
        XCTAssertFalse(passwordField?.isSecureTextEntry ?? true)

        let encryptionCell = vc.tableView(vc.tableView, cellForRowAt: IndexPath(row: 4, section: 1))
        let encryptionField = encryptionCell.contentView.subviews.compactMap { $0 as? UITextField }.first
        XCTAssertNotNil(encryptionField)
        XCTAssertFalse(encryptionField?.isSecureTextEntry ?? true)
    }

    func testUserScriptCodeMatchTakesPrecedenceAndEditorSyncs() {
        let newEditor = UserScriptEditorViewController(script: nil)
        newEditor.loadViewIfNeeded()
        XCTAssertEqual(newEditor.matchField.text, "")

        let codeWithMatch = """
        // ==UserScript==
        // @name 缩放测试
        // @match https://*.example.com/watch?*
        // @exclude https://admin.example.com/*
        // @run-at document-start
        // ==/UserScript==
        console.log('run');
        """
        newEditor.textView.text = codeWithMatch
        newEditor.textViewDidChange(newEditor.textView)
        XCTAssertEqual(newEditor.matchField.text, "https://*.example.com/watch?*, !https://admin.example.com/*")

        var savedFromNew: UserScript?
        newEditor.onSave = { savedFromNew = $0 }
        newEditor.handleSave()
        XCTAssertEqual(savedFromNew?.name, "缩放测试")
        XCTAssertEqual(savedFromNew?.matchPattern, "https://*.example.com/watch?*, !https://admin.example.com/*")
        XCTAssertEqual(savedFromNew?.runAt, "document-start")

        var staleScript = UserScript(
            id: "stale-id",
            name: "旧脚本",
            matchPattern: "*",
            code: codeWithMatch,
            isEnabled: true,
            runAt: "document-start"
        )
        XCTAssertTrue(UserScriptStore.shared.isScriptMatching(script: staleScript, urlString: "https://m.example.com/watch?v=123"))
        XCTAssertFalse(UserScriptStore.shared.isScriptMatching(script: staleScript, urlString: "https://other.com/watch?v=123"))
        XCTAssertFalse(UserScriptStore.shared.isScriptMatching(script: staleScript, urlString: "https://admin.example.com/watch?v=123"))

        UserScriptStore.shared.excludeHost("m.example.com", for: &staleScript)
        XCTAssertTrue(UserScriptStore.shared.isHostExcluded("m.example.com", for: staleScript))
        XCTAssertFalse(UserScriptStore.shared.isScriptMatching(script: staleScript, urlString: "https://m.example.com/watch?v=123"))
        XCTAssertTrue(UserScriptStore.shared.isScriptApplicableForPanel(script: staleScript, urlString: "https://m.example.com/watch?v=123"))

        let existingEditor = UserScriptEditorViewController(script: staleScript)
        existingEditor.loadViewIfNeeded()
        XCTAssertEqual(existingEditor.matchField.text, "https://*.example.com/watch?*, !https://admin.example.com/*, !m.example.com")

        existingEditor.textView.text = """
        // ==UserScript==
        // @name 旧脚本
        // @match https://newsite.org/*
        // ==/UserScript==
        // @match https://ignored.in.body/*
        """
        existingEditor.textViewDidChange(existingEditor.textView)
        XCTAssertEqual(existingEditor.matchField.text, "https://newsite.org/*, !m.example.com")

        var savedExisting: UserScript?
        existingEditor.onSave = { savedExisting = $0 }
        existingEditor.handleSave()
        XCTAssertEqual(savedExisting?.matchPattern, "https://newsite.org/*")
        XCTAssertEqual(savedExisting?.excludedHosts, ["m.example.com"])

        if let savedWithExclude = savedExisting {
            let removeExcludeEditor = UserScriptEditorViewController(script: savedWithExclude)
            removeExcludeEditor.loadViewIfNeeded()
            XCTAssertEqual(removeExcludeEditor.matchField.text, "https://newsite.org/*, !m.example.com")

            removeExcludeEditor.matchField.text = "https://newsite.org/*"
            removeExcludeEditor.textViewDidChange(removeExcludeEditor.matchField)

            var savedAfterManualDelete: UserScript?
            removeExcludeEditor.onSave = { savedAfterManualDelete = $0 }
            removeExcludeEditor.handleSave()
            XCTAssertEqual(savedAfterManualDelete?.matchPattern, "https://newsite.org/*")
            XCTAssertEqual(savedAfterManualDelete?.excludedHosts, [])
            XCTAssertFalse(UserScriptStore.shared.isHostExcluded("m.example.com", for: savedAfterManualDelete!))
            XCTAssertTrue(UserScriptStore.shared.isScriptMatching(script: savedAfterManualDelete!, urlString: "https://newsite.org/"))
            XCTAssertFalse(UserScriptStore.shared.isScriptMatching(script: savedAfterManualDelete!, urlString: "https://m.example.com/"))
        }

        var wildcardExcluded = UserScript(
            id: "wildcard-ex",
            name: "通配符排除脚本",
            matchPattern: "*://*/*",
            code: "// ==UserScript==\n// @match *://*/*\n// ==/UserScript==",
            isEnabled: true,
            runAt: "document-start",
            excludedHosts: ["m.example.com"]
        )
        let wildcardEditor = UserScriptEditorViewController(script: wildcardExcluded)
        wildcardEditor.loadViewIfNeeded()
        XCTAssertEqual(wildcardEditor.matchField.text, "*://*/*, !m.example.com")
        wildcardEditor.matchField.text = "*://*/*"
        wildcardEditor.textViewDidChange(wildcardEditor.matchField)
        var savedWildcard: UserScript?
        wildcardEditor.onSave = { savedWildcard = $0 }
        wildcardEditor.handleSave()
        XCTAssertEqual(savedWildcard?.excludedHosts, [])
        XCTAssertTrue(UserScriptStore.shared.isScriptMatching(script: savedWildcard!, urlString: "https://m.example.com/"))

        if var updated = savedExisting {
            UserScriptStore.shared.removeExcludedHost("m.example.com", for: &updated)
            XCTAssertFalse(UserScriptStore.shared.isHostExcluded("m.example.com", for: updated))
            XCTAssertTrue(UserScriptStore.shared.isScriptMatching(script: updated, urlString: "https://newsite.org/index"))
        }

        var pathExcludeScript = UserScript(
            id: "path-ex",
            name: "路径排除脚本",
            matchPattern: "*://*/*",
            code: "// ==UserScript==\n// @match *://*/*\n// @exclude https://example.com/login/*\n// ==/UserScript==",
            isEnabled: true,
            runAt: "document-end"
        )
        XCTAssertFalse(UserScriptStore.shared.isHostExcluded("example.com", for: pathExcludeScript))
        XCTAssertFalse(UserScriptStore.shared.isScriptMatching(script: pathExcludeScript, urlString: "https://example.com/login/index"))
        XCTAssertTrue(UserScriptStore.shared.isScriptMatching(script: pathExcludeScript, urlString: "https://example.com/home"))
        UserScriptStore.shared.excludeHost("example.com", for: &pathExcludeScript)
        XCTAssertTrue(UserScriptStore.shared.isHostExcluded("example.com", for: pathExcludeScript))
        XCTAssertFalse(UserScriptStore.shared.isScriptMatching(script: pathExcludeScript, urlString: "https://example.com/home"))

        var legacyExcludedScript = UserScript(
            id: "legacy-ex",
            name: "旧排除脚本",
            matchPattern: "*, !legacy.example.com",
            code: "// ==UserScript==\n// @match *://*/*\n// ==/UserScript==",
            isEnabled: true,
            runAt: "document-end"
        )
        XCTAssertTrue(UserScriptStore.shared.isHostExcluded("legacy.example.com", for: legacyExcludedScript))
        XCTAssertFalse(UserScriptStore.shared.isScriptMatching(script: legacyExcludedScript, urlString: "https://legacy.example.com/page"))

        let legacyEditor = UserScriptEditorViewController(script: legacyExcludedScript)
        legacyEditor.loadViewIfNeeded()
        XCTAssertEqual(legacyEditor.matchField.text, "*://*/*, !legacy.example.com")

        UserScriptStore.shared.removeExcludedHost("legacy.example.com", for: &legacyExcludedScript)
        XCTAssertFalse(UserScriptStore.shared.isHostExcluded("legacy.example.com", for: legacyExcludedScript))
        XCTAssertTrue(UserScriptStore.shared.isScriptMatching(script: legacyExcludedScript, urlString: "https://legacy.example.com/page"))

        let plainEditor = UserScriptEditorViewController(script: nil)
        plainEditor.loadViewIfNeeded()
        plainEditor.nameField.text = "纯脚本"
        plainEditor.matchField.text = "baidu.com, !tieba.baidu.com"
        plainEditor.textView.text = "console.log('plain');"
        var savedManual: UserScript?
        plainEditor.onSave = { savedManual = $0 }
        plainEditor.handleSave()
        XCTAssertEqual(savedManual?.matchPattern, "baidu.com")
        XCTAssertEqual(savedManual?.excludedHosts, ["tieba.baidu.com"])
        XCTAssertTrue(UserScriptStore.shared.isScriptMatching(script: savedManual!, urlString: "https://www.baidu.com/"))
        XCTAssertFalse(UserScriptStore.shared.isScriptMatching(script: savedManual!, urlString: "https://tieba.baidu.com/"))
        XCTAssertFalse(UserScriptStore.shared.isScriptMatching(script: savedManual!, urlString: "https://google.com/"))

        let emptyManualEditor = UserScriptEditorViewController(script: nil)
        emptyManualEditor.loadViewIfNeeded()
        emptyManualEditor.nameField.text = "全站纯脚本"
        emptyManualEditor.textView.text = "console.log('all');"
        var savedFallback: UserScript?
        emptyManualEditor.onSave = { savedFallback = $0 }
        emptyManualEditor.handleSave()
        XCTAssertEqual(savedFallback?.matchPattern, "*")
    }

    func testDomainUserScriptsPolicyToggle() {
        defer {
            DomainSettingsStore.shared.removeSetting(domain: "grok.com", setting: "userScripts")
        }

        DomainSettingsStore.shared.removeSetting(domain: "grok.com", setting: "userScripts")
        XCTAssertTrue(TabItem.shouldAllowUserScripts(forHost: "grok.com"))
        XCTAssertTrue(TabItem.shouldAllowUserScripts(forHost: nil))

        DomainSettingsStore.shared.setBool(domain: "grok.com", setting: "userScripts", value: false)
        XCTAssertFalse(TabItem.shouldAllowUserScripts(forHost: "GROK.COM"))
    }

    func testDebugSanitizerRedactsSensitiveQueryParameters() {
        let sanitized = PerformanceDebugSanitizer.sanitizeURLString(
            "https://grok.com/c/123?token=secret_value&auth_key=abc&rid=normal123#access_token=xyz"
        )
        XCTAssertFalse(sanitized.contains("secret_value"))
        XCTAssertFalse(sanitized.contains("abc"))
        XCTAssertFalse(sanitized.contains("xyz"))
        XCTAssertTrue(sanitized.contains("rid=normal123"))
    }

    func testTabItemDeinitDoesNotResurrectOrCrashWhenCoverVisible() {
        autoreleasepool {
            let tab = TabItem()
            tab.showReloadCover()
        }
        RunLoop.main.run(until: Date().addingTimeInterval(0.25))
    }

    func testPopupTabUsesIsolatedUserContentControllerAndHandlesContentBlockerError() {
        let openerTab = TabItem(initialHost: "hanime1.me")
        let passedConfig = openerTab.webView.configuration.copy() as! WKWebViewConfiguration
        let popupTab = TabItem(configuration: passedConfig, initialHost: "hanime1.me", isPopup: true)

        XCTAssertTrue(openerTab.webView.configuration.userContentController !== popupTab.webView.configuration.userContentController)
        XCTAssertTrue(popupTab.isAwaitingInitialPopupNavigation)
        XCTAssertFalse(popupTab.isOnHome)

        let blockerError = NSError(domain: "WebKitErrorDomain", code: 104, userInfo: nil)
        let cancelError = NSError(domain: NSURLErrorDomain, code: NSURLErrorCancelled, userInfo: nil)
        XCTAssertTrue(TabItem.isContentBlockerNavigationError(blockerError))
        XCTAssertFalse(TabItem.isContentBlockerNavigationError(cancelError))

        popupTab.destroy()
        openerTab.destroy()
    }

    func testAddressTextFieldRequiresMountedVisibleEnabledState() {
        let detachedField = AddressTextField()
        XCTAssertFalse(detachedField.canBecomeFirstResponder)

        let vc = BrowserViewController()
        vc.loadViewIfNeeded()
        vc.addressField.isHidden = true
        XCTAssertFalse(vc.addressField.canBecomeFirstResponder)
    }

    func testDownloadURLDetectionAndUncommittedPopupAutoClosePolicy() {
        XCTAssertTrue(TabItem.isDirectDownloadURL(URL(string: "https://productionresultssa30.blob.core.windows.net/test/OpenMCP-ipa.zip?sv=123")!))
        XCTAssertTrue(TabItem.isDirectDownloadURL(URL(string: "https://example.com/app.IPA")!))
        XCTAssertFalse(TabItem.isDirectDownloadURL(URL(string: "https://github.com/Wu2200/OpenMCP")!))
        XCTAssertTrue(TabItem.isUserScriptURL(URL(string: "https://example.com/script.user.js")!))
        XCTAssertFalse(TabItem.isUserScriptURL(URL(string: "https://example.com/app.js")!))

        let sourceTab = TabItem(initialHost: "github.com")
        sourceTab.hasCommittedCurrentPage = true
        XCTAssertFalse(sourceTab.shouldAutoCloseUncommittedDownloadTab)

        let popupTab = TabItem(initialHost: "productionresultssa30.blob.core.windows.net", isPopup: true)
        popupTab.sourceTabID = sourceTab.id
        XCTAssertTrue(popupTab.shouldAutoCloseUncommittedDownloadTab)

        popupTab.url = URL(string: "https://productionresultssa30.blob.core.windows.net/test/OpenMCP-ipa.zip")
        XCTAssertTrue(popupTab.shouldAutoCloseUncommittedDownloadTab)

        popupTab.isExplicitUserLoad = true
        XCTAssertFalse(popupTab.shouldAutoCloseUncommittedDownloadTab)

        popupTab.isExplicitUserLoad = false
        popupTab.hasCommittedCurrentPage = true
        XCTAssertFalse(popupTab.shouldAutoCloseUncommittedDownloadTab)

        let manualTab = TabItem()
        XCTAssertFalse(manualTab.shouldAutoCloseUncommittedDownloadTab)

        popupTab.destroy()
        sourceTab.destroy()
        manualTab.destroy()
    }

    func testCustomPlayerMediaItemParsingAndFormatting() {
        let fallbackPage = URL(string: "https://example.com/watch/123")!

        let relativeDict: [String: Any] = [
            "url": "/media/episode1.m3u8?token=abc",
            "title": "第 1 集",
            "poster": "/posters/ep1.jpg",
            "currentTime": 42.5,
            "duration": 600,
            "width": 1920,
            "height": 1080
        ]
        let parsed = CustomPlayerMediaItem.parse(
            from: relativeDict,
            fallbackPageURL: fallbackPage,
            fallbackTitle: "Fallback",
            userAgent: "TestUA"
        )
        XCTAssertNotNil(parsed)
        XCTAssertEqual(parsed?.url.absoluteString, "https://example.com/media/episode1.m3u8?token=abc")
        XCTAssertEqual(parsed?.posterURL?.absoluteString, "https://example.com/posters/ep1.jpg")
        XCTAssertEqual(parsed?.referer, "https://example.com/watch/123")
        XCTAssertEqual(parsed?.origin, "https://example.com")
        XCTAssertEqual(parsed?.title, "第 1 集")
        XCTAssertEqual(parsed?.initialTime, 42.5)
        XCTAssertEqual(parsed?.duration, 600)
        XCTAssertTrue(parsed?.isLikelyHLS ?? false)
        XCTAssertTrue(parsed?.isLandscapePreferred ?? false)

        // Reject blob/data/javascript schemes
        XCTAssertNil(CustomPlayerMediaItem.parse(from: ["url": "blob:https://example.com/abc"], fallbackPageURL: fallbackPage))
        XCTAssertNil(CustomPlayerMediaItem.parse(from: ["url": "data:video/mp4;base64,AAAA"], fallbackPageURL: fallbackPage))
        XCTAssertNil(CustomPlayerMediaItem.parse(from: ["url": "javascript:alert(1)"], fallbackPageURL: fallbackPage))

        // Time formatting
        XCTAssertEqual(CustomPlayerMediaItem.formatTime(0), "00:00")
        XCTAssertEqual(CustomPlayerMediaItem.formatTime(.nan), "00:00")
        XCTAssertEqual(CustomPlayerMediaItem.formatTime(65), "01:05")
        XCTAssertEqual(CustomPlayerMediaItem.formatTime(3661), "1:01:01")

        // Network speed formatting in MB/s
        XCTAssertEqual(CustomPlayerMediaItem.formatNetworkSpeed(bytesPerSecond: 0), "0.00 MB/s")
        XCTAssertEqual(CustomPlayerMediaItem.formatNetworkSpeed(bytesPerSecond: -10), "0.00 MB/s")
        XCTAssertEqual(CustomPlayerMediaItem.formatNetworkSpeed(bytesPerSecond: .nan), "0.00 MB/s")
        XCTAssertEqual(CustomPlayerMediaItem.formatNetworkSpeed(bytesPerSecond: 1.5 * 1024 * 1024), "1.50 MB/s")
        XCTAssertEqual(CustomPlayerMediaItem.formatNetworkSpeed(bytesPerSecond: 12.4 * 1024 * 1024), "12.4 MB/s")
        XCTAssertEqual(CustomPlayerMediaItem.formatNetworkSpeed(bytesPerSecond: 120 * 1024 * 1024), "120 MB/s")

        // Resolution label formatting
        XCTAssertEqual(CustomPlayerMediaItem.formatResolution(size: .zero), "")
        XCTAssertEqual(CustomPlayerMediaItem.formatResolution(size: CGSize(width: 854, height: 480)), "480P")
        XCTAssertEqual(CustomPlayerMediaItem.formatResolution(size: CGSize(width: 1280, height: 720)), "720P")
        XCTAssertEqual(CustomPlayerMediaItem.formatResolution(size: CGSize(width: 1920, height: 1080)), "1080P")
        XCTAssertEqual(CustomPlayerMediaItem.formatResolution(size: CGSize(width: 2560, height: 1440)), "2K")
        XCTAssertEqual(CustomPlayerMediaItem.formatResolution(size: CGSize(width: 3840, height: 2160)), "4K")
        XCTAssertEqual(CustomPlayerMediaItem.formatResolution(size: CGSize(width: 1920, height: 804)), "1080P")
        XCTAssertEqual(CustomPlayerMediaItem.formatResolution(size: CGSize(width: 1080, height: 1920)), "1080P")
        XCTAssertEqual(CustomPlayerMediaItem.formatResolution(size: CGSize(width: 2560, height: 1080)), "1080P")
        XCTAssertEqual(CustomPlayerMediaItem.formatResolution(size: CGSize(width: 2520, height: 1080)), "1080P")
        XCTAssertEqual(CustomPlayerMediaItem.formatResolution(size: CGSize(width: 1080, height: 2532)), "1080P")
        XCTAssertEqual(CustomPlayerMediaItem.formatResolution(size: CGSize(width: 3840, height: 1080)), "1080P")
        XCTAssertEqual(CustomPlayerMediaItem.formatResolution(size: CGSize(width: 720, height: 1920)), "720P")
        XCTAssertEqual(CustomPlayerMediaItem.formatResolution(size: CGSize(width: 2560, height: 1280)), "2K")
        XCTAssertEqual(CustomPlayerMediaItem.formatResolution(size: CGSize(width: 3840, height: 1608)), "4K")
    }

    func testAddressSuggestionMatcherBookmarksAndHistory() {
        let bookmarks = [
            BookmarkItem(title: "工作", urlString: "", isFolder: true),
            BookmarkItem(title: "GitHub 首页", urlString: "https://github.com/Wu2200/simple", isFolder: false),
            BookmarkItem(title: "Apple 开发者", urlString: "https://developer.apple.com/documentation", isFolder: false)
        ]
        let history = [
            BrowserHistoryItem(id: "h1", title: "GitHub Simple Repo", urlString: "https://github.com/Wu2200/simple/", visitedAt: Date()),
            BrowserHistoryItem(id: "h2", title: "GitHub Trending", urlString: "https://github.com/trending", visitedAt: Date().addingTimeInterval(-60)),
            BrowserHistoryItem(id: "h3", title: "无关网页", urlString: "https://example.org", visitedAt: Date().addingTimeInterval(-120))
        ]

        // Empty query returns no suggestions
        XCTAssertTrue(AddressSuggestionMatcher.match(query: "   ", bookmarks: bookmarks, history: history).isEmpty)

        // Keyword matches both bookmark and history, deduplicates identical URL preferring bookmark, ignores folders
        let githubMatches = AddressSuggestionMatcher.match(query: "github", bookmarks: bookmarks, history: history)
        XCTAssertEqual(githubMatches.count, 2)
        XCTAssertEqual(githubMatches[0].kind, .bookmark)
        XCTAssertEqual(githubMatches[0].title, "GitHub 首页")
        XCTAssertEqual(githubMatches[1].kind, .history)
        XCTAssertEqual(githubMatches[1].urlString, "https://github.com/trending")

        // Multi-token AND matching across title and URL
        let multiMatches = AddressSuggestionMatcher.match(query: "apple doc", bookmarks: bookmarks, history: history)
        XCTAssertEqual(multiMatches.count, 1)
        XCTAssertEqual(multiMatches[0].title, "Apple 开发者")

        // Case-insensitive host/path subtitle stripping
        XCTAssertEqual(githubMatches[0].subtitle, "github.com/Wu2200/simple")
    }

    func testCustomPlayerSettingsAndProgressStore() {
        let suiteName = "SimpleBrowserCustomPlayerTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer {
            defaults.removePersistentDomain(forName: suiteName)
            DomainSettingsStore.shared.removeSetting(domain: "video.example.com", setting: "customPlayer")
        }

        let settings = CustomPlayerSettings(defaults: defaults)
        XCTAssertTrue(settings.isEnabled)
        XCTAssertTrue(settings.interceptFullscreen)
        XCTAssertTrue(settings.showFloatingButton)
        XCTAssertFalse(settings.autoRotateLandscape)
        XCTAssertFalse(settings.rememberProgress)
        XCTAssertEqual(settings.skipSeconds, 10)
        XCTAssertEqual(settings.forwardBufferDuration, 60)
        XCTAssertTrue(settings.shouldEnable(forHost: "video.example.com"))

        settings.forwardBufferDuration = 120
        XCTAssertEqual(settings.forwardBufferDuration, 120)
        settings.forwardBufferDuration = 9999
        XCTAssertEqual(settings.forwardBufferDuration, CustomPlayerSettings.maxForwardBufferDuration)
        settings.forwardBufferDuration = 0
        XCTAssertEqual(settings.forwardBufferDuration, CustomPlayerSettings.defaultForwardBufferDuration)
        XCTAssertEqual(CustomPlayerSettings.formatForwardBufferMinutes(60), "1 分钟")
        XCTAssertEqual(CustomPlayerSettings.formatForwardBufferMinutes(30), "0.5 分钟")
        XCTAssertEqual(CustomPlayerSettings.parseForwardBufferMinutes(" 2 "), 120)
        XCTAssertEqual(CustomPlayerSettings.parseForwardBufferMinutes("0.5"), 30)
        XCTAssertNil(CustomPlayerSettings.parseForwardBufferMinutes("0"))
        XCTAssertNil(CustomPlayerSettings.parseForwardBufferMinutes("31"))
        XCTAssertNil(CustomPlayerSettings.parseForwardBufferMinutes("abc"))
        XCTAssertEqual(CustomPlayerSettings.parseForwardBufferDuration(" 60 "), 60)
        XCTAssertNil(CustomPlayerSettings.parseForwardBufferDuration("0"))
        XCTAssertNil(CustomPlayerSettings.parseForwardBufferDuration("1801"))
        XCTAssertNil(CustomPlayerSettings.parseForwardBufferDuration("abc"))

        DomainSettingsStore.shared.setBool(domain: "video.example.com", setting: "customPlayer", value: false)
        XCTAssertFalse(settings.shouldEnable(forHost: "VIDEO.EXAMPLE.COM"))

        let store = CustomPlayerProgressStore(defaults: defaults)
        let url1 = URL(string: "https://cdn.example.com/movie.mp4?token=111")!
        let url2 = URL(string: "https://cdn.example.com/movie.mp4?token=222")!

        store.saveProgress(120, duration: 600, for: url1)
        XCTAssertEqual(store.savedProgress(for: url2), 120)

        // Near-end clears saved progress
        store.saveProgress(598, duration: 600, for: url1)
        XCTAssertNil(store.savedProgress(for: url1))

        // Manual scan & injected script contain bridge hook
        let scriptSource = CustomPlayerScript.makeUserScriptSource(interceptFullscreen: true, showFloatingButton: true)
        XCTAssertTrue(scriptSource.contains("PlayerBridge"))
        XCTAssertTrue(scriptSource.contains("webkitEnterFullscreen"))
        XCTAssertTrue(scriptSource.contains("AUDIO_EXT_RE"))
        XCTAssertTrue(CustomPlayerScript.manualScanScriptSource.contains("__simple_player_manual_scan__"))
    }

    func testCustomPlayerAudioVsVideoDetectionAndMetadata() {
        let pageURL = URL(string: "https://podcast.example.com/episode/9")!
        let audioDict: [String: Any] = [
            "url": "/stream/episode9.mp3?token=xyz",
            "title": "第 9 期播客",
            "artist": "主播 A",
            "tagName": "AUDIO",
            "duration": 1800
        ]
        let audioItem = CustomPlayerMediaItem.parse(from: audioDict, fallbackPageURL: pageURL)
        XCTAssertNotNil(audioItem)
        XCTAssertTrue(audioItem?.isAudioOnly ?? false)
        XCTAssertEqual(audioItem?.mediaKind, .audio)
        XCTAssertEqual(audioItem?.formatBadgeText, "MP3")
        XCTAssertEqual(audioItem?.artist, "主播 A")
        XCTAssertFalse(audioItem?.isLandscapePreferred ?? true)

        let m4aURL = URL(string: "https://cdn.example.com/track.m4a")!
        XCTAssertEqual(CustomPlayerMediaItem.detectMediaKind(url: m4aURL), .audio)

        let mp4URL = URL(string: "https://cdn.example.com/movie.mp4")!
        XCTAssertEqual(CustomPlayerMediaItem.detectMediaKind(url: mp4URL, width: 1280, height: 720), .video)
        XCTAssertEqual(CustomPlayerMediaItem.detectMediaKind(url: mp4URL, mimeType: "audio/mp4"), .audio)

        let switched = audioItem!.withMediaKind(.video)
        XCTAssertFalse(switched.isAudioOnly)
        XCTAssertEqual(switched.withInitialTime(95).initialTime, 95)
    }

    func testCustomPlayerSliderPreviewDragThresholdAndAudioTabOwnership() {
        // Quick tap (< 6pt) must not reveal floating preview pill; drag (>= 6pt) reveals it
        XCTAssertFalse(CustomPlayerSlider.shouldRevealPreview(currentX: 50, startX: 50))
        XCTAssertFalse(CustomPlayerSlider.shouldRevealPreview(currentX: 54, startX: 50))
        XCTAssertTrue(CustomPlayerSlider.shouldRevealPreview(currentX: 56, startX: 50))
        XCTAssertTrue(CustomPlayerSlider.shouldRevealPreview(currentX: 43, startX: 50))

        // Mini audio bar is scoped strictly to the owning tab
        let ownerTabID = UUID()
        let otherTabID = UUID()
        let mgr = AudioPlaybackManager.shared
        mgr.stop()
        let item = CustomPlayerMediaItem.parse(
            from: ["url": "https://cdn.example.com/podcast.mp3", "title": "Test"],
            fallbackPageURL: URL(string: "https://example.com")
        )!
        mgr.play(item: item, ownerTabID: ownerTabID)
        XCTAssertEqual(mgr.ownerTabID, ownerTabID)

        let miniBar = CustomMiniAudioBarView()
        miniBar.setActiveTabID(otherTabID)
        XCTAssertTrue(miniBar.isHidden)
        miniBar.setActiveTabID(ownerTabID)
        XCTAssertFalse(miniBar.isHidden)

        // Closing another tab must not stop owner's audio; closing owner clears it
        mgr.stopIfOwned(by: otherTabID)
        XCTAssertEqual(mgr.ownerTabID, ownerTabID)
        mgr.stopIfOwned(by: ownerTabID)
        XCTAssertNil(mgr.ownerTabID)
        XCTAssertTrue(miniBar.isHidden)
    }

    func testCustomPlayerPageThemeAndPersistentFloatingButtonScript() {
        let pageURL = URL(string: "https://example.com/audio")!
        let defaultItem = CustomPlayerMediaItem.parse(from: ["url": "https://cdn.example.com/a.mp3"], fallbackPageURL: pageURL)
        XCTAssertEqual(defaultItem?.pageTheme, .light)
        XCTAssertFalse(defaultItem?.prefersDarkAudioTheme ?? true)

        let darkItem = CustomPlayerMediaItem.parse(from: ["url": "https://cdn.example.com/b.mp3", "pageTheme": "dark"], fallbackPageURL: pageURL)
        XCTAssertEqual(darkItem?.pageTheme, .dark)
        XCTAssertTrue(darkItem?.prefersDarkAudioTheme ?? false)
        XCTAssertTrue(darkItem?.withMediaKind(.video).prefersDarkAudioTheme ?? false)
        XCTAssertTrue(darkItem?.withInitialTime(12).prefersDarkAudioTheme ?? false)

        let lightItem = CustomPlayerMediaItem.parse(from: ["url": "https://cdn.example.com/c.mp3", "pageTheme": "light"], fallbackPageURL: pageURL)
        XCTAssertEqual(lightItem?.pageTheme, .light)
        XCTAssertFalse(lightItem?.prefersDarkAudioTheme ?? true)

        let script = CustomPlayerScript.makeUserScriptSource(interceptFullscreen: true, showFloatingButton: true)
        XCTAssertTrue(script.contains("detectPageTheme"))
        XCTAssertTrue(script.contains("IS_TOP_FRAME"))
        XCTAssertTrue(script.contains("detectedCount <= 0"))
        XCTAssertTrue(script.contains("sb-detected"))
        XCTAssertTrue(script.contains("sb-has-new"))
        XCTAssertTrue(script.contains("sb-seen"))
        XCTAssertTrue(script.contains("markCurrentMediaSeen"))
        XCTAssertTrue(script.contains("sb-badge"))
        XCTAssertTrue(script.contains("noMedia"))
        XCTAssertTrue(script.contains("frameMedia"))
        XCTAssertTrue(script.contains("openExternal"))
        XCTAssertTrue(script.contains("__simple_player_set_external_media__"))
        XCTAssertTrue(script.contains("isPreviewVideoURL"))
        XCTAssertTrue(script.contains("isPreviewVideoElement"))
        XCTAssertTrue(script.contains("isLowResolutionVideoElement"))
        XCTAssertTrue(script.contains("isAwaitingVideoMetadataFilter"))
        XCTAssertTrue(script.contains("collectElementRawVideoURLs"))
        XCTAssertTrue(script.contains("blockedUrls"))
        XCTAssertTrue(script.contains("MIN_VIDEO_SHORT_EDGE = 481"))
        XCTAssertFalse(script.contains("5500"))
    }

    func testCustomPlayerSniffFilteringForPreviewAndLowRes() {
        // Preview hosts, paths, and query parameters
        XCTAssertTrue(CustomPlayerMediaItem.isPreviewURL(URL(string: "https://thumb-v1.example.com/12345.mp4")!))
        XCTAssertTrue(CustomPlayerMediaItem.isPreviewURL(URL(string: "https://cdn.example.com/video_previews/clip.mp4")!))
        XCTAssertTrue(CustomPlayerMediaItem.isPreviewURL(URL(string: "https://cdn.example.com/videos/abc_preview.webm")!))
        XCTAssertTrue(CustomPlayerMediaItem.isPreviewURL(URL(string: "https://cdn.example.com/videos/abc.mp4?preview=1")!))
        XCTAssertTrue(CustomPlayerMediaItem.isPreviewURL(URL(string: "https://cdn.example.com/videos/abc.mp4?type=hover_preview")!))
        XCTAssertFalse(CustomPlayerMediaItem.isPreviewURL(URL(string: "https://cdn.example.com/videos/123456/master.m3u8")!))

        // Low-resolution URL detection (<= 480p filtered; >= 540p, multi-bitrate HLS, unknown kept)
        XCTAssertTrue(CustomPlayerMediaItem.isLowResolutionURL(URL(string: "https://cdn.example.com/video/480p.mp4")!))
        XCTAssertTrue(CustomPlayerMediaItem.isLowResolutionURL(URL(string: "https://cdn.example.com/video/clip_360p.mp4")!))
        XCTAssertTrue(CustomPlayerMediaItem.isLowResolutionURL(URL(string: "https://cdn.example.com/video/240p.av1.mp4")!))
        XCTAssertTrue(CustomPlayerMediaItem.isLowResolutionURL(URL(string: "https://cdn.example.com/video/144p/index.m3u8")!))
        XCTAssertTrue(CustomPlayerMediaItem.isLowResolutionURL(URL(string: "https://cdn.example.com/video/854x480/play.mp4")!))
        XCTAssertTrue(CustomPlayerMediaItem.isLowResolutionURL(URL(string: "https://cdn.example.com/video/480x854.mp4")!))
        XCTAssertTrue(CustomPlayerMediaItem.isLowResolutionURL(URL(string: "https://cdn.example.com/video.mp4?quality=480")!))
        XCTAssertTrue(CustomPlayerMediaItem.isLowResolutionURL(URL(string: "https://cdn.example.com/video.mp4?res=360p")!))

        XCTAssertFalse(CustomPlayerMediaItem.isLowResolutionURL(URL(string: "https://cdn.example.com/video/540p.mp4")!))
        XCTAssertFalse(CustomPlayerMediaItem.isLowResolutionURL(URL(string: "https://cdn.example.com/video/720p.mp4")!))
        XCTAssertFalse(CustomPlayerMediaItem.isLowResolutionURL(URL(string: "https://cdn.example.com/video/1080p.mp4")!))
        XCTAssertFalse(CustomPlayerMediaItem.isLowResolutionURL(URL(string: "https://cdn.example.com/video/1280x536.mp4")!))
        XCTAssertFalse(CustomPlayerMediaItem.isLowResolutionURL(URL(string: "https://cdn.example.com/video/720x1280.mp4")!))
        XCTAssertFalse(CustomPlayerMediaItem.isLowResolutionURL(URL(string: "https://cdn.example.com/video/144p,240p,480p,720p,1080p.m3u8")!))
        XCTAssertFalse(CustomPlayerMediaItem.isLowResolutionURL(URL(string: "https://cdn.example.com/video/123480.mp4")!))
        XCTAssertFalse(CustomPlayerMediaItem.isLowResolutionURL(URL(string: "https://cdn.example.com/video/4k/master.m3u8")!))

        // Combined sniffing filter prioritizes decoded dimensions and never filters audio
        XCTAssertFalse(CustomPlayerMediaItem.shouldFilterFromSniffing(
            url: URL(string: "https://cdn.example.com/preview_240p.mp3")!,
            isAudio: true,
            videoWidth: 0,
            videoHeight: 0
        ))
        XCTAssertTrue(CustomPlayerMediaItem.shouldFilterFromSniffing(
            url: URL(string: "https://cdn.example.com/video/main.mp4")!,
            isAudio: false,
            videoWidth: 854,
            videoHeight: 480
        ))
        XCTAssertTrue(CustomPlayerMediaItem.shouldFilterFromSniffing(
            url: URL(string: "https://cdn.example.com/video/main.mp4")!,
            isAudio: false,
            videoWidth: 480,
            videoHeight: 854
        ))
        XCTAssertFalse(CustomPlayerMediaItem.shouldFilterFromSniffing(
            url: URL(string: "https://cdn.example.com/video/480p_alias.mp4")!,
            isAudio: false,
            videoWidth: 1280,
            videoHeight: 720
        ))
        XCTAssertFalse(CustomPlayerMediaItem.shouldFilterFromSniffing(
            url: URL(string: "https://cdn.example.com/video/main.mp4")!,
            isAudio: false,
            videoWidth: 0,
            videoHeight: 0
        ))
    }

    func testCustomPlayerExternalFrameMediaStore() {
        var store = CustomPlayerExternalMediaStore()
        XCTAssertTrue(store.isEmpty)
        XCTAssertNil(store.preferredItem())

        let iframeA = URL(string: "https://player-a.example.net/embed/1")!
        let iframeB = URL(string: "https://player-b.example.org/embed/2")!
        let audioItem = CustomPlayerMediaItem.parse(
            from: ["url": "https://cdn.example.net/bg.mp3", "tagName": "AUDIO"],
            fallbackPageURL: iframeA
        )!
        let videoItem = CustomPlayerMediaItem.parse(
            from: ["url": "https://cdn.example.org/movie.m3u8", "tagName": "VIDEO"],
            fallbackPageURL: iframeB
        )!
        let duplicateVideoItem = CustomPlayerMediaItem.parse(
            from: ["url": "https://cdn.example.org/movie.m3u8", "tagName": "VIDEO"],
            fallbackPageURL: iframeA
        )!

        // Empty update on unknown frame is a no-op
        XCTAssertFalse(store.update(frameKey: "a", entries: []))
        XCTAssertTrue(store.update(frameKey: "a", entries: [
            .init(item: audioItem, isPlaying: false)
        ]))
        XCTAssertEqual(store.preferredItem()?.url, audioItem.url)

        // Repeating identical update returns false (no redundant JS sync)
        XCTAssertFalse(store.update(frameKey: "a", entries: [
            .init(item: audioItem, isPlaying: false)
        ]))

        // Video preferred over paused audio; playing preferred over paused video
        XCTAssertTrue(store.update(frameKey: "b", entries: [
            .init(item: videoItem, isPlaying: false),
            .init(item: duplicateVideoItem, isPlaying: false)
        ]))
        XCTAssertEqual(store.allItems().count, 2)
        XCTAssertEqual(store.preferredItem()?.url, videoItem.url)

        XCTAssertTrue(store.update(frameKey: "a", entries: [
            .init(item: audioItem, isPlaying: true)
        ]))
        XCTAssertEqual(store.preferredItem()?.url, audioItem.url)

        // Merging with main-frame candidates deduplicates by URL
        let mainVideo = CustomPlayerMediaItem.parse(
            from: ["url": "https://main.example.com/intro.mp4", "tagName": "VIDEO"],
            fallbackPageURL: URL(string: "https://main.example.com")!
        )!
        let merged = store.mergedCandidates(with: [mainVideo, videoItem])
        XCTAssertEqual(merged.map(\.url), [mainVideo.url, videoItem.url, audioItem.url])

        // Summary JSON round-trips cleanly (JSONSerialization escapes "/" as "\/", so decode before comparing URLs)
        let json = store.summaryJSONString()
        let jsonData = try! XCTUnwrap(json.data(using: .utf8))
        let decoded = try! XCTUnwrap(try! JSONSerialization.jsonObject(with: jsonData) as? [[String: Any]])
        XCTAssertEqual(decoded.compactMap { $0["url"] as? String }, [audioItem.url.absoluteString, videoItem.url.absoluteString])
        XCTAssertEqual(decoded.compactMap { $0["isPlaying"] as? Bool }, [true, false])

        // Clearing a single frame removes only its entries
        XCTAssertTrue(store.update(frameKey: "a", entries: []))
        XCTAssertEqual(store.allItems().map(\.url), [videoItem.url])

        store.clear()
        XCTAssertTrue(store.isEmpty)
        XCTAssertEqual(store.summaryJSONString(), "[]")
    }

    func testCustomPlayerWindowLayoutAndEdgeDragZone() {
        let container = CGSize(width: 390, height: 844)
        let safe = UIEdgeInsets(top: 47, left: 0, bottom: 34, right: 0)
        let card = CustomPlayerWindowLayout.cardSize(
            containerSize: container,
            safeInsets: safe,
            aspectRatio: 16.0 / 9.0
        )
        // Width must not exceed 2/3 of screen width
        XCTAssertLessThanOrEqual(card.width, floor(container.width * (2.0 / 3.0)))
        XCTAssertGreaterThanOrEqual(card.width, 190)
        XCTAssertGreaterThanOrEqual(card.height, 136)

        // Default origin hugs the right side and sits in the upper-middle region
        let origin = CustomPlayerWindowLayout.defaultOrigin(
            containerSize: container,
            safeInsets: safe,
            cardSize: card
        )
        let maxX = origin.x + card.width
        let centerY = origin.y + card.height * 0.5
        let safeCenterY = safe.top + (container.height - safe.top - safe.bottom) * 0.5
        XCTAssertEqual(maxX, container.width - CustomPlayerWindowLayout.rightEdgeMargin, accuracy: 1.0)
        XCTAssertLessThan(centerY, safeCenterY)
        XCTAssertGreaterThan(origin.y, safe.top)

        // Dragging out of bounds clamps cleanly within safe area
        let clampedLow = CustomPlayerWindowLayout.clampedOrigin(
            CGPoint(x: -50, y: -50),
            containerSize: container,
            safeInsets: safe,
            cardSize: card
        )
        XCTAssertEqual(clampedLow.x, CustomPlayerWindowLayout.safeHorizontalMargin)
        XCTAssertEqual(clampedLow.y, safe.top + CustomPlayerWindowLayout.safeTopMargin)

        let clampedHigh = CustomPlayerWindowLayout.clampedOrigin(
            CGPoint(x: 999, y: 999),
            containerSize: container,
            safeInsets: safe,
            cardSize: card
        )
        XCTAssertEqual(clampedHigh.x + card.width, container.width - CustomPlayerWindowLayout.safeHorizontalMargin)
        XCTAssertEqual(clampedHigh.y + card.height, container.height - safe.bottom - CustomPlayerWindowLayout.safeBottomMargin)

        // Edge band detects all 4 expanded rims (~44pt H / ~36pt V), excludes interior center and outside webpage
        let bounds = CGRect(origin: .zero, size: CGSize(width: 260, height: 146))
        XCTAssertFalse(CustomPlayerWindowLayout.isPointInDragEdge(CGPoint(x: -6, y: 73), bounds: bounds))
        XCTAssertTrue(CustomPlayerWindowLayout.isPointInDragEdge(CGPoint(x: 8, y: 73), bounds: bounds))
        XCTAssertTrue(CustomPlayerWindowLayout.isPointInDragEdge(CGPoint(x: 36, y: 73), bounds: bounds))
        XCTAssertTrue(CustomPlayerWindowLayout.isPointInDragEdge(CGPoint(x: 224, y: 73), bounds: bounds))
        XCTAssertTrue(CustomPlayerWindowLayout.isPointInDragEdge(CGPoint(x: 252, y: 73), bounds: bounds))
        XCTAssertTrue(CustomPlayerWindowLayout.isPointInDragEdge(CGPoint(x: 130, y: 6), bounds: bounds))
        XCTAssertTrue(CustomPlayerWindowLayout.isPointInDragEdge(CGPoint(x: 130, y: 30), bounds: bounds))
        XCTAssertTrue(CustomPlayerWindowLayout.isPointInDragEdge(CGPoint(x: 130, y: 116), bounds: bounds))
        XCTAssertTrue(CustomPlayerWindowLayout.isPointInDragEdge(CGPoint(x: 130, y: 140), bounds: bounds))
        XCTAssertFalse(CustomPlayerWindowLayout.isPointInDragEdge(CGPoint(x: 130, y: 73), bounds: bounds))
        XCTAssertFalse(CustomPlayerWindowLayout.isPointInDragEdge(CGPoint(x: -30, y: 73), bounds: bounds))

        // Draggable button and mini audio bar normalized position persistence
        let suiteName = "SimpleBrowserDragPosTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let settings = CustomPlayerSettings(defaults: defaults)
        XCTAssertNil(settings.floatingButtonNormalizedPosition)
        settings.saveFloatingButtonPosition(x: 1.5, y: -0.2)
        XCTAssertEqual(settings.floatingButtonNormalizedPosition, CGPoint(x: 1.0, y: 0.0))
        settings.saveMiniAudioBarPosition(x: 0.4, y: 0.25)
        XCTAssertEqual(settings.miniAudioBarNormalizedPosition, CGPoint(x: 0.4, y: 0.25))

        // Script supports draggable button + saveButtonPos bridge message
        let script = CustomPlayerScript.makeUserScriptSource(
            interceptFullscreen: true,
            showFloatingButton: true,
            floatingButtonPosition: CGPoint(x: 0.8, y: 0.3)
        )
        XCTAssertTrue(script.contains("saveButtonPos"))
        XCTAssertTrue(script.contains("touch-action:none"))
        XCTAssertTrue(script.contains("{x:0.8000,y:0.3000}"))
        XCTAssertTrue(script.contains("__simple_player_set_bottom_inset__"))

        // Audio playback session history stays scoped to tab and clears on reload
        let tabA = UUID()
        let tabB = UUID()
        let mgr = AudioPlaybackManager.shared
        mgr.stop()
        let track1 = CustomPlayerMediaItem.parse(
            from: ["url": "https://cdn.example.com/t1.mp3", "title": "Track 1"],
            fallbackPageURL: URL(string: "https://example.com")
        )!
        let track2 = CustomPlayerMediaItem.parse(
            from: ["url": "https://cdn.example.com/t2.mp3", "title": "Track 2"],
            fallbackPageURL: URL(string: "https://example.com")
        )!
        mgr.play(item: track1, ownerTabID: tabA)
        mgr.play(item: track2, ownerTabID: tabA)
        XCTAssertEqual(mgr.sessionHistory.map(\.url), [track1.url, track2.url])
        XCTAssertEqual(mgr.currentIndex, 1)

        // Clearing another tab keeps tabA history intact
        mgr.clearSessionHistory(for: tabB)
        XCTAssertEqual(mgr.sessionHistory.count, 2)

        // Clearing tabA simulates page reload and drops prior track history
        mgr.clearSessionHistory(for: tabA)
        XCTAssertEqual(mgr.sessionHistory.map(\.url), [track2.url])
        mgr.stop()
    }

    func testAudioVolumeBoostProcessorGainAndSoftLimiter() {
        XCTAssertEqual(AudioVolumeBoostProcessor.clampedMultiplier(0.2), 1.0)
        XCTAssertEqual(AudioVolumeBoostProcessor.clampedMultiplier(12.0), 8.0)
        XCTAssertEqual(AudioVolumeBoostProcessor.clampedMultiplier(.nan), 1.0)
        XCTAssertEqual(AudioVolumeBoostProcessor.formatMultiplier(2.0), "2×")
        XCTAssertEqual(AudioVolumeBoostProcessor.formatMultiplier(8.0), "8×")
        XCTAssertEqual(AudioVolumeBoostProcessor.decibelString(for: 1.0), "0 dB")
        XCTAssertEqual(AudioVolumeBoostProcessor.decibelString(for: 2.0), "+6.0 dB")

        // Below threshold passes linearly; high boost is soft-limited strictly within [-1, 1]
        XCTAssertEqual(AudioVolumeBoostProcessor.applyGainAndSoftLimit(0.2, boost: 2.0), 0.4, accuracy: 0.0001)
        let boostedPos = AudioVolumeBoostProcessor.applyGainAndSoftLimit(0.5, boost: 8.0)
        let boostedNeg = AudioVolumeBoostProcessor.applyGainAndSoftLimit(-0.5, boost: 8.0)
        XCTAssertGreaterThan(boostedPos, 0.95)
        XCTAssertLessThanOrEqual(boostedPos, 1.0)
        XCTAssertLessThan(boostedNeg, -0.95)
        XCTAssertGreaterThanOrEqual(boostedNeg, -1.0)
    }

    func testReloadLivenessStateAndTimeout() {
        XCTAssertEqual(TabItem.reloadLivenessTimeout, 2.0)

        let baseline = TabItem.ReloadLivenessState(hasValidTargetURL: true)
        XCTAssertTrue(baseline.shouldRebuild)

        var probeAlive = baseline
        probeAlive.probeResponded = true
        XCTAssertFalse(probeAlive.shouldRebuild)

        var navStarted = baseline
        navStarted.navigationStarted = true
        XCTAssertFalse(navStarted.shouldRebuild)

        var cancelled = baseline
        cancelled.cancelled = true
        XCTAssertFalse(cancelled.shouldRebuild)

        var adBlockLoading = baseline
        adBlockLoading.isAdBlockBlocking = true
        XCTAssertFalse(adBlockLoading.shouldRebuild)

        var coldStart = baseline
        coldStart.isWithinColdStartWindow = true
        XCTAssertFalse(coldStart.shouldRebuild)

        var onHome = baseline
        onHome.isOnHome = true
        XCTAssertFalse(onHome.shouldRebuild)

        var destroyed = baseline
        destroyed.isDestroyed = true
        XCTAssertFalse(destroyed.shouldRebuild)

        var suspending = baseline
        suspending.isSuspendingToBlank = true
        XCTAssertFalse(suspending.shouldRebuild)

        var backgrounded = baseline
        backgrounded.isAppActive = false
        XCTAssertFalse(backgrounded.shouldRebuild)

        var noTarget = baseline
        noTarget.hasValidTargetURL = false
        XCTAssertFalse(noTarget.shouldRebuild)
    }

    func testBlankDocumentGuardAndSamePlaybackReuse() {
        let realURL = URL(string: "https://example.com/page")!
        let blankURL = URL(string: "about:blank")!
        XCTAssertTrue(TabItem.shouldIgnoreBlankDocumentCallback(
            currentWebURL: blankURL,
            tabURL: realURL,
            isOnHome: false,
            isDisplayingFailurePage: false
        ))
        XCTAssertTrue(TabItem.shouldIgnoreBlankDocumentCallback(
            currentWebURL: nil,
            tabURL: realURL,
            isOnHome: false,
            isDisplayingFailurePage: false
        ))
        XCTAssertFalse(TabItem.shouldIgnoreBlankDocumentCallback(
            currentWebURL: realURL,
            tabURL: realURL,
            isOnHome: false,
            isDisplayingFailurePage: false
        ))
        XCTAssertFalse(TabItem.shouldIgnoreBlankDocumentCallback(
            currentWebURL: blankURL,
            tabURL: nil,
            isOnHome: false,
            isDisplayingFailurePage: false
        ))
        XCTAssertFalse(TabItem.shouldIgnoreBlankDocumentCallback(
            currentWebURL: blankURL,
            tabURL: realURL,
            isOnHome: true,
            isDisplayingFailurePage: false
        ))
        XCTAssertFalse(TabItem.shouldIgnoreBlankDocumentCallback(
            currentWebURL: blankURL,
            tabURL: realURL,
            isOnHome: false,
            isDisplayingFailurePage: true
        ))

        let tabA = UUID()
        let tabB = UUID()
        let video1 = URL(string: "https://cdn.example.com/v1.m3u8")!
        let video2 = URL(string: "https://cdn.example.com/v2.m3u8")!
        XCTAssertTrue(CustomPlayerMediaItem.isSameActivePlayback(
            existingTabID: tabA,
            existingURL: video1,
            existingFailed: false,
            requestedTabID: tabA,
            requestedURL: video1
        ))
        XCTAssertFalse(CustomPlayerMediaItem.isSameActivePlayback(
            existingTabID: tabA,
            existingURL: video1,
            existingFailed: true,
            requestedTabID: tabA,
            requestedURL: video1
        ))
        XCTAssertFalse(CustomPlayerMediaItem.isSameActivePlayback(
            existingTabID: tabA,
            existingURL: video1,
            existingFailed: false,
            requestedTabID: tabA,
            requestedURL: video2
        ))
        XCTAssertFalse(CustomPlayerMediaItem.isSameActivePlayback(
            existingTabID: tabA,
            existingURL: video1,
            existingFailed: false,
            requestedTabID: tabB,
            requestedURL: video1
        ))
        XCTAssertFalse(CustomPlayerMediaItem.isSameActivePlayback(
            existingTabID: nil,
            existingURL: nil,
            existingFailed: false,
            requestedTabID: tabA,
            requestedURL: video1
        ))
    }

    func testAudioBufferedRangesAndAheadCalculation() {
        let disjoint: [(start: TimeInterval, duration: TimeInterval)] = [
            (0, 120),
            (300, 60)
        ]
        XCTAssertEqual(CustomPlayerMediaItem.effectiveBufferedEnd(ranges: disjoint, playhead: 30), 120)
        XCTAssertEqual(CustomPlayerMediaItem.effectiveBufferedEnd(ranges: disjoint, playhead: 310), 360)
        XCTAssertNil(CustomPlayerMediaItem.effectiveBufferedEnd(ranges: disjoint, playhead: 200))

        XCTAssertEqual(CustomPlayerMediaItem.bufferedDurationAhead(ranges: disjoint, playhead: 30), 90)
        XCTAssertEqual(CustomPlayerMediaItem.bufferedDurationAhead(ranges: disjoint, playhead: 310), 50)
        XCTAssertEqual(CustomPlayerMediaItem.bufferedDurationAhead(ranges: disjoint, playhead: 200), 0)

        let invalid: [(start: TimeInterval, duration: TimeInterval)] = [
            (0, .nan),
            (10, 0),
            (20, -5)
        ]
        XCTAssertNil(CustomPlayerMediaItem.effectiveBufferedEnd(ranges: invalid, playhead: 0))
        XCTAssertEqual(CustomPlayerMediaItem.bufferedDurationAhead(ranges: invalid, playhead: 0), 0)
    }

    func testSeekSafetyTimeoutAndToleranceConstants() {
        XCTAssertGreaterThanOrEqual(CustomPlayerMediaItem.seekSafetyTimeout, 12.0)
        XCTAssertEqual(CustomPlayerMediaItem.seekSafetyTimeout, 15.0)
        XCTAssertEqual(CustomPlayerMediaItem.seekLandingTolerance, 0.75)
    }

    func testDebugWebSnapshotDocumentDiagnosticsDecoding() throws {
        let legacyJSON = Data("{}".utf8)
        let legacy = try JSONDecoder().decode(DebugWebSnapshot.self, from: legacyJSON)
        XCTAssertEqual(legacy.headChildCount, 0)
        XCTAssertEqual(legacy.bodyChildCount, 0)
        XCTAssertEqual(legacy.bodyHtmlLength, 0)
        XCTAssertEqual(legacy.bodyChildTags, [])
        XCTAssertEqual(legacy.documentTransferBytes, 0)
        XCTAssertEqual(legacy.documentEncodedBytes, 0)
        XCTAssertEqual(legacy.documentDecodedBytes, 0)
        XCTAssertNil(legacy.documentResponseStatus)
        XCTAssertEqual(legacy.totalRemovedNodes, 0)

        let fullJSON = Data("""
        {
            "headChildCount": 14,
            "bodyChildCount": 2,
            "bodyHtmlLength": 1280,
            "bodyChildTags": ["div#app", "script"],
            "documentTransferBytes": 4200,
            "documentEncodedBytes": 3900,
            "documentDecodedBytes": 16500,
            "documentResponseStatus": 200,
            "totalRemovedNodes": 17
        }
        """.utf8)
        let full = try JSONDecoder().decode(DebugWebSnapshot.self, from: fullJSON)
        XCTAssertEqual(full.headChildCount, 14)
        XCTAssertEqual(full.bodyChildCount, 2)
        XCTAssertEqual(full.bodyHtmlLength, 1280)
        XCTAssertEqual(full.bodyChildTags, ["div#app", "script"])
        XCTAssertEqual(full.documentTransferBytes, 4200)
        XCTAssertEqual(full.documentEncodedBytes, 3900)
        XCTAssertEqual(full.documentDecodedBytes, 16500)
        XCTAssertEqual(full.documentResponseStatus, 200)
        XCTAssertEqual(full.totalRemovedNodes, 17)
    }

    func testHLSDownloadHelpersAndOfflineAssetRecord() throws {
        let hlsItem = CustomPlayerMediaItem(
            url: URL(string: "https://example.com/live/master.m3u8")!,
            title: "测试/视频:EP1",
            pageURL: URL(string: "https://example.com/watch/1"),
            referer: "https://example.com/watch/1",
            origin: "https://example.com",
            posterURL: nil,
            initialTime: 0,
            duration: 120,
            width: 1920,
            height: 1080,
            sourceIndex: 0,
            isLive: false,
            userAgent: "TestUA",
            customHeaders: ["X-Custom": "1", "Referer": "https://override.example/"],
            mediaKind: .video,
            artist: nil,
            album: nil,
            pageTheme: .dark
        )
        XCTAssertTrue(hlsItem.isLikelyHLS)
        XCTAssertTrue(hlsItem.canDownload)
        let headers = hlsItem.buildRequestHeaders(cookieHeader: "sid=abc")
        XCTAssertEqual(headers["X-Custom"], "1")
        XCTAssertEqual(headers["Referer"], "https://override.example/")
        XCTAssertEqual(headers["Origin"], "https://example.com")
        XCTAssertEqual(headers["User-Agent"], "TestUA")
        XCTAssertEqual(headers["Cookie"], "sid=abc")

        let liveItem = CustomPlayerMediaItem(
            url: URL(string: "https://example.com/live.m3u8")!,
            title: "Live",
            pageURL: nil,
            referer: nil,
            origin: nil,
            posterURL: nil,
            initialTime: 0,
            duration: 0,
            width: 0,
            height: 0,
            sourceIndex: 0,
            isLive: true,
            userAgent: nil,
            customHeaders: [:],
            mediaKind: .video,
            artist: nil,
            album: nil,
            pageTheme: .light
        )
        XCTAssertFalse(liveItem.canDownload)

        let localItem = CustomPlayerMediaItem(
            url: URL(fileURLWithPath: "/tmp/offline.movpkg"),
            title: "Offline",
            pageURL: nil,
            referer: nil,
            origin: nil,
            posterURL: nil,
            initialTime: 0,
            duration: 60,
            width: 1280,
            height: 720,
            sourceIndex: 0,
            isLive: false,
            userAgent: nil,
            customHeaders: [:],
            mediaKind: .video,
            artist: nil,
            album: nil,
            pageTheme: .light
        )
        XCTAssertFalse(localItem.canDownload)
        XCTAssertEqual(localItem.formatBadgeText, "离线")
        XCTAssertTrue(CustomPlayerMediaItem.isPlayableLocalMedia(url: localItem.url))
        XCTAssertTrue(CustomPlayerMediaItem.isPlayableLocalMedia(url: URL(fileURLWithPath: "/tmp/demo.mp4")))
        XCTAssertTrue(CustomPlayerMediaItem.isPlayableLocalMedia(url: URL(fileURLWithPath: "/tmp/demo.mp3")))
        XCTAssertFalse(CustomPlayerMediaItem.isPlayableLocalMedia(url: URL(fileURLWithPath: "/tmp/archive.zip")))

        XCTAssertEqual(
            CustomPlayerMediaItem.sanitizedDownloadFilename(
                title: "My/Clip:01",
                url: URL(string: "https://example.com/file.mp4")!,
                defaultExt: "mp4"
            ),
            "My_Clip_01.mp4"
        )
        XCTAssertEqual(
            HLSDownloadManager.normalizedTitle("  A/B:C  ", fallbackURL: URL(string: "https://example.com/master.m3u8")!, isAudioOnly: false),
            "A_B_C"
        )
        XCTAssertEqual(
            HLSDownloadManager.relativePathFromHome(
                for: URL(fileURLWithPath: "/var/mobile/AppHome/Library/Assets/test.movpkg"),
                homeDirectoryPath: "/var/mobile/AppHome"
            ),
            "Library/Assets/test.movpkg"
        )
        XCTAssertNil(
            HLSDownloadManager.relativePathFromHome(
                for: URL(fileURLWithPath: "/other/path/test.movpkg"),
                homeDirectoryPath: "/var/mobile/AppHome"
            )
        )

        let record = OfflineHLSAssetRecord(
            id: "hls-1",
            title: "Demo Offline",
            originalURLString: "https://example.com/v.m3u8",
            bookmarkData: Data(),
            relativePath: "Library/Assets/demo.movpkg",
            sizeBytes: 1024,
            createdAt: Date(timeIntervalSince1970: 1_700_000_000),
            isAudioOnly: false,
            duration: 95,
            width: 1280,
            height: 720,
            artist: nil,
            album: nil
        )
        let encoded = try JSONEncoder().encode(record)
        let decoded = try JSONDecoder().decode(OfflineHLSAssetRecord.self, from: encoded)
        XCTAssertEqual(decoded, record)
        let resolvedMedia = decoded.makeMediaItem(resolvedURL: URL(fileURLWithPath: "/tmp/demo.movpkg"))
        XCTAssertEqual(resolvedMedia.title, "Demo Offline")
        XCTAssertEqual(resolvedMedia.duration, 95)
        XCTAssertFalse(resolvedMedia.isAudioOnly)
        XCTAssertFalse(resolvedMedia.canDownload)

        let loopbackItem = decoded.makeMediaItem(resolvedURL: URL(string: "http://127.0.0.1:54321/hls-1/index.m3u8")!)
        XCTAssertTrue(loopbackItem.isLocalPlaybackURL)
        XCTAssertFalse(loopbackItem.canDownload)
        XCTAssertEqual(loopbackItem.formatBadgeText, "离线")
    }

    func testHLSM3U8ParserAndErrorFormatting() throws {
        let baseURL = URL(string: "https://cdn.example.com/video/master.m3u8?validfrom=1&validto=2")!
        let masterText = """
        #EXTM3U
        #EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="aac",NAME="English",DEFAULT=YES,URI="audio/eng.m3u8?tok=a"
        #EXT-X-STREAM-INF:BANDWIDTH=1500000,RESOLUTION=1280x720,CODECS="avc1.4d401f,mp4a.40.2",AUDIO="aac"
        720p/index.m3u8?tok=720
        #EXT-X-STREAM-INF:BANDWIDTH=4500000,RESOLUTION=1920x1080,CODECS="avc1.640028,mp4a.40.2",AUDIO="aac"
        1080p/index.m3u8?tok=1080
        """
        guard case .master(let master) = try HLSM3U8Parser.parse(text: masterText, baseURL: baseURL) else {
            return XCTFail("Expected master playlist")
        }
        let best = try XCTUnwrap(master.bestVariant())
        XCTAssertEqual(best.width, 1920)
        XCTAssertEqual(best.height, 1080)
        XCTAssertEqual(best.codecs, "avc1.640028,mp4a.40.2")
        XCTAssertEqual(best.url.absoluteString, "https://cdn.example.com/video/1080p/index.m3u8?tok=1080")
        let audio = try XCTUnwrap(master.matchingAudioRendition(for: best))
        XCTAssertEqual(audio.url.absoluteString, "https://cdn.example.com/video/audio/eng.m3u8?tok=a")

        let mediaBase = URL(string: "https://cdn.example.com/video/1080p/index.m3u8")!
        let mediaText = """
        \u{FEFF}#EXTM3U
        #EXT-X-VERSION:7
        #EXT-X-TARGETDURATION:6
        #EXT-X-MEDIA-SEQUENCE:10
        #EXT-X-MAP:URI="init.mp4"
        #EXT-X-KEY:METHOD=AES-128,URI="https://keys.example.com/k.bin",IV=0x0000000000000000000000000000000a
        #EXTINF:5.500,
        seg-1.m4s?sig=1
        #EXT-X-DISCONTINUITY
        #EXT-X-KEY:METHOD=NONE
        #EXT-X-BYTERANGE:1000@0
        #EXTINF:4.000,
        packed.m4s
        #EXT-X-BYTERANGE:500
        #EXTINF:3.000,
        packed.m4s
        #EXT-X-ENDLIST
        """
        guard case .media(let media) = try HLSM3U8Parser.parse(text: mediaText, baseURL: mediaBase) else {
            return XCTFail("Expected media playlist")
        }
        XCTAssertTrue(media.usesFragmentedMP4)
        XCTAssertEqual(media.segments.count, 3)
        XCTAssertEqual(media.totalDuration, 12.5, accuracy: 0.001)
        XCTAssertEqual(media.segments[0].sequenceNumber, 10)
        XCTAssertEqual(media.segments[0].encryptionKey?.iv, HLSM3U8Parser.sequenceIV(for: 10))
        XCTAssertTrue(media.segments[1].isDiscontinuity)
        XCTAssertNil(media.segments[1].encryptionKey)
        XCTAssertEqual(media.segments[1].byteRange, HLSByteRange(length: 1000, offset: 0))
        XCTAssertEqual(media.segments[2].byteRange, HLSByteRange(length: 500, offset: 1000))

        let rewritten = HLSM3U8Parser.rewriteMediaPlaylist(
            playlist: media,
            segmentFilenames: ["vid_seg_00000.m4s", "vid_seg_00001.m4s", "vid_seg_00002.m4s"],
            initMapFilenames: [0: "vid_init_0.mp4"]
        )
        XCTAssertTrue(rewritten.contains("#EXT-X-MAP:URI=\"vid_init_0.mp4\""))
        XCTAssertFalse(rewritten.contains("#EXT-X-KEY"))
        XCTAssertFalse(rewritten.contains("#EXT-X-BYTERANGE"))
        XCTAssertTrue(rewritten.contains("#EXT-X-ENDLIST"))

        XCTAssertThrowsError(try HLSM3U8Parser.parse(text: "<html>blocked</html>", baseURL: mediaBase))
        XCTAssertThrowsError(try HLSM3U8Parser.parse(text: "#EXTM3U\n#EXT-X-KEY:METHOD=SAMPLE-AES,URI=\"skd://x\"\n#EXTINF:4,\nseg.ts", baseURL: mediaBase))

        let http403 = HLSDownloadManager.formatHTTPError(statusCode: 403)
        XCTAssertTrue(http403.localizedDescription.contains("403"))
        let genericErr = NSError(domain: "AVFoundationErrorDomain", code: -11800, userInfo: [NSLocalizedDescriptionKey: "未知错误"])
        let formattedGeneric = HLSDownloadManager.formatNetworkError(genericErr)
        XCTAssertTrue(formattedGeneric.localizedDescription.contains("-11800"))
    }

    func testHLSTSDemuxerAndMuxHelpers() {
        // Test Annex-B NALU splitting (both 4-byte and 3-byte start codes)
        let sps = Data([0x67, 0x42, 0x00, 0x1E])
        let pps = Data([0x68, 0xCE, 0x38, 0x80])
        let idr = Data([0x65, 0x88, 0x84, 0x21])
        var annexB = Data([0x00, 0x00, 0x00, 0x01])
        annexB.append(sps)
        annexB.append(contentsOf: [0x00, 0x00, 0x01])
        annexB.append(pps)
        annexB.append(contentsOf: [0x00, 0x00, 0x00, 0x01])
        annexB.append(idr)

        let nalus = HLSTSDemuxer.splitAnnexBNALUs(annexB)
        XCTAssertEqual(nalus.count, 3)
        XCTAssertEqual(nalus[0], sps)
        XCTAssertEqual(nalus[1], pps)
        XCTAssertEqual(nalus[2], idr)

        // Test ADTS AAC frame parsing (7-byte header + 4-byte payload = 11 bytes, 44100Hz, stereo, AAC-LC)
        let rawAAC = Data([0x21, 0x10, 0x04, 0x60])
        let adtsFrame = Data([
            0xFF, 0xF1, 0x50, 0x80, 0x01, 0x7F, 0xFC
        ]) + rawAAC
        let adtsParsed = HLSTSDemuxer.parseADTSFrames(adtsFrame)
        XCTAssertEqual(adtsParsed.count, 1)
        XCTAssertEqual(adtsParsed[0].sampleRate, 44100)
        XCTAssertEqual(adtsParsed[0].channelCount, 2)
        XCTAssertEqual(adtsParsed[0].audioObjectType, 2)
        XCTAssertEqual(adtsParsed[0].payload, rawAAC)

        // Test ESDS magic cookie structure (27 bytes total for 2-byte ASC)
        let cookie = HLSTSDemuxer.buildESDSMagicCookie(audioObjectType: 2, sampleRateIndex: 4, channelConfig: 2)
        XCTAssertEqual(cookie.count, 27)
        XCTAssertEqual(cookie[0], 0x03)
        XCTAssertEqual(cookie[1], 0x19)
        XCTAssertEqual(cookie[5], 0x04)
        XCTAssertEqual(cookie[6], 0x11)
        XCTAssertEqual(cookie[20], 0x05)
        XCTAssertEqual(cookie[21], 0x02)
        XCTAssertEqual(cookie[22], 0x12)
        XCTAssertEqual(cookie[23], 0x10)
        XCTAssertEqual(cookie[24], 0x06)

        // Helper to wrap payload in a 188-byte MPEG-TS packet (uses adaptation field stuffing for PES packets)
        func makeTSPacket(pid: UInt16, pusi: Bool, payload: Data, useAdaptationStuffing: Bool = false) -> Data {
            if useAdaptationStuffing && payload.count < 184 {
                let stuffTotal = 184 - payload.count
                var pkt = Data([
                    0x47,
                    UInt8((pusi ? 0x40 : 0x00) | Int((pid >> 8) & 0x1F)),
                    UInt8(pid & 0xFF),
                    0x30
                ])
                if stuffTotal == 1 {
                    pkt.append(0x00)
                } else {
                    pkt.append(UInt8(stuffTotal - 1))
                    pkt.append(0x00)
                    if stuffTotal > 2 {
                        pkt.append(Data(repeating: 0xFF, count: stuffTotal - 2))
                    }
                }
                pkt.append(payload)
                return pkt
            }
            var pkt = Data([
                0x47,
                UInt8((pusi ? 0x40 : 0x00) | Int((pid >> 8) & 0x1F)),
                UInt8(pid & 0xFF),
                0x10
            ])
            pkt.append(payload)
            if pkt.count < 188 {
                pkt.append(Data(repeating: 0xFF, count: 188 - pkt.count))
            }
            return Data(pkt.prefix(188))
        }

        func makePES(streamID: UInt8, pts90k: Int64, payload: Data, includeLength: Bool = false) -> Data {
            let p0 = UInt8(0x21 | (((pts90k >> 30) & 0x07) << 1))
            let p1 = UInt8((pts90k >> 22) & 0xFF)
            let p2 = UInt8(0x01 | (((pts90k >> 15) & 0x7F) << 1))
            let p3 = UInt8((pts90k >> 7) & 0xFF)
            let p4 = UInt8(0x01 | ((pts90k & 0x7F) << 1))
            let pesLen = includeLength ? (8 + payload.count) : 0
            var pes = Data([
                0x00, 0x00, 0x01, streamID,
                UInt8((pesLen >> 8) & 0xFF), UInt8(pesLen & 0xFF),
                0x80, 0x80, 0x05, p0, p1, p2, p3, p4
            ])
            pes.append(payload)
            return pes
        }

        var tsStream = Data()
        // PAT -> PMT PID 0x1000
        tsStream.append(makeTSPacket(pid: 0x0000, pusi: true, payload: Data([
            0x00, 0x00, 0xB0, 0x0D, 0x00, 0x01, 0xC1, 0x00, 0x00,
            0x00, 0x01, 0xF0, 0x00,
            0x00, 0x00, 0x00, 0x00
        ])))
        // PMT -> H.264 video PID 0x0100, AAC audio PID 0x0101
        tsStream.append(makeTSPacket(pid: 0x1000, pusi: true, payload: Data([
            0x00, 0x02, 0xB0, 0x17, 0x00, 0x01, 0xC1, 0x00, 0x00,
            0xE1, 0x00, 0xF0, 0x00,
            0x1B, 0xE1, 0x00, 0xF0, 0x00,
            0x0F, 0xE1, 0x01, 0xF0, 0x00,
            0x00, 0x00, 0x00, 0x00
        ])))
        tsStream.append(makeTSPacket(pid: 0x0100, pusi: true, payload: makePES(streamID: 0xE0, pts90k: 90_000, payload: annexB), useAdaptationStuffing: true))
        tsStream.append(makeTSPacket(pid: 0x0101, pusi: true, payload: makePES(streamID: 0xC0, pts90k: 90_000, payload: adtsFrame, includeLength: true), useAdaptationStuffing: true))

        let demux = HLSTSDemuxer()
        _ = demux.feedSegment(tsStream)
        let flushed = demux.flush()
        XCTAssertEqual(demux.pmtPID, 0x1000)
        XCTAssertEqual(demux.videoPID, 0x0100)
        XCTAssertEqual(demux.audioPID, 0x0101)
        XCTAssertEqual(demux.videoCodec, .h264)
        XCTAssertEqual(demux.h264SPS, sps)
        XCTAssertEqual(demux.h264PPS, pps)
        XCTAssertEqual(flushed.video.count, 1)
        XCTAssertTrue(flushed.video[0].isKeyframe)
        XCTAssertEqual(flushed.video[0].pts90k, 90_000)
        XCTAssertEqual(flushed.video[0].payload, Data([0x00, 0x00, 0x00, 0x04]) + idr)
        XCTAssertEqual(flushed.audio.count, 1)
        XCTAssertEqual(flushed.audio[0].pts90k, 90_000)
        XCTAssertEqual(flushed.audio[0].payload, rawAAC)
    }

    func testVideoPlayerCrossTabReuseWhileAudioStaysTabScoped() {
        let tabA = UUID()
        let tabB = UUID()
        let videoURL = URL(string: "https://cdn.example.com/movie.m3u8")!
        let otherVideoURL = URL(string: "https://cdn.example.com/other.m3u8")!
        let videoItem = CustomPlayerMediaItem.parse(
            from: ["url": videoURL.absoluteString, "title": "Movie"],
            fallbackPageURL: URL(string: "https://example.com")
        )!

        let playerVC = CustomVideoPlayerViewController(item: videoItem, candidates: [videoItem], ownerTabID: tabA)
        XCTAssertTrue(playerVC.canReuse(for: tabA, url: videoURL))
        XCTAssertTrue(playerVC.canReuse(for: tabB, url: videoURL))
        XCTAssertFalse(playerVC.canReuse(for: tabB, url: otherVideoURL))
    }

    func test4KSeekToleranceMemoryCapAndDecoderErrorHelpers() {
        let uhd = CGSize(width: 3840, height: 2160)
        let qhd = CGSize(width: 2560, height: 1440)
        let fhd = CGSize(width: 1920, height: 1080)

        XCTAssertEqual(CustomPlayerMediaItem.preferredSeekToleranceSeconds(isHLS: false, isLocal: false, presentationSize: uhd), 0.5)
        XCTAssertEqual(CustomPlayerMediaItem.preferredSeekToleranceSeconds(isHLS: true, isLocal: false, presentationSize: uhd), 0.5)
        XCTAssertEqual(CustomPlayerMediaItem.preferredSeekToleranceSeconds(isHLS: false, isLocal: false, presentationSize: fhd), 0.0)
        XCTAssertEqual(CustomPlayerMediaItem.preferredSeekToleranceSeconds(isHLS: true, isLocal: false, presentationSize: fhd), 0.2)
        XCTAssertEqual(CustomPlayerMediaItem.preferredSeekToleranceSeconds(isHLS: false, isLocal: true, presentationSize: uhd), 0.0)

        XCTAssertEqual(CustomPlayerMediaItem.memoryPressureBufferCap(configuredSeconds: 180, presentationSize: uhd), 12.0)
        XCTAssertEqual(CustomPlayerMediaItem.memoryPressureBufferCap(configuredSeconds: 180, presentationSize: qhd), 18.0)
        XCTAssertEqual(CustomPlayerMediaItem.memoryPressureBufferCap(configuredSeconds: 180, presentationSize: fhd), 25.0)
        XCTAssertEqual(CustomPlayerMediaItem.memoryPressureBufferCap(configuredSeconds: 8, presentationSize: uhd), 8.0)

        XCTAssertTrue(CustomPlayerMediaItem.isRecoverableDecoderErrorCode(-11819))
        XCTAssertTrue(CustomPlayerMediaItem.isRecoverableDecoderErrorCode(-12911))
        XCTAssertTrue(CustomPlayerMediaItem.isRecoverableDecoderErrorCode(-12902))
        XCTAssertFalse(CustomPlayerMediaItem.isRecoverableDecoderErrorCode(-11850))
        XCTAssertFalse(CustomPlayerMediaItem.isRecoverableDecoderErrorCode(-1100))

        XCTAssertEqual(CustomPlayerMediaItem.formatErrorLogHint(statusCode: 403, domain: "CoreMediaErrorDomain"), "HTTP 403")
        XCTAssertEqual(CustomPlayerMediaItem.formatErrorLogHint(statusCode: -1009, domain: "NSURLErrorDomain"), "NSURLErrorDomain -1009")
        XCTAssertEqual(CustomPlayerMediaItem.formatErrorLogHint(statusCode: -1001, domain: nil), "-1001")
        XCTAssertEqual(CustomPlayerMediaItem.formatErrorLogHint(statusCode: 0, domain: "AVFoundationErrorDomain"), "AVFoundationErrorDomain")
        XCTAssertEqual(CustomPlayerMediaItem.formatErrorLogHint(statusCode: 0, domain: nil, comment: "The Internet connection appears to be offline."), "The Internet connection appears to be offline.")
        XCTAssertNil(CustomPlayerMediaItem.formatErrorLogHint(statusCode: 0, domain: nil))

        XCTAssertEqual(CustomPlayerMediaItem.classifyErrorCode(NSURLErrorNotConnectedToInternet), .noNetwork)
        XCTAssertEqual(CustomPlayerMediaItem.classifyErrorCode(NSURLErrorTimedOut), .networkTimeout)
        XCTAssertEqual(CustomPlayerMediaItem.classifyErrorCode(NSURLErrorCannotFindHost), .dnsFailure)
        XCTAssertEqual(CustomPlayerMediaItem.classifyErrorCode(NSURLErrorCannotConnectToHost), .cannotConnect)
        XCTAssertEqual(CustomPlayerMediaItem.classifyErrorCode(NSURLErrorServerCertificateUntrusted), .sslOrHijacked)
        XCTAssertEqual(CustomPlayerMediaItem.classifyErrorCode(NSURLErrorAppTransportSecurityRequiresSecureConnection), .sslOrHijacked)
        XCTAssertEqual(CustomPlayerMediaItem.classifyErrorCode(403), .httpError(403))
        XCTAssertEqual(CustomPlayerMediaItem.classifyErrorCode(-12911), .decoderFreeze)
        XCTAssertEqual(CustomPlayerMediaItem.classifyErrorCode(-11819), .mediaServicesReset)

        XCTAssertEqual(CustomPlayerMediaItem.classifyErrorComment("The Internet connection appears to be offline."), .noNetwork)
        XCTAssertEqual(CustomPlayerMediaItem.classifyErrorComment("The request timed out."), .networkTimeout)
        XCTAssertEqual(CustomPlayerMediaItem.classifyErrorComment("SSL error occurred"), .sslOrHijacked)
        XCTAssertNil(CustomPlayerMediaItem.classifyErrorComment("generic error"))

        XCTAssertEqual(CustomPlayerMediaItem.classifyHTTPProbeResult(statusCode: 200, contentType: "text/html; charset=utf-8", errorCode: nil), .captivePortal)
        XCTAssertEqual(CustomPlayerMediaItem.classifyHTTPProbeResult(statusCode: 206, contentType: "video/mp4", errorCode: nil), .unknown)
        XCTAssertEqual(CustomPlayerMediaItem.classifyHTTPProbeResult(statusCode: 403, contentType: "text/plain", errorCode: nil), .httpError(403))
        XCTAssertEqual(CustomPlayerMediaItem.classifyHTTPProbeResult(statusCode: nil, contentType: nil, errorCode: NSURLErrorNotConnectedToInternet), .noNetwork)

        XCTAssertTrue(CustomPlayerMediaItem.isFatalNetworkDiagnosis(.noNetwork))
        XCTAssertTrue(CustomPlayerMediaItem.isFatalNetworkDiagnosis(.captivePortal))
        XCTAssertTrue(CustomPlayerMediaItem.isFatalNetworkDiagnosis(.dnsFailure))
        XCTAssertTrue(CustomPlayerMediaItem.isFatalNetworkDiagnosis(.sslOrHijacked))
        XCTAssertTrue(CustomPlayerMediaItem.isFatalNetworkDiagnosis(.httpError(403)))
        XCTAssertFalse(CustomPlayerMediaItem.isFatalNetworkDiagnosis(.networkTimeout))
        XCTAssertFalse(CustomPlayerMediaItem.isFatalNetworkDiagnosis(.decoderFreeze))
        XCTAssertFalse(CustomPlayerMediaItem.isFatalNetworkDiagnosis(.httpError(502)))

        XCTAssertTrue(CustomPlayerMediaItem.diagnosisMessage(for: .noNetwork).contains("Wi-Fi"))
        XCTAssertTrue(CustomPlayerMediaItem.diagnosisMessage(for: .captivePortal).contains("网页"))
        XCTAssertTrue(CustomPlayerMediaItem.diagnosisMessage(for: .decoderFreeze).contains("解码器"))
        XCTAssertTrue(CustomPlayerMediaItem.diagnosisMessage(for: .httpError(403)).contains("HTTP 403"))
        XCTAssertTrue(CustomPlayerMediaItem.diagnosisMessage(for: .unknown, fallbackHint: "NSURLErrorDomain -1009").contains("-1009"))
    }

    func testBrowserAndPlayerOrientationSync() {
        XCTAssertEqual(CustomPlayerOrientationManager.supportedOrientations, .allButUpsideDown)

        // Auto-rotate on fullscreen entry only when enabled, landscape video, not already rotated, and currently in portrait
        XCTAssertTrue(CustomPlayerOrientationManager.resolveShouldAutoRotateToLandscape(
            settingEnabled: true,
            isLandscapeMedia: true,
            didAutoRotateForItem: false,
            isAlreadyLandscape: false
        ))
        XCTAssertFalse(CustomPlayerOrientationManager.resolveShouldAutoRotateToLandscape(
            settingEnabled: true,
            isLandscapeMedia: true,
            didAutoRotateForItem: false,
            isAlreadyLandscape: true
        ))
        XCTAssertFalse(CustomPlayerOrientationManager.resolveShouldAutoRotateToLandscape(
            settingEnabled: false,
            isLandscapeMedia: true,
            didAutoRotateForItem: false,
            isAlreadyLandscape: false
        ))
        XCTAssertFalse(CustomPlayerOrientationManager.resolveShouldAutoRotateToLandscape(
            settingEnabled: true,
            isLandscapeMedia: false,
            didAutoRotateForItem: false,
            isAlreadyLandscape: false
        ))

        // Restore portrait on exit only when fullscreen entry forced auto-rotation from portrait AND device isn't held in landscape
        XCTAssertTrue(CustomPlayerOrientationManager.resolveShouldRestorePortraitOnExit(
            didForceAutoRotateFromPortrait: true,
            deviceIsLandscape: false
        ))
        XCTAssertFalse(CustomPlayerOrientationManager.resolveShouldRestorePortraitOnExit(
            didForceAutoRotateFromPortrait: true,
            deviceIsLandscape: true
        ))
        XCTAssertFalse(CustomPlayerOrientationManager.resolveShouldRestorePortraitOnExit(
            didForceAutoRotateFromPortrait: false,
            deviceIsLandscape: false
        ))
        XCTAssertFalse(CustomPlayerOrientationManager.resolveShouldRestorePortraitOnExit(
            didForceAutoRotateFromPortrait: false,
            deviceIsLandscape: true
        ))

        XCTAssertTrue(CustomPlayerOrientationManager.mask(.allButUpsideDown, contains: .portrait))
        XCTAssertTrue(CustomPlayerOrientationManager.mask(.allButUpsideDown, contains: .landscapeLeft))
        XCTAssertTrue(CustomPlayerOrientationManager.mask(.allButUpsideDown, contains: .landscapeRight))
        XCTAssertFalse(CustomPlayerOrientationManager.mask(.allButUpsideDown, contains: .portraitUpsideDown))
        XCTAssertTrue(CustomPlayerOrientationManager.mask(.landscape, contains: .landscapeLeft))
        XCTAssertTrue(CustomPlayerOrientationManager.mask(.landscape, contains: .landscapeRight))
        XCTAssertFalse(CustomPlayerOrientationManager.mask(.landscape, contains: .portrait))

        XCTAssertEqual(CustomPlayerOrientationManager.resolvePreferredLandscapeMask(for: .portrait, allowLandscapeMask: true), .landscape)
        XCTAssertEqual(CustomPlayerOrientationManager.resolvePreferredLandscapeMask(for: .landscapeRight, allowLandscapeMask: false), .landscapeLeft)
        XCTAssertEqual(CustomPlayerOrientationManager.resolvePreferredLandscapeMask(for: .landscapeLeft, allowLandscapeMask: false), .landscapeRight)

        XCTAssertEqual(
            CustomPlayerOrientationManager.resolveRestorePortraitMask(
                didForceAutoRotateFromPortrait: true,
                deviceOrientation: .portrait,
                sceneOrientation: .landscapeRight
            ),
            .portrait
        )
        XCTAssertNil(
            CustomPlayerOrientationManager.resolveRestorePortraitMask(
                didForceAutoRotateFromPortrait: true,
                deviceOrientation: .portrait,
                sceneOrientation: .portrait
            )
        )
        XCTAssertNil(
            CustomPlayerOrientationManager.resolveRestorePortraitMask(
                didForceAutoRotateFromPortrait: true,
                deviceOrientation: .landscapeLeft,
                sceneOrientation: .landscapeRight
            )
        )
        XCTAssertNil(
            CustomPlayerOrientationManager.resolveRestorePortraitMask(
                didForceAutoRotateFromPortrait: false,
                deviceOrientation: .portrait,
                sceneOrientation: .landscapeRight
            )
        )
    }

    func testContextMenuAllowsFreeTextSelectionAndExtractsLinkText() {
        let script = TabItem.coreContextMenuScriptSource
        XCTAssertFalse(script.contains("* { -webkit-touch-callout: none !important; }"))
        XCTAssertTrue(script.contains("user-select: text !important"))
        XCTAssertTrue(script.contains("a[href], a[href] *, img, video"))
        XCTAssertTrue(script.contains("if (info.linkHref || info.imgSrc)"))
        XCTAssertTrue(script.contains("getAttribute('aria-label')"))
        XCTAssertTrue(script.contains("getAttribute('alt')"))
        XCTAssertTrue(script.contains("selectstart"))
    }

    func testVolumeHUDDescriptor() {
        let muted = CustomPlayerMediaItem.volumeHUDDescriptor(for: 0)
        XCTAssertEqual(muted.iconName, "speaker.slash.fill")
        XCTAssertEqual(muted.text, "音量 0%")
        XCTAssertEqual(muted.progress, 0, accuracy: 0.001)

        let mid = CustomPlayerMediaItem.volumeHUDDescriptor(for: 0.5)
        XCTAssertEqual(mid.iconName, "speaker.wave.2.fill")
        XCTAssertEqual(mid.text, "音量 50%")
        XCTAssertEqual(mid.progress, 0.5, accuracy: 0.001)

        let full = CustomPlayerMediaItem.volumeHUDDescriptor(for: 1.2)
        XCTAssertEqual(full.iconName, "speaker.wave.3.fill")
        XCTAssertEqual(full.text, "音量 100%")
        XCTAssertEqual(full.progress, 1.0, accuracy: 0.001)
    }

    func testReloadStrategyAndCacheDataTypes() {
        let pageURL = URL(string: "https://example.com/article")!
        let otherURL = URL(string: "https://other.com/page")!

        XCTAssertEqual(
            TabItem.resolveReloadStrategy(
                targetURL: pageURL,
                webViewURL: pageURL,
                hasCommittedCurrentPage: true,
                hasCurrentBackForwardItem: true,
                isDisplayingFailurePage: false,
                isReloadAfterTermination: false
            ),
            .reloadFromOrigin
        )
        XCTAssertEqual(
            TabItem.resolveReloadStrategy(
                targetURL: pageURL,
                webViewURL: pageURL,
                hasCommittedCurrentPage: false,
                hasCurrentBackForwardItem: true,
                isDisplayingFailurePage: false,
                isReloadAfterTermination: false
            ),
            .loadIgnoringLocalCache(pageURL)
        )
        XCTAssertEqual(
            TabItem.resolveReloadStrategy(
                targetURL: pageURL,
                webViewURL: pageURL,
                hasCommittedCurrentPage: true,
                hasCurrentBackForwardItem: false,
                isDisplayingFailurePage: false,
                isReloadAfterTermination: false
            ),
            .loadIgnoringLocalCache(pageURL)
        )
        XCTAssertEqual(
            TabItem.resolveReloadStrategy(
                targetURL: pageURL,
                webViewURL: pageURL,
                hasCommittedCurrentPage: true,
                hasCurrentBackForwardItem: true,
                isDisplayingFailurePage: false,
                isReloadAfterTermination: false,
                forceFreshRequest: true
            ),
            .loadIgnoringLocalCache(pageURL)
        )
        XCTAssertEqual(
            TabItem.resolveReloadStrategy(
                targetURL: pageURL,
                webViewURL: otherURL,
                hasCommittedCurrentPage: true,
                hasCurrentBackForwardItem: true,
                isDisplayingFailurePage: false,
                isReloadAfterTermination: false
            ),
            .loadIgnoringLocalCache(pageURL)
        )
        XCTAssertEqual(
            TabItem.resolveReloadStrategy(
                targetURL: pageURL,
                webViewURL: pageURL,
                hasCommittedCurrentPage: true,
                hasCurrentBackForwardItem: true,
                isDisplayingFailurePage: true,
                isReloadAfterTermination: false
            ),
            .loadIgnoringLocalCache(pageURL)
        )
        XCTAssertEqual(
            TabItem.resolveReloadStrategy(
                targetURL: pageURL,
                webViewURL: pageURL,
                hasCommittedCurrentPage: true,
                hasCurrentBackForwardItem: true,
                isDisplayingFailurePage: false,
                isReloadAfterTermination: true
            ),
            .loadIgnoringLocalCache(pageURL)
        )
        XCTAssertEqual(
            TabItem.resolveReloadStrategy(
                targetURL: nil,
                webViewURL: nil,
                hasCommittedCurrentPage: false,
                hasCurrentBackForwardItem: false,
                isDisplayingFailurePage: false,
                isReloadAfterTermination: false
            ),
            .reloadFallback
        )

        let dormantTab = TabItem(initialHost: "example.com", isDormant: true)
        XCTAssertTrue(dormantTab.isDormantRestoreTab)
        dormantTab.restoreSession(url: pageURL, title: "Example")
        XCTAssertTrue(dormantTab.hasPendingRestoreURL)
        let restored = dormantTab.consumePendingRestoreURL()
        XCTAssertEqual(restored, pageURL)
        XCTAssertFalse(dormantTab.hasPendingRestoreURL)
        XCTAssertFalse(dormantTab.isDormantRestoreTab)
        dormantTab.destroy()

        let normalTypes = WebsiteCleaner.cacheDataTypes(includeServiceWorkers: false)
        XCTAssertTrue(normalTypes.contains(WKWebsiteDataTypeDiskCache))
        XCTAssertTrue(normalTypes.contains(WKWebsiteDataTypeMemoryCache))
        XCTAssertFalse(normalTypes.contains(WKWebsiteDataTypeCookies))
        XCTAssertFalse(normalTypes.contains(WKWebsiteDataTypeLocalStorage))
        XCTAssertFalse(normalTypes.contains(WKWebsiteDataTypeServiceWorkerRegistrations))

        let deepTypes = WebsiteCleaner.cacheDataTypes(includeServiceWorkers: true)
        XCTAssertTrue(deepTypes.contains(WKWebsiteDataTypeDiskCache))
        XCTAssertTrue(deepTypes.contains(WKWebsiteDataTypeServiceWorkerRegistrations))
        XCTAssertFalse(deepTypes.contains(WKWebsiteDataTypeCookies))
        XCTAssertFalse(deepTypes.contains(WKWebsiteDataTypeLocalStorage))
    }

    func testBlankDocumentProbeRecoveryHelper() {
        let pageURL = URL(string: "https://example.com/post")!
        XCTAssertTrue(TabItem.shouldRecoverBlankDocumentProbe(
            probeHref: "about:blank",
            nodeCount: 3,
            readyState: "complete",
            tabURL: pageURL
        ))
        XCTAssertTrue(TabItem.shouldRecoverBlankDocumentProbe(
            probeHref: "",
            nodeCount: 0,
            readyState: "complete",
            tabURL: pageURL
        ))
        XCTAssertTrue(TabItem.shouldRecoverBlankDocumentProbe(
            probeHref: "https://example.com/post",
            nodeCount: 3,
            readyState: "complete",
            tabURL: pageURL
        ))
        XCTAssertFalse(TabItem.shouldRecoverBlankDocumentProbe(
            probeHref: "https://example.com/post",
            nodeCount: 3,
            readyState: "loading",
            tabURL: pageURL
        ))
        XCTAssertFalse(TabItem.shouldRecoverBlankDocumentProbe(
            probeHref: "https://example.com/post",
            nodeCount: 120,
            readyState: "complete",
            tabURL: pageURL
        ))
        XCTAssertFalse(TabItem.shouldRecoverBlankDocumentProbe(
            probeHref: "about:blank",
            nodeCount: 3,
            readyState: "complete",
            tabURL: nil
        ))
    }

    func testSeekTargetBufferedHelper() {
        let ranges: [(start: TimeInterval, duration: TimeInterval)] = [
            (start: 10, duration: 20),
            (start: 50, duration: 0.1),
            (start: .nan, duration: 10)
        ]
        XCTAssertTrue(CustomPlayerMediaItem.isSeekTargetBuffered(ranges: ranges, target: 10))
        XCTAssertTrue(CustomPlayerMediaItem.isSeekTargetBuffered(ranges: ranges, target: 29.75))
        XCTAssertFalse(CustomPlayerMediaItem.isSeekTargetBuffered(ranges: ranges, target: 29.9))
        XCTAssertFalse(CustomPlayerMediaItem.isSeekTargetBuffered(ranges: ranges, target: 9.9))
        XCTAssertFalse(CustomPlayerMediaItem.isSeekTargetBuffered(ranges: ranges, target: 50.0))
        XCTAssertFalse(CustomPlayerMediaItem.isSeekTargetBuffered(ranges: ranges, target: .infinity))
        XCTAssertFalse(CustomPlayerMediaItem.isSeekTargetBuffered(ranges: [], target: 0))
    }

    func testDownloadScriptHandlesRemoteAnchorDownloadLinks() {
        let script = TabItem.coreDownloadScriptSource
        XCTAssertTrue(script.contains("sendRemoteDownload"))
        XCTAssertTrue(script.contains("handleAnchorDownload"))
        XCTAssertTrue(script.contains("url: url"))
        XCTAssertTrue(script.contains("filename: filename || ''"))
        XCTAssertTrue(script.contains("if (handleAnchorDownload(el))"))
    }

    func testScriptDataStoreGenerationTracksMutations() {
        let store = ScriptDataStore.shared
        let sid = "test_gen_\(UUID().uuidString)"
        defer { store.clearDataForScript(scriptId: sid) }

        let g0 = store.generation(forScriptId: sid)
        store.setValue(scriptId: sid, name: "cfg", value: ["enabled": true])
        let g1 = store.generation(forScriptId: sid)
        XCTAssertNotEqual(g0, g1)

        store.deleteValue(scriptId: sid, name: "cfg")
        let g2 = store.generation(forScriptId: sid)
        XCTAssertNotEqual(g1, g2)

        store.setValue(scriptId: sid, name: "cfg", value: "abc")
        let g3 = store.generation(forScriptId: sid)
        store.clearDataForScript(scriptId: sid)
        let g4 = store.generation(forScriptId: sid)
        XCTAssertNotEqual(g3, g4)
    }

    func testCustomSearchEngineTemplateAndStore() {
        XCTAssertTrue(CustomSearchEngine.isValidTemplate("https://duckduckgo.com/?q=%s"))
        XCTAssertFalse(CustomSearchEngine.isValidTemplate("https://duckduckgo.com/?q=test"))
        XCTAssertFalse(CustomSearchEngine.isValidTemplate("ftp://example.com/?q=%s"))
        XCTAssertFalse(CustomSearchEngine.isValidTemplate("javascript:%s"))

        let encodedURL = CustomSearchEngine.buildSearchURL(
            template: "https://example.com/search?q=%s",
            query: "a&b c#d?e=f+g"
        )
        XCTAssertNotNil(encodedURL)
        XCTAssertEqual(encodedURL?.scheme, "https")
        XCTAssertEqual(encodedURL?.host, "example.com")
        let rawQuery = encodedURL?.query ?? ""
        XCTAssertTrue(rawQuery.contains("a%26b%20c%23d%3Fe%3Df%2Bg"))

        let suiteName = "test.search.engine.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let store = SearchEngineStore(defaults: defaults)
        XCTAssertEqual(store.currentEngine, .google)
        XCTAssertNil(store.currentCustomEngine)

        let added = store.addCustomEngine(name: "Kagi", urlTemplate: "https://kagi.com/search?q=%s")
        XCTAssertNotNil(added)
        let engineId = added!.id
        store.selectCustom(id: engineId)
        XCTAssertEqual(store.currentEngineDisplayName, "Kagi")
        XCTAssertEqual(store.searchURL(query: "swift")?.host, "kagi.com")

        XCTAssertTrue(store.updateCustomEngine(id: engineId, name: "Startpage", urlTemplate: "https://www.startpage.com/sp/search?query=%s"))
        XCTAssertEqual(store.currentEngineDisplayName, "Startpage")
        XCTAssertEqual(store.searchURL(query: "ios")?.host, "www.startpage.com")

        store.selectBuiltIn(.bing)
        XCTAssertNil(store.currentCustomEngine)
        XCTAssertEqual(store.currentEngine, .bing)

        store.selectCustom(id: engineId)
        store.deleteCustomEngine(id: engineId)
        XCTAssertNil(store.currentCustomEngine)
        XCTAssertTrue(store.customEngines.isEmpty)
        XCTAssertEqual(store.currentEngine, .bing)
    }

    func testSubtitleParserSRTVTTASSAndOffset() {
        let srt = """
        1
        00:00:01,500 --> 00:00:03,000
        <i>Hello</i>
        World

        2
        00:00:05,000 --> 00:00:07,200
        Second line
        """
        let srtCues = CustomPlayerSubtitleParser.parse(content: srt, fileExtension: "srt")
        XCTAssertEqual(srtCues.count, 2)
        XCTAssertEqual(srtCues[0].text, "Hello\nWorld")
        XCTAssertEqual(CustomPlayerSubtitleParser.activeText(in: srtCues, at: 2.0), "Hello\nWorld")
        XCTAssertNil(CustomPlayerSubtitleParser.activeText(in: srtCues, at: 4.0))
        XCTAssertEqual(CustomPlayerSubtitleParser.activeText(in: srtCues, at: 3.0, offset: 1.0), "Hello\nWorld")
        XCTAssertEqual(CustomPlayerSubtitleParser.activeText(in: srtCues, at: 4.5, offset: -1.0), "Second line")

        let vtt = """
        WEBVTT

        NOTE comment block

        00:01.000 --> 00:03.500 align:start
        VTT cue
        """
        let vttCues = CustomPlayerSubtitleParser.parse(content: vtt, fileExtension: "vtt")
        XCTAssertEqual(vttCues.count, 1)
        XCTAssertEqual(vttCues[0].start, 1.0, accuracy: 0.001)
        XCTAssertEqual(vttCues[0].text, "VTT cue")

        let ass = """
        [Events]
        Format: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text
        Dialogue: 0,0:00:10.00,0:00:14.50,Default,,0,0,0,,{\\i1}First\\NSecond, with comma
        Dialogue: 0,0:00:15.00,0:00:16.00,Default,,0,0,0,,{\\p1}m 0 0 l 100 100
        """
        let assCues = CustomPlayerSubtitleParser.parse(content: ass, fileExtension: "ass")
        XCTAssertEqual(assCues.count, 1)
        XCTAssertEqual(assCues[0].start, 10.0, accuracy: 0.001)
        XCTAssertEqual(assCues[0].end, 14.5, accuracy: 0.001)
        XCTAssertEqual(assCues[0].text, "First\nSecond, with comma")

        XCTAssertGreaterThan(
            CustomPlayerSubtitleParser.matchScore(mediaTitle: "Otonari_E01", candidateName: "Otonari_E01.zh"),
            CustomPlayerSubtitleParser.matchScore(mediaTitle: "Otonari_E01", candidateName: "Random_Movie")
        )
    }

    func testUserScriptUpdaterVersionsAndCandidateURL() {
        XCTAssertEqual(UserScriptUpdater.compareVersions("2.10", "2.2"), .orderedDescending)
        XCTAssertEqual(UserScriptUpdater.compareVersions("1.5.0", "1.5"), .orderedSame)
        XCTAssertEqual(UserScriptUpdater.compareVersions("v1.2", "1.3"), .orderedAscending)

        let script = UserScript(
            id: "u1",
            name: "Demo",
            matchPattern: "*://example.com/*",
            code: """
            // ==UserScript==
            // @name Demo
            // @version 1.0
            // @updateURL https://example.com/demo.meta.js
            // @downloadURL https://example.com/demo.user.js
            // ==/UserScript==
            """,
            isEnabled: true,
            runAt: "document-end",
            version: "1.0",
            namespace: nil,
            updateURL: nil,
            downloadURL: nil,
            excludedHosts: nil
        )
        XCTAssertEqual(
            UserScriptUpdater.updateCandidateURL(for: script)?.absoluteString,
            "https://example.com/demo.user.js"
        )

        let noURLScript = UserScript(
            id: "u2",
            name: "NoURL",
            matchPattern: "*",
            code: "// ==UserScript==\n// @name NoURL\n// @updateURL ftp://example.com/s.js\n// ==/UserScript==",
            isEnabled: true,
            runAt: nil,
            version: nil,
            namespace: nil,
            updateURL: nil,
            downloadURL: nil,
            excludedHosts: nil
        )
        XCTAssertNil(UserScriptUpdater.updateCandidateURL(for: noURLScript))
    }

    func testDownloadFileFilterCategories() {
        func makeItem(_ path: String, isDir: Bool = false, hlsAudioOnly: Bool? = nil) -> DownloadManagerViewController.DownloadedItem {
            let record: OfflineHLSAssetRecord? = hlsAudioOnly.map {
                OfflineHLSAssetRecord(
                    id: "hls-cat",
                    title: "HLS",
                    originalURLString: "https://example.com/index.m3u8",
                    bookmarkData: Data(),
                    relativePath: nil,
                    sizeBytes: 100,
                    createdAt: Date(),
                    isAudioOnly: $0,
                    duration: 10,
                    width: 0,
                    height: 0,
                    artist: nil,
                    album: nil
                )
            }
            return DownloadManagerViewController.DownloadedItem(
                name: URL(fileURLWithPath: path).lastPathComponent,
                url: URL(fileURLWithPath: path),
                sizeString: "1 KB",
                dateString: "now",
                date: Date(),
                isDirectory: isDir,
                offlineHLSRecord: record
            )
        }

        XCTAssertEqual(DownloadManagerViewController.filterCategory(for: makeItem("/tmp/a.mp4")), .video)
        XCTAssertEqual(DownloadManagerViewController.filterCategory(for: makeItem("/tmp/b.mp3")), .audio)
        XCTAssertEqual(DownloadManagerViewController.filterCategory(for: makeItem("/tmp/c.ass")), .subtitle)
        XCTAssertEqual(DownloadManagerViewController.filterCategory(for: makeItem("/tmp/d.srt")), .subtitle)
        XCTAssertEqual(DownloadManagerViewController.filterCategory(for: makeItem("/tmp/e.zip")), .other)
        XCTAssertEqual(DownloadManagerViewController.filterCategory(for: makeItem("/tmp/folder", isDir: true)), .other)
        XCTAssertEqual(DownloadManagerViewController.filterCategory(for: makeItem("/tmp/v", hlsAudioOnly: false)), .video)
        XCTAssertEqual(DownloadManagerViewController.filterCategory(for: makeItem("/tmp/a", hlsAudioOnly: true)), .audio)
    }

    func testExpandedAddressBarHeightCapsAtSixLines() {
        let lineHeight: CGFloat = 17.5
        let maxExpected = ceil(lineHeight * 6) + 14 + 8
        XCTAssertEqual(
            BrowserViewController.expandedAddressBarHeight(fittedTextHeight: 32, lineHeight: lineHeight),
            76
        )
        XCTAssertEqual(
            BrowserViewController.expandedAddressBarHeight(fittedTextHeight: 84, lineHeight: lineHeight),
            92
        )
        XCTAssertEqual(
            BrowserViewController.expandedAddressBarHeight(fittedTextHeight: 320, lineHeight: lineHeight),
            maxExpected
        )
    }

    func testQRScannerDecodesGeneratedQRCodeFromImage() {
        guard let filter = CIFilter(name: "CIQRCodeGenerator") else {
            XCTFail("CIQRCodeGenerator unavailable")
            return
        }
        filter.setValue(Data("https://example.com/qr-test".utf8), forKey: "inputMessage")
        filter.setValue("M", forKey: "inputCorrectionLevel")
        guard let output = filter.outputImage?.transformed(by: CGAffineTransform(scaleX: 8, y: 8)),
              let cgImage = CIContext().createCGImage(output, from: output.extent) else {
            XCTFail("Failed to render QR code image")
            return
        }
        let qrImage = UIImage(cgImage: cgImage)
        XCTAssertEqual(QRScannerViewController.decodeQRCodes(from: qrImage), ["https://example.com/qr-test"])

        let blankRenderer = UIGraphicsImageRenderer(size: CGSize(width: 64, height: 64))
        let blankImage = blankRenderer.image { ctx in
            UIColor.white.setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: 64, height: 64))
        }
        XCTAssertTrue(QRScannerViewController.decodeQRCodes(from: blankImage).isEmpty)
    }

    func testUserScriptEditorOverwriteFromClipboardSyncsMetadataAndPreservesExcludes() {
        let existing = UserScript(
            id: "overwrite-test",
            name: "Old Name",
            matchPattern: "https://old.example/*",
            code: "// ==UserScript==\n// @name Old Name\n// @match https://old.example/*\n// ==/UserScript==\nconsole.log(1);",
            isEnabled: true,
            runAt: "document-end",
            version: "1.0",
            namespace: nil,
            updateURL: nil,
            downloadURL: nil,
            excludedHosts: ["blocked.example"]
        )
        let editor = UserScriptEditorViewController(script: existing)
        editor.loadViewIfNeeded()

        XCTAssertFalse(editor.applyCodeFromClipboard("   \n  "))

        let updatedCode = """
        // ==UserScript==
        // @name New Script
        // @match https://new.example/*
        // @version 2.0
        // ==/UserScript==
        console.log(2);
        """
        XCTAssertTrue(editor.applyCodeFromClipboard(updatedCode))
        XCTAssertEqual(editor.textView.text, updatedCode)
        XCTAssertEqual(editor.matchField.text, "https://new.example/*, !blocked.example")

        var saved: UserScript?
        editor.onSave = { saved = $0 }
        editor.handleSave()
        XCTAssertEqual(saved?.id, "overwrite-test")
        XCTAssertEqual(saved?.version, "2.0")
        XCTAssertEqual(saved?.excludedHosts, ["blocked.example"])
    }
}
