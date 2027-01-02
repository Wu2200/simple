import UIKit

enum GMCookiePermission: String, CaseIterable, Codable {
    case disabled = "disabled"
    case sameDomain = "same_domain"
    case allDomains = "all_domains"

    var title: String {
        switch self {
        case .disabled: return "禁用"
        case .sameDomain: return "仅限同域 Cookie"
        case .allDomains: return "允许所有域名 Cookie"
        }
    }
}

final class UserScriptStore {
    static let shared = UserScriptStore()
    static let didUpdateSettingsNotification = NSNotification.Name("UserScriptStoreDidUpdateSettings")
    static let didUpdateScriptsNotification = NSNotification.Name("UserScriptStoreDidUpdateScriptsNotification")
    private let legacyKey = "user_tampermonkey_scripts_v5"
    private let cookiePermissionKey = "user_script_gm_cookie_permission_v1"
    private let lock = NSLock()
    private let storageURL: URL
    private var cachedScripts: [UserScript]?

    var cookiePermission: GMCookiePermission {
        get {
            guard let raw = UserDefaults.standard.string(forKey: cookiePermissionKey),
                  let perm = GMCookiePermission(rawValue: raw) else {
                return .disabled
            }
            return perm
        }
        set {
            UserDefaults.standard.set(newValue.rawValue, forKey: cookiePermissionKey)
            NotificationCenter.default.post(name: Self.didUpdateSettingsNotification, object: nil)
        }
    }

    private init() {
        let fm = FileManager.default
        let baseDir = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? fm.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let dir = baseDir.appendingPathComponent("SimpleBrowser", isDirectory: true)
        if !fm.fileExists(atPath: dir.path) {
            try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        storageURL = dir.appendingPathComponent("userscripts_v5.json")
        migrateFromUserDefaultsIfNeeded()
    }

    private func migrateFromUserDefaultsIfNeeded() {
        guard !FileManager.default.fileExists(atPath: storageURL.path) else { return }
        if let legacyData = UserDefaults.standard.data(forKey: legacyKey),
           let scripts = try? JSONDecoder().decode([UserScript].self, from: legacyData) {
            cachedScripts = scripts
            if let encoded = try? JSONEncoder().encode(scripts) {
                try? encoded.write(to: storageURL, options: .atomic)
            }
            UserDefaults.standard.removeObject(forKey: legacyKey)
        }
    }

    func loadScripts() -> [UserScript] {
        lock.lock()
        if let cached = cachedScripts {
            lock.unlock()
            return cached
        }
        guard let data = try? Data(contentsOf: storageURL),
              let scripts = try? JSONDecoder().decode([UserScript].self, from: data) else {
            lock.unlock()
            return []
        }
        cachedScripts = scripts
        lock.unlock()
        return scripts
    }

    func saveScripts(_ scripts: [UserScript]) {
        lock.lock()
        cachedScripts = scripts
        let data = try? JSONEncoder().encode(scripts)
        if let data = data {
            try? data.write(to: storageURL, options: .atomic)
        }
        lock.unlock()
        if data != nil {
            NotificationCenter.default.post(name: Self.didUpdateScriptsNotification, object: nil)
        }
    }

    func legacyMenuExcludedHosts(for script: UserScript) -> [String] {
        guard script.excludedHosts == nil else { return [] }
        let parsed = parseMetadata(from: script.code)
        let codeExcludes = Set(
            parsed.match.components(separatedBy: CharacterSet(charactersIn: ",\n;"))
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
                .filter { $0.hasPrefix("!") }
        )
        let rawParts = script.matchPattern.components(separatedBy: CharacterSet(charactersIn: ",\n;"))
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        var hosts: [String] = []
        for part in rawParts where part.hasPrefix("!") {
            let token = String(part.dropFirst()).trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard !token.isEmpty,
                  !token.contains("/"),
                  !token.contains("*"),
                  !token.contains(":"),
                  !codeExcludes.contains("!\(token)") else {
                continue
            }
            if !hosts.contains(token) {
                hosts.append(token)
            }
        }
        return hosts
    }

    func effectiveExcludedHosts(for script: UserScript) -> [String] {
        if let explicit = script.excludedHosts {
            return explicit
        }
        return legacyMenuExcludedHosts(for: script)
    }

    func resolvedMatchPattern(for script: UserScript, includeExcludedHosts: Bool = true) -> String {
        let parsed = parseMetadata(from: script.code)
        let basePattern: String
        if parsed.hasExplicitMatchRules {
            basePattern = parsed.match
        } else {
            let trimmed = script.matchPattern.trimmingCharacters(in: .whitespacesAndNewlines)
            basePattern = trimmed.isEmpty ? "*" : trimmed
        }

        guard includeExcludedHosts else {
            return basePattern
        }

        let excludes = effectiveExcludedHosts(for: script)
        guard !excludes.isEmpty else {
            return basePattern
        }

        var parts = basePattern.components(separatedBy: CharacterSet(charactersIn: ",\n;"))
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }

        for host in excludes {
            let clean = host.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard !clean.isEmpty else { continue }
            let token = "!\(clean)"
            if !parts.contains(where: { $0.lowercased() == token }) {
                parts.append(token)
            }
        }

        return parts.isEmpty ? "*" : parts.joined(separator: ", ")
    }

