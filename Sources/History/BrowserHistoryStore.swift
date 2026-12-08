import Foundation

struct BrowserHistoryItem: Codable, Equatable {
    var id: String
    var title: String
    var urlString: String
    var visitedAt: Date
}

final class BrowserHistoryStore {
    static let shared = BrowserHistoryStore()

    private let legacyKey = "browser_visit_history_v1"
    private let maximumCount = 500
    private let lock = NSLock()
    private let saveQueue = DispatchQueue(label: "com.simplebrowser.history.save", qos: .utility)
    private let storageURL: URL
    private var cachedHistory: [BrowserHistoryItem]?
    private var lastRecordedURL: String?
    private var lastRecordedTitle: String?
    private var lastRecordedTimestamp: TimeInterval = 0

    private init() {
        let fm = FileManager.default
        let baseDir = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? fm.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let dir = baseDir.appendingPathComponent("SimpleBrowser", isDirectory: true)
        if !fm.fileExists(atPath: dir.path) {
            try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        storageURL = dir.appendingPathComponent("history_v1.json")
        migrateFromUserDefaultsIfNeeded()
    }

    private func migrateFromUserDefaultsIfNeeded() {
        guard !FileManager.default.fileExists(atPath: storageURL.path) else { return }
        if let legacyData = UserDefaults.standard.data(forKey: legacyKey),
           let items = try? JSONDecoder().decode([BrowserHistoryItem].self, from: legacyData) {
            saveHistoryLocked(items)
            UserDefaults.standard.removeObject(forKey: legacyKey)
        }
    }

    private func loadHistoryLocked() -> [BrowserHistoryItem] {
        if let cached = cachedHistory {
            return cached
        }
        guard let data = try? Data(contentsOf: storageURL),
              let items = try? JSONDecoder().decode([BrowserHistoryItem].self, from: data) else {
            return []
        }
        cachedHistory = items
        return items
    }

    func loadHistory() -> [BrowserHistoryItem] {
        lock.lock()
        let items = loadHistoryLocked()
        lock.unlock()
        return items
    }

    func record(url: URL, title: String) {
        let scheme = url.scheme?.lowercased() ?? ""
        guard scheme == "http" || scheme == "https" else {
            return
        }

        let urlString = url.absoluteString
        let resolvedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? (url.host ?? urlString)
            : title
        let now = Date().timeIntervalSince1970

        lock.lock()
        if urlString == lastRecordedURL && resolvedTitle == lastRecordedTitle && (now - lastRecordedTimestamp) < 30.0 {
            lock.unlock()
            return
        }
        lastRecordedURL = urlString
        lastRecordedTitle = resolvedTitle
        lastRecordedTimestamp = now

        var items = loadHistoryLocked()
        items.removeAll { $0.urlString == urlString }
        items.insert(
            BrowserHistoryItem(
                id: UUID().uuidString,
                title: resolvedTitle,
                urlString: urlString,
                visitedAt: Date()
            ),
            at: 0
        )

        if items.count > maximumCount {
            items = Array(items.prefix(maximumCount))
        }

        saveHistoryLocked(items)
        lock.unlock()

        if let host = url.host {
            FaviconLoader.shared.preloadFavicon(for: host)
        }
    }

    func delete(id: String) {
        lock.lock()
        var items = loadHistoryLocked()
        items.removeAll { $0.id == id }
        lastRecordedURL = nil
        lastRecordedTitle = nil
        saveHistoryLocked(items)
        lock.unlock()
    }

    func clearHistory() {
        lock.lock()
        cachedHistory = []
        lastRecordedURL = nil
        lastRecordedTitle = nil
        lastRecordedTimestamp = 0
        let targetURL = storageURL
        lock.unlock()
        saveQueue.async {
            try? FileManager.default.removeItem(at: targetURL)
        }
        UserDefaults.standard.removeObject(forKey: legacyKey)
    }

    func saveAllHistory(_ items: [BrowserHistoryItem]) {
        lock.lock()
        saveHistoryLocked(items)
        lock.unlock()
    }

    private func saveHistoryLocked(_ items: [BrowserHistoryItem]) {
        cachedHistory = items
        let snapshot = items
        let targetURL = storageURL
        saveQueue.async {
            guard let data = try? JSONEncoder().encode(snapshot) else {
                return
            }
            try? data.write(to: targetURL, options: .atomic)
        }
    }
}
