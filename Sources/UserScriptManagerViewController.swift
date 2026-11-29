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

struct UserScriptMetadata {
    var name: String
    var match: String
    var hasExplicitMatchRules: Bool
    var runAt: String
    var version: String?
    var namespace: String?
    var updateURL: String?
    var downloadURL: String?
}

struct UserScript: Codable {
    var id: String
    var name: String
    var matchPattern: String
    var code: String
    var isEnabled: Bool
    var runAt: String?
    var version: String?
    var namespace: String?
    var updateURL: String?
    var downloadURL: String?
    var excludedHosts: [String]?
}

struct RegisteredMenuCommand {
    let scriptId: String
    let cmdId: Int
    let caption: String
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

final class ScriptDataStore {
    static let shared = ScriptDataStore()

    private let lock = NSLock()
    private let storageURL: URL
    private var storage: [String: [String: Any]] = [:]

    private init() {
        let fm = FileManager.default
        let baseDir = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? fm.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let dir = baseDir.appendingPathComponent("SimpleBrowser", isDirectory: true)
        if !fm.fileExists(atPath: dir.path) {
            try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        storageURL = dir.appendingPathComponent("script_data_v1.json")
        loadOrMigrate()
    }

    private func loadOrMigrate() {
        if let data = try? Data(contentsOf: storageURL),
           let loaded = try? JSONSerialization.jsonObject(with: data, options: []) as? [String: [String: Any]] {
            storage = loaded
            return
        }

        let knownScriptIds = UserScriptStore.shared.loadScripts().map(\.id)
        let prefix = "GM_DATA_"
        var migrated: [String: [String: Any]] = [:]
        var legacyKeysToRemove: [String] = []

        for (k, v) in UserDefaults.standard.dictionaryRepresentation() where k.hasPrefix(prefix) {
            legacyKeysToRemove.append(k)
            let remainder = String(k.dropFirst(prefix.count))
            var matchedScriptId: String?
            var matchedName: String?

            for sid in knownScriptIds {
                let sidPrefix = "\(sid)_"
                if remainder.hasPrefix(sidPrefix) {
                    matchedScriptId = sid
                    matchedName = String(remainder.dropFirst(sidPrefix.count))
                    break
                }
            }

            if matchedScriptId == nil, let sepIdx = remainder.firstIndex(of: "_") {
                matchedScriptId = String(remainder[..<sepIdx])
                matchedName = String(remainder[remainder.index(after: sepIdx)...])
            }

            if let sid = matchedScriptId, !sid.isEmpty,
               let name = matchedName, !name.isEmpty,
               let safeVal = sanitizeForJSON(v) {
                var dict = migrated[sid] ?? [:]
                dict[name] = safeVal
                migrated[sid] = dict
            }
        }

        if !migrated.isEmpty {
            storage = migrated
            persistLocked()
        }

        for k in legacyKeysToRemove {
            UserDefaults.standard.removeObject(forKey: k)
        }
    }

    private func sanitizeForJSON(_ value: Any) -> Any? {
        if value is NSNull || value is String || value is NSNumber || value is Bool {
            return value
        }
        if let date = value as? Date {
            return date.timeIntervalSince1970
        }
        if let data = value as? Data {
            return data.base64EncodedString()
        }
        if let arr = value as? [Any] {
            return arr.compactMap { sanitizeForJSON($0) }
        }
        if let dict = value as? [String: Any] {
            var res: [String: Any] = [:]
            for (k, v) in dict {
                if let sanitized = sanitizeForJSON(v) {
                    res[k] = sanitized
                }
            }
            return res
        }
        return nil
    }

    private func persistLocked() {
        guard JSONSerialization.isValidJSONObject(storage),
              let data = try? JSONSerialization.data(withJSONObject: storage, options: []) else {
            return
        }
        try? data.write(to: storageURL, options: .atomic)
    }

    func getValue(scriptId: String, name: String) -> Any? {
        lock.lock()
        let val = storage[scriptId]?[name]
        lock.unlock()
        return val
    }

    func setValue(scriptId: String, name: String, value: Any) {
        guard let safeVal = sanitizeForJSON(value) else { return }
        lock.lock()
        var dict = storage[scriptId] ?? [:]
        dict[name] = safeVal
        storage[scriptId] = dict
        persistLocked()
        lock.unlock()
    }

    func deleteValue(scriptId: String, name: String) {
        lock.lock()
        if var dict = storage[scriptId] {
            dict.removeValue(forKey: name)
            if dict.isEmpty {
                storage.removeValue(forKey: scriptId)
            } else {
                storage[scriptId] = dict
            }
            persistLocked()
        }
        lock.unlock()
    }

    func clearDataForScript(scriptId: String) {
        lock.lock()
        storage.removeValue(forKey: scriptId)
        persistLocked()
        lock.unlock()
    }

    func clearAllScriptData() {
        lock.lock()
        storage.removeAll()
        persistLocked()
        lock.unlock()
    }

    func getAllValuesJSON(scriptId: String) -> String {
        lock.lock()
        let dict = storage[scriptId] ?? [:]
        lock.unlock()
        guard !dict.isEmpty,
              JSONSerialization.isValidJSONObject(dict),
              let data = try? JSONSerialization.data(withJSONObject: dict, options: []),
              let str = String(data: data, encoding: .utf8) else {
            return "{}"
        }
        return str
    }
}

final class UserScriptManagerViewController: UIViewController, UITableViewDataSource, UITableViewDelegate, UITextFieldDelegate {
    private var allScripts: [UserScript] = []
    private var filteredScripts: [UserScript] = []