    private func isWholeHostExcludePattern(_ rawPattern: String) -> Bool {
        var p = rawPattern.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !p.isEmpty else { return false }
        let schemeSeparator = ":" + String(repeating: "/", count: 2)
        if let schemeRange = p.range(of: schemeSeparator) {
            p = String(p[schemeRange.upperBound...])
        }
        if let slashIndex = p.firstIndex(of: "/") {
            let path = String(p[slashIndex...])
            return path == "/" || path == "/*"
        }
        return true
    }

    func isHostExcluded(_ host: String, for script: UserScript) -> Bool {
        let cleanHost = host.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !cleanHost.isEmpty else { return false }
        for ex in effectiveExcludedHosts(for: script) {
            if isWholeHostExcludePattern(ex) && doesHost(cleanHost, matchPattern: ex) {
                return true
            }
        }
        let pattern = resolvedMatchPattern(for: script, includeExcludedHosts: true)
        let rawPatterns = pattern.components(separatedBy: CharacterSet(charactersIn: ",\n;"))
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        let excludePatterns = rawPatterns.filter { $0.hasPrefix("!") }.map {
            String($0.dropFirst()).trimmingCharacters(in: .whitespaces)
        }.filter { !$0.isEmpty }

        for ex in excludePatterns {
            if isWholeHostExcludePattern(ex) && doesHost(cleanHost, matchPattern: ex) {
                return true
            }
        }
        return false
    }

    func excludeHost(_ host: String, for script: inout UserScript) {
        let cleanHost = host.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !cleanHost.isEmpty else { return }
        var list = effectiveExcludedHosts(for: script)
        if !list.contains(where: { $0.lowercased() == cleanHost }) {
            list.append(cleanHost)
        }
        script.excludedHosts = list
    }

    func removeExcludedHost(_ host: String, for script: inout UserScript) {
        let cleanHost = host.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !cleanHost.isEmpty else { return }
        var list = effectiveExcludedHosts(for: script)
        list.removeAll { isWholeHostExcludePattern($0) && doesHost(cleanHost, matchPattern: $0) }
        script.excludedHosts = list

        let parts = script.matchPattern.components(separatedBy: CharacterSet(charactersIn: ",\n;"))
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        let updated = parts.filter { part in
            guard part.hasPrefix("!") else { return true }
            let ex = String(part.dropFirst()).trimmingCharacters(in: .whitespaces)
            guard !ex.isEmpty else { return false }
            return !(isWholeHostExcludePattern(ex) && doesHost(cleanHost, matchPattern: ex))
        }
        let parsed = parseMetadata(from: script.code)
        if parsed.hasExplicitMatchRules {
            script.matchPattern = parsed.match
        } else {
            script.matchPattern = updated.isEmpty ? "*" : updated.joined(separator: ", ")
        }
    }

    func isScriptApplicableForPanel(script: UserScript, urlString: String) -> Bool {
        guard script.isEnabled else { return false }

        guard let url = URL(string: urlString), let rawHost = url.host, !rawHost.isEmpty else {
            return false
        }
        let host = rawHost.lowercased()

        let scriptEnabled = DomainSettingsStore.shared.getBool(domain: host, setting: "userScripts", defaultVal: true)
        if !scriptEnabled { return false }

        let pattern = resolvedMatchPattern(for: script, includeExcludedHosts: false)
        let rawPatterns = pattern.components(separatedBy: CharacterSet(charactersIn: ",\n;"))
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }

        let includePatterns = rawPatterns.filter { !$0.hasPrefix("!") }
        if includePatterns.isEmpty || includePatterns.contains("*") || includePatterns.contains("<all_urls>") {
            return true
        }

        for pattern in includePatterns {
            if doesUrlMatchPattern(urlString: urlString, pattern: pattern) {
                return true
            }
        }

