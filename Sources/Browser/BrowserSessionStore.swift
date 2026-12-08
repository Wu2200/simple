import Foundation

enum FullscreenMode: Int {
    case full = 0
    case statusBarOnly = 1
}

struct BrowserTabSessionItem: Codable {
    var urlString: String?
    var title: String
}

struct BrowserSession: Codable {
    var tabs: [BrowserTabSessionItem]
    var activeIndex: Int
}

final class BrowserSessionStore {
    static let shared = BrowserSessionStore()

    private let legacyKey = "browser_tab_session_v1"
    private let maximumTabCount = 30
    private let sessionFileURL: URL
    private var lastSavedSessionData: Data?

    private init() {
        let dir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        sessionFileURL = dir.appendingPathComponent("browser_session_v2.json")
    }

    func loadSession() -> BrowserSession? {
        if let data = try? Data(contentsOf: sessionFileURL),
           let session = try? JSONDecoder().decode(BrowserSession.self, from: data),
           !session.tabs.isEmpty {
            lastSavedSessionData = data
            return session
        }

        if let data = UserDefaults.standard.data(forKey: legacyKey),
           let session = try? JSONDecoder().decode(BrowserSession.self, from: data),
           !session.tabs.isEmpty {
            saveSession(tabs: session.tabs, activeIndex: session.activeIndex)
            UserDefaults.standard.removeObject(forKey: legacyKey)
            return session
        }

        return nil
    }

    func saveSession(tabs: [BrowserTabSessionItem], activeIndex: Int) {
        let limitedTabs = Array(tabs.prefix(maximumTabCount))
        guard !limitedTabs.isEmpty else {
            clearSession()
            return
        }

        let safeIndex = min(max(0, activeIndex), limitedTabs.count - 1)
        let session = BrowserSession(tabs: limitedTabs, activeIndex: safeIndex)

        guard let data = try? JSONEncoder().encode(session) else {
            return
        }

        if data == lastSavedSessionData {
            return
        }
        lastSavedSessionData = data
        try? data.write(to: sessionFileURL, options: .atomic)
    }

    func clearSession() {
        lastSavedSessionData = nil
        try? FileManager.default.removeItem(at: sessionFileURL)
        UserDefaults.standard.removeObject(forKey: legacyKey)
    }
}