    var onScriptsUpdated: (() -> Void)?

    private let searchField = UITextField()
    private let tableView = UITableView(frame: .zero, style: .plain)

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = UIColor(red: 0.95, green: 0.95, blue: 0.96, alpha: 1.0)
        setupInterface()
        loadData()
    }

    private func setupInterface() {
        let headerView = UIView()
        headerView.translatesAutoresizingMaskIntoConstraints = false

        let titleLabel = UILabel()
        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        titleLabel.font = .systemFont(ofSize: 26, weight: .bold)
        titleLabel.textColor = .label
        titleLabel.text = "管理面板"

        let settingsButton = TouchButton()
        settingsButton.translatesAutoresizingMaskIntoConstraints = false
        settingsButton.setImage(UIImage(systemName: "gearshape", withConfiguration: UIImage.SymbolConfiguration(pointSize: 18, weight: .medium)), for: .normal)
        settingsButton.tintColor = .secondaryLabel
        settingsButton.addTarget(self, action: #selector(handleOpenSettings), for: .touchUpInside)

        let addButton = TouchButton()
        addButton.translatesAutoresizingMaskIntoConstraints = false
        addButton.setImage(UIImage(systemName: "plus", withConfiguration: UIImage.SymbolConfiguration(pointSize: 18, weight: .medium)), for: .normal)
        addButton.tintColor = .systemRed
        addButton.addTarget(self, action: #selector(handleAddScript), for: .touchUpInside)

        let closeButton = TouchButton()
        closeButton.translatesAutoresizingMaskIntoConstraints = false
        closeButton.setImage(UIImage(systemName: "xmark.circle.fill", withConfiguration: UIImage.SymbolConfiguration(pointSize: 20, weight: .medium)), for: .normal)
        closeButton.tintColor = .tertiaryLabel
        closeButton.addTarget(self, action: #selector(handleClose), for: .touchUpInside)

        headerView.addSubview(titleLabel)
        headerView.addSubview(settingsButton)
        headerView.addSubview(addButton)
        headerView.addSubview(closeButton)

        let searchContainer = UIView()
        searchContainer.translatesAutoresizingMaskIntoConstraints = false
        searchContainer.backgroundColor = UIColor(white: 0.9, alpha: 0.5)
        searchContainer.layer.cornerRadius = 10
        searchContainer.clipsToBounds = true

        let searchIcon = UIImageView(image: UIImage(systemName: "magnifyingglass"))
        searchIcon.translatesAutoresizingMaskIntoConstraints = false
        searchIcon.tintColor = .secondaryLabel

        searchField.translatesAutoresizingMaskIntoConstraints = false
        searchField.placeholder = "搜索"
        searchField.font = .systemFont(ofSize: 15)
        searchField.delegate = self
        searchField.addTarget(self, action: #selector(handleSearchChanged), for: .editingChanged)

        searchContainer.addSubview(searchIcon)
        searchContainer.addSubview(searchField)

        let sectionHeader = UILabel()
        sectionHeader.translatesAutoresizingMaskIntoConstraints = false
        sectionHeader.font = .systemFont(ofSize: 12, weight: .semibold)
        sectionHeader.textColor = .secondaryLabel
        sectionHeader.text = "USERSCRIPT"

        tableView.translatesAutoresizingMaskIntoConstraints = false
        tableView.backgroundColor = .clear
        tableView.separatorStyle = .none
        tableView.dataSource = self
        tableView.delegate = self
        tableView.register(UserScriptRowCell.self, forCellReuseIdentifier: "UserScriptRowCell")

        view.addSubview(headerView)
        view.addSubview(searchContainer)
        view.addSubview(sectionHeader)
        view.addSubview(tableView)

        NSLayoutConstraint.activate([
            headerView.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 16),
            headerView.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 20),
            headerView.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -20),
            headerView.heightAnchor.constraint(equalToConstant: 36),

            titleLabel.leadingAnchor.constraint(equalTo: headerView.leadingAnchor),
            titleLabel.centerYAnchor.constraint(equalTo: headerView.centerYAnchor),

            closeButton.trailingAnchor.constraint(equalTo: headerView.trailingAnchor),
            closeButton.centerYAnchor.constraint(equalTo: headerView.centerYAnchor),
            closeButton.widthAnchor.constraint(equalToConstant: 28),
            closeButton.heightAnchor.constraint(equalToConstant: 28),

            addButton.trailingAnchor.constraint(equalTo: closeButton.leadingAnchor, constant: -16),
            addButton.centerYAnchor.constraint(equalTo: headerView.centerYAnchor),
            addButton.widthAnchor.constraint(equalToConstant: 28),
            addButton.heightAnchor.constraint(equalToConstant: 28),

            settingsButton.trailingAnchor.constraint(equalTo: addButton.leadingAnchor, constant: -16),
            settingsButton.centerYAnchor.constraint(equalTo: headerView.centerYAnchor),
            settingsButton.widthAnchor.constraint(equalToConstant: 28),
            settingsButton.heightAnchor.constraint(equalToConstant: 28),

            searchContainer.topAnchor.constraint(equalTo: headerView.bottomAnchor, constant: 14),
            searchContainer.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 20),
            searchContainer.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -20),
            searchContainer.heightAnchor.constraint(equalToConstant: 36),

            searchIcon.leadingAnchor.constraint(equalTo: searchContainer.leadingAnchor, constant: 10),
            searchIcon.centerYAnchor.constraint(equalTo: searchContainer.centerYAnchor),
            searchIcon.widthAnchor.constraint(equalToConstant: 16),
            searchIcon.heightAnchor.constraint(equalToConstant: 16),

            searchField.leadingAnchor.constraint(equalTo: searchIcon.trailingAnchor, constant: 8),
            searchField.trailingAnchor.constraint(equalTo: searchContainer.trailingAnchor, constant: -10),
            searchField.topAnchor.constraint(equalTo: searchContainer.topAnchor),
            searchField.bottomAnchor.constraint(equalTo: searchContainer.bottomAnchor),

            sectionHeader.topAnchor.constraint(equalTo: searchContainer.bottomAnchor, constant: 16),
            sectionHeader.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 24),

            tableView.topAnchor.constraint(equalTo: sectionHeader.bottomAnchor, constant: 8),
            tableView.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 16),
            tableView.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -16),
            tableView.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -10)
        ])
    }

    private func loadData() {
        allScripts = UserScriptStore.shared.loadScripts()
        applyFilter()
    }

    private func applyFilter() {
        let query = searchField.text?.trimmingCharacters(in: .whitespaces).lowercased() ?? ""
        if query.isEmpty {
            filteredScripts = allScripts
        } else {
            filteredScripts = allScripts.filter {
                $0.name.lowercased().contains(query) ||
                UserScriptStore.shared.resolvedMatchPattern(for: $0).lowercased().contains(query)
            }
        }
        tableView.reloadData()
    }

    @objc private func handleSearchChanged() {
        applyFilter()
    }

    @objc private func handleOpenSettings() {
        let vc = UserScriptSettingsViewController()
        let nav = UINavigationController(rootViewController: vc)
        present(nav, animated: true)
    }

    @objc private func handleAddScript() {
        let editor = UserScriptEditorViewController(script: nil)
        editor.onSave = { [weak self] newScript in
            self?.allScripts.append(newScript)
            UserScriptStore.shared.saveScripts(self?.allScripts ?? [])
            self?.loadData()
            self?.onScriptsUpdated?()
        }
        let nav = UINavigationController(rootViewController: editor)
        present(nav, animated: true)
    }

    @objc private func handleClose() {
        dismiss(animated: true)
    }

    func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
        return filteredScripts.count
    }

    func tableView(_ tableView: UITableView, heightForRowAt indexPath: IndexPath) -> CGFloat {
        return 74
    }

    func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let cell = tableView.dequeueReusableCell(withIdentifier: "UserScriptRowCell", for: indexPath) as! UserScriptRowCell
        let script = filteredScripts[indexPath.row]
        cell.configure(script: script, index: indexPath.row)
        cell.onToggle = { [weak self] isEnabled in
            guard let self = self else { return }
            if let idx = self.allScripts.firstIndex(where: { $0.id == script.id }) {
                self.allScripts[idx].isEnabled = isEnabled
                UserScriptStore.shared.saveScripts(self.allScripts)
                self.onScriptsUpdated?()
            }
        }
        return cell
    }

    func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        let script = filteredScripts[indexPath.row]
        let editor = UserScriptEditorViewController(script: script)
        editor.onSave = { [weak self] updatedScript in
            if let idx = self?.allScripts.firstIndex(where: { $0.id == updatedScript.id }) {
                self?.allScripts[idx] = updatedScript
                UserScriptStore.shared.saveScripts(self?.allScripts ?? [])
                self?.loadData()
                self?.onScriptsUpdated?()
            }
        }
        let nav = UINavigationController(rootViewController: editor)
        present(nav, animated: true)
    }

    func tableView(_ tableView: UITableView, commit editingStyle: UITableViewCell.EditingStyle, forRowAt indexPath: IndexPath) {
        if editingStyle == .delete {
            let script = filteredScripts[indexPath.row]
            ScriptDataStore.shared.clearDataForScript(scriptId: script.id)
            allScripts.removeAll { $0.id == script.id }
            UserScriptStore.shared.saveScripts(allScripts)
            applyFilter()
            onScriptsUpdated?()
        }
    }
}