        return false
    }

    func parseMetadata(from code: String) -> UserScriptMetadata {
        var nameMap: [String: String] = [:]
        var matches: [String] = []
        var runAtVal = "document-idle"
        var versionVal: String?
        var namespaceVal: String?
        var updateURLVal: String?
        var downloadURLVal: String?
        let doubleSlash = String(repeating: "/", count: 2)

        let lines = code.components(separatedBy: .newlines)
        let hasHeaderMarker = lines.contains { line in
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard trimmed.hasPrefix(doubleSlash) else { return false }
            return String(trimmed.dropFirst(2)).trimmingCharacters(in: .whitespacesAndNewlines) == "==UserScript=="
        }
        var inHeaderBlock = !hasHeaderMarker

        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard trimmed.hasPrefix(doubleSlash) else { continue }
            let content = String(trimmed.dropFirst(2)).trimmingCharacters(in: .whitespacesAndNewlines)
            if hasHeaderMarker {
                if content == "==UserScript==" {
                    inHeaderBlock = true
                    continue
                }
                if content == "==/UserScript==" {
                    if inHeaderBlock { break }
                    continue
                }
                guard inHeaderBlock else { continue }
            }
            guard content.hasPrefix("@") else { continue }

            let components = content.components(separatedBy: .whitespaces).filter { !$0.isEmpty }
            guard components.count >= 2 else { continue }

            let tag = components[0]
            let lowerTag = tag.lowercased()
            let val = components.dropFirst().joined(separator: " ").trimmingCharacters(in: .whitespaces)

            if tag.hasPrefix("@name") {
                nameMap[tag] = val
            } else if lowerTag == "@match" || lowerTag == "@include" {
                if !val.isEmpty && !matches.contains(val) {
                    matches.append(val)
                }
            } else if lowerTag == "@exclude" || lowerTag == "@exclude-match" {
                let exVal = "!" + val
                if !val.isEmpty && !matches.contains(exVal) {
                    matches.append(exVal)
                }
            } else if lowerTag == "@run-at" {
                runAtVal = val.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            } else if lowerTag == "@version" {
                versionVal = val.trimmingCharacters(in: .whitespacesAndNewlines)
            } else if lowerTag == "@namespace" {
                namespaceVal = val.trimmingCharacters(in: .whitespacesAndNewlines)
            } else if lowerTag == "@updateurl" {
                updateURLVal = val.trimmingCharacters(in: .whitespacesAndNewlines)
            } else if lowerTag == "@downloadurl" {
                downloadURLVal = val.trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }

        let preferredName = nameMap["@name:zh-CN"] ?? nameMap["@name:zh"] ?? nameMap["@name:zh-TW"] ?? nameMap["@name"] ?? "未命名脚本"
        let hasExplicitMatchRules = !matches.isEmpty
        let preferredMatch = hasExplicitMatchRules ? matches.joined(separator: ", ") : "*"

        return UserScriptMetadata(
            name: preferredName,
            match: preferredMatch,
            hasExplicitMatchRules: hasExplicitMatchRules,
            runAt: runAtVal,
            version: versionVal,
            namespace: namespaceVal,
            updateURL: updateURLVal,
            downloadURL: downloadURLVal
        )
    }

    func findExistingScriptIndex(in scripts: [UserScript], matching metadata: UserScriptMetadata, sourceURL: URL?) -> Int? {
        let cleanName = metadata.name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let cleanNamespace = metadata.namespace?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let sourceURLString = sourceURL?.absoluteString.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let downloadURLString = metadata.downloadURL?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let updateURLString = metadata.updateURL?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

        if let sURL = sourceURLString, !sURL.isEmpty {
            if let idx = scripts.firstIndex(where: {
                $0.downloadURL?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == sURL ||
                $0.updateURL?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == sURL
            }) {
                return idx
            }
        }
        if let dURL = downloadURLString, !dURL.isEmpty {
            if let idx = scripts.firstIndex(where: {
                $0.downloadURL?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == dURL ||
                $0.updateURL?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == dURL
            }) {
                return idx
            }
        }
        if let uURL = updateURLString, !uURL.isEmpty {
            if let idx = scripts.firstIndex(where: {
                $0.downloadURL?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == uURL ||
                $0.updateURL?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == uURL
            }) {
                return idx
            }
        }

        if let ns = cleanNamespace, !ns.isEmpty, !cleanName.isEmpty {
            if let idx = scripts.firstIndex(where: {
                let existingName = $0.name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                let existingNs = $0.namespace?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                return existingName == cleanName && existingNs == ns
            }) {
                return idx
            }
        }

        if !cleanName.isEmpty && cleanName != "未命名脚本" {
            if let idx = scripts.firstIndex(where: {
                $0.name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == cleanName
            }) {
                return idx
            }
        }

        return nil
    }

    func doesUrlMatchPattern(urlString: String, pattern rawPattern: String) -> Bool {
        if rawPattern == "*" || rawPattern == "<all_urls>" {
            return true
        }

        guard let url = URL(string: urlString), let host = url.host?.lowercased() else {
            return false
        }

        let schemeSeparator = ":" + String(repeating: "/", count: 2)
        var p = rawPattern.lowercased().trimmingCharacters(in: .whitespaces)
        if let schemeRange = p.range(of: schemeSeparator) {
            p = String(p[schemeRange.upperBound...])
        }

        var patternHost = p
        var patternPath: String? = nil

        if let slashIndex = p.firstIndex(of: "/") {
            patternHost = String(p[..<slashIndex])
            patternPath = String(p[slashIndex...])
        }

        if !doesHost(host, matchPattern: patternHost) {
            return false
        }

        guard let targetPathPattern = patternPath, targetPathPattern != "/*", targetPathPattern != "/" else {
            return true
        }

        var currentTarget = url.path.lowercased()
        if targetPathPattern.contains("?"), let query = url.query, !query.isEmpty {
            currentTarget += "?" + query.lowercased()
        }
        if targetPathPattern.contains("#"), let fragment = url.fragment, !fragment.isEmpty {
            currentTarget += "#" + fragment.lowercased()
        }
        let regexPattern = "^" + NSRegularExpression.escapedPattern(for: targetPathPattern)
            .replacingOccurrences(of: "\\*", with: ".*") + "$"
        if let regex = try? NSRegularExpression(pattern: regexPattern, options: []) {
            let range = NSRange(location: 0, length: currentTarget.utf16.count)
            return regex.firstMatch(in: currentTarget, options: [], range: range) != nil
        }

        return true
    }

    private func doesHost(_ host: String, matchPattern rawPattern: String) -> Bool {
        if rawPattern == "*" || rawPattern == "<all_urls>" {
            return true
        }

        let schemeSeparator = ":" + String(repeating: "/", count: 2)
        var p = rawPattern.lowercased()
        if let schemeRange = p.range(of: schemeSeparator) {
            p = String(p[schemeRange.upperBound...])
        }
        if let slashIndex = p.firstIndex(of: "/") {
            p = String(p[..<slashIndex])
        }
        p = p.trimmingCharacters(in: .whitespaces)

        if p == "*" {
            return true
        }
        if p.isEmpty {
            return false
        }

        if p.hasPrefix("*.") {
            let suffix = String(p.dropFirst(2))
            return host == suffix || host.hasSuffix("." + suffix)
        } else if p.hasPrefix("*") {
            let suffix = String(p.dropFirst(1))
            return host.hasSuffix(suffix)
        } else {
            return host == p || host.hasSuffix("." + p)
        }
    }

    func isScriptMatching(script: UserScript, urlString: String) -> Bool {
        guard script.isEnabled else { return false }

        guard let url = URL(string: urlString), let rawHost = url.host, !rawHost.isEmpty else {
            return false
        }
        let host = rawHost.lowercased()

        let scriptEnabled = DomainSettingsStore.shared.getBool(domain: host, setting: "userScripts", defaultVal: true)
        if !scriptEnabled { return false }

        let pattern = resolvedMatchPattern(for: script, includeExcludedHosts: true)
        let rawPatterns = pattern.components(separatedBy: CharacterSet(charactersIn: ",\n;"))
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }

        let excludePatterns = rawPatterns.filter { $0.hasPrefix("!") }.map {
            String($0.dropFirst()).trimmingCharacters(in: .whitespaces)
        }.filter { !$0.isEmpty }

        for ex in excludePatterns {
            if doesUrlMatchPattern(urlString: urlString, pattern: ex) {
                return false
            }
        }

        let includePatterns = rawPatterns.filter { !$0.hasPrefix("!") }
        if includePatterns.isEmpty || includePatterns.contains("*") || includePatterns.contains("<all_urls>") {
            return true
        }

        for pattern in includePatterns {
            if doesUrlMatchPattern(urlString: urlString, pattern: pattern) {
                return true
            }
        }

        return false
    }
}

