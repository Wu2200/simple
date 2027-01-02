import Foundation

final class ScriptDataStore {
    static let shared = ScriptDataStore()
    static let didUpdateValuesNotification = NSNotification.Name("ScriptDataStoreDidUpdateValuesNotification")

    private let lock = NSLock()
    private let storageURL: URL
    private var storage: [String: [String: Any]] = [:]
    private var globalGeneration: Int = 0
    private var generationByScriptId: [String: Int] = [:]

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

    private func notifyValuesUpdated(scriptId: String?) {
        let userInfo: [AnyHashable: Any]? = scriptId.map { ["scriptId": $0] }
        let post = {
            NotificationCenter.default.post(
                name: Self.didUpdateValuesNotification,
                object: nil,
                userInfo: userInfo
            )
        }
        if Thread.isMainThread {
            post()
        } else {
            DispatchQueue.main.async(execute: post)
        }
    }

    func generation(forScriptId scriptId: String) -> Int {
        lock.lock()
        let gen = generationByScriptId[scriptId] ?? 0
        let global = globalGeneration
        lock.unlock()
        return global &+ gen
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
        generationByScriptId[scriptId, default: 0] &+= 1
        persistLocked()
        lock.unlock()
        notifyValuesUpdated(scriptId: scriptId)
    }

    func deleteValue(scriptId: String, name: String) {
        var didChange = false
        lock.lock()
        if var dict = storage[scriptId], dict.removeValue(forKey: name) != nil {
            if dict.isEmpty {
                storage.removeValue(forKey: scriptId)
            } else {
                storage[scriptId] = dict
            }
            generationByScriptId[scriptId, default: 0] &+= 1
            persistLocked()
            didChange = true
        }
        lock.unlock()
        if didChange {
            notifyValuesUpdated(scriptId: scriptId)
        }
    }

    func clearDataForScript(scriptId: String) {
        var didChange = false
        lock.lock()
        if storage.removeValue(forKey: scriptId) != nil {
            generationByScriptId[scriptId, default: 0] &+= 1
            persistLocked()
            didChange = true
        }
        lock.unlock()
        if didChange {
            notifyValuesUpdated(scriptId: scriptId)
        }
    }

    func clearAllScriptData() {
        var didChange = false
        lock.lock()
        if !storage.isEmpty {
            storage.removeAll()
            globalGeneration &+= 1
            generationByScriptId.removeAll()
            persistLocked()
            didChange = true
        }
        lock.unlock()
        if didChange {
            notifyValuesUpdated(scriptId: nil)
        }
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