final class UserScriptRowCell: UITableViewCell {
    private let cardView = UIView()
    private let iconView = UIView()
    private let iconLabel = UILabel()
    private let nameLabel = UILabel()
    private let matchLabel = UILabel()
    private let toggleSwitch = UISwitch()

    var onToggle: ((Bool) -> Void)?

    override init(style: UITableViewCell.CellStyle, reuseIdentifier: String?) {
        super.init(style: style, reuseIdentifier: reuseIdentifier)
        backgroundColor = .clear
        selectionStyle = .none

        cardView.translatesAutoresizingMaskIntoConstraints = false
        cardView.backgroundColor = .white
        cardView.layer.cornerRadius = 16
        cardView.layer.shadowColor = UIColor.black.cgColor
        cardView.layer.shadowOpacity = 0.04
        cardView.layer.shadowRadius = 8
        cardView.layer.shadowOffset = CGSize(width: 0, height: 2)
        cardView.clipsToBounds = false

        iconView.translatesAutoresizingMaskIntoConstraints = false
        iconView.backgroundColor = UIColor(white: 0.95, alpha: 1.0)
        iconView.layer.cornerRadius = 12
        iconView.clipsToBounds = true

        iconLabel.translatesAutoresizingMaskIntoConstraints = false
        iconLabel.font = .systemFont(ofSize: 18, weight: .bold)
        iconLabel.textColor = .systemRed
        iconLabel.textAlignment = .center

        iconView.addSubview(iconLabel)

        nameLabel.translatesAutoresizingMaskIntoConstraints = false
        nameLabel.font = .systemFont(ofSize: 15, weight: .bold)
        nameLabel.textColor = .label
        nameLabel.numberOfLines = 1
        nameLabel.lineBreakMode = .byTruncatingTail
        nameLabel.setContentHuggingPriority(.defaultLow, for: .horizontal)
        nameLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        matchLabel.translatesAutoresizingMaskIntoConstraints = false
        matchLabel.font = .systemFont(ofSize: 12, weight: .regular)
        matchLabel.textColor = .secondaryLabel
        matchLabel.numberOfLines = 1
        matchLabel.lineBreakMode = .byTruncatingTail
        matchLabel.setContentHuggingPriority(.defaultLow, for: .horizontal)
        matchLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        toggleSwitch.translatesAutoresizingMaskIntoConstraints = false
        toggleSwitch.onTintColor = .systemRed
        toggleSwitch.setContentHuggingPriority(.required, for: .horizontal)
        toggleSwitch.setContentCompressionResistancePriority(.required, for: .horizontal)
        toggleSwitch.addTarget(self, action: #selector(handleSwitch), for: .valueChanged)

        let labelStack = UIStackView(arrangedSubviews: [nameLabel, matchLabel])
        labelStack.translatesAutoresizingMaskIntoConstraints = false
        labelStack.axis = .vertical
        labelStack.spacing = 3
        labelStack.setContentHuggingPriority(.defaultLow, for: .horizontal)
        labelStack.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        cardView.addSubview(iconView)
        cardView.addSubview(labelStack)
        cardView.addSubview(toggleSwitch)

        contentView.addSubview(cardView)

        NSLayoutConstraint.activate([
            cardView.topAnchor.constraint(equalTo: contentView.topAnchor, constant: 4),
            cardView.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -4),
            cardView.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: 4),
            cardView.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -4),

            iconView.leadingAnchor.constraint(equalTo: cardView.leadingAnchor, constant: 12),
            iconView.centerYAnchor.constraint(equalTo: cardView.centerYAnchor),
            iconView.widthAnchor.constraint(equalToConstant: 42),
            iconView.heightAnchor.constraint(equalToConstant: 42),

            iconLabel.centerXAnchor.constraint(equalTo: iconView.centerXAnchor),
            iconLabel.centerYAnchor.constraint(equalTo: iconView.centerYAnchor),

            labelStack.leadingAnchor.constraint(equalTo: iconView.trailingAnchor, constant: 12),
            labelStack.trailingAnchor.constraint(equalTo: toggleSwitch.leadingAnchor, constant: -10),
            labelStack.centerYAnchor.constraint(equalTo: cardView.centerYAnchor),

            toggleSwitch.trailingAnchor.constraint(equalTo: cardView.trailingAnchor, constant: -12),
            toggleSwitch.centerYAnchor.constraint(equalTo: cardView.centerYAnchor)
        ])
    }

    required init?(coder: NSCoder) { nil }

    func configure(script: UserScript, index: Int) {
        nameLabel.text = script.name
        matchLabel.text = "匹配: \(UserScriptStore.shared.resolvedMatchPattern(for: script))"
        toggleSwitch.isOn = script.isEnabled

        let firstChar = String(script.name.prefix(1))
        iconLabel.text = firstChar.isEmpty ? "网" : firstChar

        let colors: [UIColor] = [.systemRed, .systemOrange, .systemBlue, .systemPurple, .systemTeal]
        iconLabel.textColor = colors[index % colors.count]
    }

    @objc private func handleSwitch() {
        onToggle?(toggleSwitch.isOn)
    }
}