struct UserScriptUpdateResult {
    let scriptId: String
    let name: String
    let currentVersion: String
    let remoteVersion: String
    let remoteCode: String
    let metadata: UserScriptMetadata
}

struct UserScriptUpdateSummary {
    let updates: [UserScriptUpdateResult]
    let checkedCount: Int
    let skippedNoURLCount: Int
    let failedCount: Int
}

enum UserScriptUpdater {
    static func updateCandidateURL(for script: UserScript) -> URL? {
        let parsed = UserScriptStore.shared.parseMetadata(from: script.code)
        let candidates = [
            script.downloadURL,
            parsed.downloadURL,
            script.updateURL,
            parsed.updateURL
        ]
        for raw in candidates {
            guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !trimmed.isEmpty,
                  let url = URL(string: trimmed),
                  let scheme = url.scheme?.lowercased(),
                  scheme == "http" || scheme == "https",
                  url.host != nil else {
                continue
            }
            return url
        }
        return nil
    }

    static func compareVersions(_ lhs: String, _ rhs: String) -> ComparisonResult {
        func numericParts(_ raw: String) -> [Int] {
            raw.trimmingCharacters(in: .whitespacesAndNewlines)
                .trimmingCharacters(in: CharacterSet(charactersIn: "vV"))
                .split(separator: ".")
                .map { segment in
                    let digits = segment.prefix { $0.isNumber }
                    return Int(digits) ?? 0
                }
        }
        let a = numericParts(lhs)
        let b = numericParts(rhs)
        let count = max(a.count, b.count)
        for idx in 0..<count {
            let av = idx < a.count ? a[idx] : 0
            let bv = idx < b.count ? b[idx] : 0
            if av < bv { return .orderedAscending }
            if av > bv { return .orderedDescending }
        }
        return .orderedSame
    }