final class UserScriptEditorViewController: UIViewController, UITextViewDelegate {
    private var script: UserScript?
    var onSave: ((UserScript) -> Void)?

    let nameField = UITextField()
    let matchField = UITextView()
    private let matchPlaceholderLabel = UILabel()
    let textView = UITextView()
    private var isMatchAutoSyncedFromCode = false
    private var draftExcludedHosts: [String] = []

    init(script: UserScript?) {
        self.script = script
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { nil }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = script == nil ? "新建油猴脚本" : "编辑脚本"
        view.backgroundColor = .systemGroupedBackground

        navigationItem.rightBarButtonItem = UIBarButtonItem(
            title: "保存",
            style: .done,
            target: self,
            action: #selector(handleSave)
        )
        navigationItem.leftBarButtonItem = UIBarButtonItem(
            title: "取消",
            style: .plain,
            target: self,
            action: #selector(handleCancel)
        )

        nameField.translatesAutoresizingMaskIntoConstraints = false
        nameField.backgroundColor = .secondarySystemGroupedBackground
        nameField.layer.cornerRadius = 10
        nameField.clipsToBounds = true
        nameField.placeholder = "脚本名称"
        nameField.font = .systemFont(ofSize: 15)

        let namePadding = UIView(frame: CGRect(x: 0, y: 0, width: 14, height: 1))
        nameField.leftView = namePadding
        nameField.leftViewMode = .always

        matchField.translatesAutoresizingMaskIntoConstraints = false
        matchField.backgroundColor = .secondarySystemGroupedBackground
        matchField.layer.cornerRadius = 10
        matchField.clipsToBounds = true
        matchField.font = .systemFont(ofSize: 14)
        matchField.textColor = .label
        matchField.autocapitalizationType = .none
        matchField.autocorrectionType = .no
        matchField.spellCheckingType = .no
        matchField.smartQuotesType = .no
        matchField.smartDashesType = .no
        matchField.smartInsertDeleteType = .no
        matchField.textContainerInset = UIEdgeInsets(top: 8, left: 10, bottom: 8, right: 10)
        matchField.delegate = self

        matchPlaceholderLabel.translatesAutoresizingMaskIntoConstraints = false
        matchPlaceholderLabel.font = .systemFont(ofSize: 14)
        matchPlaceholderLabel.textColor = .placeholderText
        matchPlaceholderLabel.text = "匹配规则"
        matchPlaceholderLabel.isUserInteractionEnabled = false
        matchField.addSubview(matchPlaceholderLabel)

        textView.translatesAutoresizingMaskIntoConstraints = false
        textView.backgroundColor = .secondarySystemGroupedBackground
        textView.layer.cornerRadius = 12
        textView.clipsToBounds = true
        textView.font = .monospacedSystemFont(ofSize: 13, weight: .regular)
        textView.autocapitalizationType = .none
        textView.autocorrectionType = .no
        textView.spellCheckingType = .no
        textView.smartQuotesType = .no
        textView.smartDashesType = .no
        textView.smartInsertDeleteType = .no
        textView.textContainerInset = UIEdgeInsets(top: 12, left: 10, bottom: 12, right: 10)
        textView.delegate = self

        if let currentScript = script {
            nameField.text = currentScript.name
            textView.text = currentScript.code
            draftExcludedHosts = UserScriptStore.shared.effectiveExcludedHosts(for: currentScript)
            let parsed = UserScriptStore.shared.parseMetadata(from: currentScript.code)
            if parsed.hasExplicitMatchRules {
                matchField.text = Self.formattedMatchText(
                    basePattern: parsed.match,
                    hasExplicitCodeRules: true,
                    excludedHosts: draftExcludedHosts
                )
                isMatchAutoSyncedFromCode = true
            } else {
                matchField.text = Self.formattedMatchText(
                    basePattern: currentScript.matchPattern,
                    hasExplicitCodeRules: false,
                    excludedHosts: draftExcludedHosts
                )
                isMatchAutoSyncedFromCode = false
            }
        } else {
            let defaultCode = "(function() {\n    'use strict';\n})();"
            textView.text = defaultCode
            nameField.text = ""
            matchField.text = ""
            draftExcludedHosts = []
            isMatchAutoSyncedFromCode = false
        }
        updateMatchPlaceholderVisibility()

        view.addSubview(nameField)
        view.addSubview(matchField)
        view.addSubview(textView)

        NSLayoutConstraint.activate([
            nameField.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 12),
            nameField.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor, constant: 16),
            nameField.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor, constant: -16),
            nameField.heightAnchor.constraint(equalToConstant: 42),

            matchField.topAnchor.constraint(equalTo: nameField.bottomAnchor, constant: 10),
            matchField.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor, constant: 16),
            matchField.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor, constant: -16),
            matchField.heightAnchor.constraint(equalToConstant: 54),

            matchPlaceholderLabel.topAnchor.constraint(equalTo: matchField.frameLayoutGuide.topAnchor, constant: 8),
            matchPlaceholderLabel.leadingAnchor.constraint(equalTo: matchField.frameLayoutGuide.leadingAnchor, constant: 15),
            matchPlaceholderLabel.trailingAnchor.constraint(equalTo: matchField.frameLayoutGuide.trailingAnchor, constant: -15),

            textView.topAnchor.constraint(equalTo: matchField.bottomAnchor, constant: 12),
            textView.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor, constant: 16),
            textView.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor, constant: -16),
            textView.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -12)
        ])
    }

    private static func splitMatchTokens(_ raw: String) -> [String] {
        raw.components(separatedBy: CharacterSet(charactersIn: ",\n;"))
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    private static func formattedMatchText(
        basePattern: String,
        hasExplicitCodeRules: Bool,
        excludedHosts: [String]
    ) -> String {
        let excludedSet = Set(
            excludedHosts
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
                .filter { !$0.isEmpty }
        )
        var tokens: [String] = []
        for token in splitMatchTokens(basePattern) {
            if !hasExplicitCodeRules && token.hasPrefix("!") {
                let clean = String(token.dropFirst()).trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                if excludedSet.contains(clean) {
                    continue
                }
            }
            if !tokens.contains(where: { $0.lowercased() == token.lowercased() }) {
                tokens.append(token)
            }
        }

        if !hasExplicitCodeRules && tokens.isEmpty && !excludedHosts.isEmpty {
            tokens.append("*")
        }

        for host in excludedHosts {
            let clean = host.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard !clean.isEmpty else { continue }
            let token = "!\(clean)"
            if !tokens.contains(where: { $0.lowercased() == token }) {
                tokens.append(token)
            }
        }

        if !hasExplicitCodeRules && tokens == ["*"] {
            return ""
        }
        return tokens.joined(separator: ", ")
    }

    private func updateMatchPlaceholderVisibility() {
        matchPlaceholderLabel.isHidden = !(matchField.text ?? "").isEmpty
    }

    func textViewDidChange(_ textView: UITextView) {
        if textView === matchField {
            let parsed = UserScriptStore.shared.parseMetadata(from: self.textView.text ?? "")
            let tokens = Self.splitMatchTokens(matchField.text ?? "")
            let codeTokensLower = Set(
                Self.splitMatchTokens(parsed.hasExplicitMatchRules ? parsed.match : "")
                    .map { $0.lowercased() }
            )
            var updatedExcludes: [String] = []
            for token in tokens where token.hasPrefix("!") {
                if parsed.hasExplicitMatchRules && codeTokensLower.contains(token.lowercased()) {
                    continue
                }
                let clean = String(token.dropFirst()).trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                if !clean.isEmpty && !updatedExcludes.contains(clean) {
                    updatedExcludes.append(clean)
                }
            }
            draftExcludedHosts = updatedExcludes
            updateMatchPlaceholderVisibility()
            return
        }
        if textView === self.textView {
            let parsed = UserScriptStore.shared.parseMetadata(from: self.textView.text ?? "")
            if parsed.hasExplicitMatchRules {
                let updatedText = Self.formattedMatchText(
                    basePattern: parsed.match,
                    hasExplicitCodeRules: true,
                    excludedHosts: draftExcludedHosts
                )
                if matchField.text != updatedText {
                    matchField.text = updatedText
                }
                isMatchAutoSyncedFromCode = true
            } else if isMatchAutoSyncedFromCode {
                matchField.text = Self.formattedMatchText(
                    basePattern: "*",
                    hasExplicitCodeRules: false,
                    excludedHosts: draftExcludedHosts
                )
                isMatchAutoSyncedFromCode = false
            }
            updateMatchPlaceholderVisibility()
        }
    }

    @objc func handleSave() {
        let codeText = textView.text ?? ""
        var nameText = nameField.text?.trimmingCharacters(in: .whitespaces) ?? ""
        let manualMatchText = matchField.text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

        let parsed = UserScriptStore.shared.parseMetadata(from: codeText)
        if nameText.isEmpty { nameText = parsed.name }

        let tokens = Self.splitMatchTokens(manualMatchText)
        let codeTokensLower = Set(
            Self.splitMatchTokens(parsed.hasExplicitMatchRules ? parsed.match : "")
                .map { $0.lowercased() }
        )

        var manualIncludes: [String] = []
        var finalExcludedHosts: [String] = []

        for token in tokens {
            if token.hasPrefix("!") {
                if parsed.hasExplicitMatchRules && codeTokensLower.contains(token.lowercased()) {
                    continue
                }
                let cleanHost = String(token.dropFirst()).trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                if !cleanHost.isEmpty && !finalExcludedHosts.contains(cleanHost) {
                    finalExcludedHosts.append(cleanHost)
                }
            } else {
                if !manualIncludes.contains(token) {
                    manualIncludes.append(token)
                }
            }
        }

        let finalMatchText: String
        if parsed.hasExplicitMatchRules {
            finalMatchText = parsed.match
        } else if !manualIncludes.isEmpty {
            finalMatchText = manualIncludes.joined(separator: ", ")
        } else {
            finalMatchText = "*"
        }

        let item = UserScript(
            id: script?.id ?? UUID().uuidString,
            name: nameText,
            matchPattern: finalMatchText,
            code: codeText,
            isEnabled: script?.isEnabled ?? true,
            runAt: parsed.runAt,
            version: parsed.version ?? script?.version,
            namespace: parsed.namespace ?? script?.namespace,
            updateURL: parsed.updateURL ?? script?.updateURL,
            downloadURL: parsed.downloadURL ?? script?.downloadURL,
            excludedHosts: finalExcludedHosts
        )

        onSave?(item)
        dismiss(animated: true)
    }

    @objc private func handleCancel() {
        dismiss(animated: true)
    }
}