    static func checkForUpdates(
        scripts: [UserScript],
        completion: @escaping (UserScriptUpdateSummary) -> Void
    ) {
        var checkItems: [(UserScript, URL)] = []
        var skipped = 0
        for script in scripts {
            if let url = updateCandidateURL(for: script) {
                checkItems.append((script, url))
            } else {
                skipped += 1
            }
        }
        guard !checkItems.isEmpty else {
            DispatchQueue.main.async {
                completion(UserScriptUpdateSummary(updates: [], checkedCount: 0, skippedNoURLCount: skipped, failedCount: 0))
            }
            return
        }

        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 15
        config.timeoutIntervalForResource = 25
        let session = URLSession(configuration: config)
        let group = DispatchGroup()
        let lock = NSLock()
        var updates: [UserScriptUpdateResult] = []
        var failedCount = 0

        for (script, url) in checkItems {
            group.enter()
            var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalAndRemoteCacheData)
            req.setValue(UserAgentStore.shared.getSelectedUA(), forHTTPHeaderField: "User-Agent")
            session.dataTask(with: req) { data, response, error in
                defer { group.leave() }
                guard error == nil,
                      let http = response as? HTTPURLResponse,
                      (200...299).contains(http.statusCode),
                      let data = data,
                      let remoteCode = String(data: data, encoding: .utf8),
                      !remoteCode.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    lock.lock()
                    failedCount += 1
                    lock.unlock()
                    return
                }
                let parsed = UserScriptStore.shared.parseMetadata(from: remoteCode)
                let currentVer = (script.version ?? UserScriptStore.shared.parseMetadata(from: script.code).version ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                let remoteVer = (parsed.version ?? "").trimmingCharacters(in: .whitespacesAndNewlines)

                let hasUpdate: Bool
                if !currentVer.isEmpty && !remoteVer.isEmpty {
                    hasUpdate = (compareVersions(remoteVer, currentVer) == .orderedDescending)
                } else {
                    hasUpdate = (remoteCode.trimmingCharacters(in: .whitespacesAndNewlines) != script.code.trimmingCharacters(in: .whitespacesAndNewlines))
                }
                if hasUpdate {
                    lock.lock()
                    updates.append(UserScriptUpdateResult(
                        scriptId: script.id,
                        name: script.name,
                        currentVersion: currentVer.isEmpty ? "未知" : currentVer,
                        remoteVersion: remoteVer.isEmpty ? "新版" : remoteVer,
                        remoteCode: remoteCode,
                        metadata: parsed
                    ))
                    lock.unlock()
                }
            }.resume()
        }

        group.notify(queue: .main) {
            session.finishTasksAndInvalidate()
            completion(UserScriptUpdateSummary(
                updates: updates,
                checkedCount: checkItems.count,
                skippedNoURLCount: skipped,
                failedCount: failedCount
            ))
        }
    }
}