final class UserScriptSettingsViewController: UIViewController, UITableViewDataSource, UITableViewDelegate {
    private let tableView = UITableView(frame: .zero, style: .insetGrouped)
    private var currentPermission: GMCookiePermission = UserScriptStore.shared.cookiePermission
    private var isPermissionExpanded = false

    override func viewDidLoad() {
        super.viewDidLoad()
        title = "油猴设置"
        view.backgroundColor = .systemGroupedBackground

        navigationItem.rightBarButtonItem = UIBarButtonItem(
            title: "完成",
            style: .done,
            target: self,
            action: #selector(handleDone)
        )

        tableView.translatesAutoresizingMaskIntoConstraints = false
        tableView.dataSource = self
        tableView.delegate = self
        view.addSubview(tableView)

        NSLayoutConstraint.activate([
            tableView.topAnchor.constraint(equalTo: view.topAnchor),
            tableView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            tableView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            tableView.bottomAnchor.constraint(equalTo: view.bottomAnchor)
        ])
    }

    @objc private func handleDone() {
        dismiss(animated: true)
    }

    func numberOfSections(in tableView: UITableView) -> Int {
        return 1
    }

    func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
        return isPermissionExpanded ? GMCookiePermission.allCases.count : 1
    }

    func tableView(_ tableView: UITableView, titleForHeaderInSection section: Int) -> String? {
        return "Cookie 访问权限"
    }

    func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let permissions = GMCookiePermission.allCases
        let perm = isPermissionExpanded ? permissions[indexPath.row] : currentPermission
        let cell = UITableViewCell(style: .default, reuseIdentifier: "CookiePermCell")
        cell.textLabel?.text = perm.title
        cell.textLabel?.font = .systemFont(ofSize: 15, weight: .semibold)

        if isPermissionExpanded {
            if perm == currentPermission {
                cell.accessoryType = .checkmark
                cell.tintColor = perm == .allDomains ? .systemRed : .systemBlue
            } else {
                cell.accessoryType = .none
            }
        } else {
            cell.accessoryType = .disclosureIndicator
        }
        return cell
    }

    func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        guard indexPath.section == 0 else { return }
        if !isPermissionExpanded {
            isPermissionExpanded = true
            tableView.reloadSections(IndexSet(integer: 0), with: .automatic)
            return
        }
        let selectedPerm = GMCookiePermission.allCases[indexPath.row]

        if selectedPerm == .allDomains && currentPermission != .allDomains {
            let alert = UIAlertController(
                title: "⚠️ 警告：高危权限",
                message: "开启「允许所有域名 Cookie」后，受启用的油猴脚本将能够读取你浏览器中的 HttpOnly 敏感登录会话（包括 Google/各网站登录凭证）。请确保你完全信任已安装的脚本！是否确认开启？",
                preferredStyle: .alert
            )
            alert.addAction(UIAlertAction(title: "取消", style: .cancel, handler: nil))
            alert.addAction(UIAlertAction(title: "确认开启", style: .destructive, handler: { [weak self] _ in
                self?.applyPermission(selectedPerm)
            }))
            present(alert, animated: true)
        } else {
            applyPermission(selectedPerm)
        }
    }

    private func applyPermission(_ perm: GMCookiePermission) {
        currentPermission = perm
        isPermissionExpanded = false
        UserScriptStore.shared.cookiePermission = perm
        tableView.reloadData()
    }
}

