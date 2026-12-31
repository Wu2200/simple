import Foundation
import UIKit
import WebKit

struct CustomPlayerMediaItem: Equatable {
    let url: URL
    let title: String
    let pageURL: URL?
    let referer: String?
    let origin: String?
    let posterURL: URL?
    let initialTime: TimeInterval
    let duration: TimeInterval
    let width: CGFloat
    let height: CGFloat
    let sourceIndex: Int
    let isLive: Bool
    let userAgent: String?
    let customHeaders: [String: String]

    var isLandscapePreferred: Bool {
        width > 0 && height > 0 && width >= height
    }

    var isLikelyHLS: Bool {
        let pathExt = url.pathExtension.lowercased()
        if pathExt == "m3u8" || pathExt == "m3u" {
            return true
        }
        return url.absoluteString.lowercased().contains(".m3u8")
    }

    static func parse(
        from dict: [String: Any],
        fallbackPageURL: URL? = nil,
        fallbackTitle: String? = nil,
        userAgent: String? = nil
    ) -> CustomPlayerMediaItem? {
        guard let rawURL = (dict["url"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !rawURL.isEmpty else {
            return nil
        }

        let lowerRaw = rawURL.lowercased()
        if lowerRaw.hasPrefix("blob:") || lowerRaw.hasPrefix("data:") || lowerRaw.hasPrefix("javascript:") || lowerRaw.hasPrefix("about:") {
            return nil
        }

        let pageURLString = (dict["pageUrl"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let pageURL = pageURLString.flatMap { URL(string: $0) } ?? fallbackPageURL

        let resolvedURL: URL?
        if let direct = URL(string: rawURL), let scheme = direct.scheme, !scheme.isEmpty {
            resolvedURL = direct
        } else if let base = pageURL {
            resolvedURL = URL(string: rawURL, relativeTo: base)?.absoluteURL
        } else {
            resolvedURL = nil
        }

        guard let finalURL = resolvedURL,
              let scheme = finalURL.scheme?.lowercased(),
              scheme == "http" || scheme == "https" || scheme == "file" else {
            return nil
        }

        let rawTitle = (dict["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let title: String
        if !rawTitle.isEmpty {
            title = rawTitle
        } else if let fb = fallbackTitle?.trimmingCharacters(in: .whitespacesAndNewlines), !fb.isEmpty {
            title = fb
        } else if !finalURL.lastPathComponent.isEmpty && finalURL.lastPathComponent != "/" {
            title = finalURL.lastPathComponent
        } else {
            title = finalURL.host ?? "视频播放"
        }

        let rawReferer = (dict["referer"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let referer = (rawReferer?.isEmpty == false) ? rawReferer : pageURL?.absoluteString

        let rawOrigin = (dict["origin"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let origin: String?
        if let rawOrigin = rawOrigin, !rawOrigin.isEmpty, rawOrigin != "null" {
            origin = rawOrigin
        } else if let refURL = referer.flatMap(URL.init(string:)),
                  let s = refURL.scheme,
                  let h = refURL.host {
            if let port = refURL.port {
                origin = "\(s)://\(h):\(port)"
            } else {
                origin = "\(s)://\(h)"
            }
        } else {
            origin = nil
        }

        let posterURL: URL?
        if let rawPoster = (dict["poster"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
           !rawPoster.isEmpty {
            if let p = URL(string: rawPoster), let ps = p.scheme?.lowercased(), ps == "http" || ps == "https" {
                posterURL = p
            } else if let base = pageURL, let p = URL(string: rawPoster, relativeTo: base)?.absoluteURL,
                      let ps = p.scheme?.lowercased(), ps == "http" || ps == "https" {
                posterURL = p
            } else {
                posterURL = nil
            }
        } else {
            posterURL = nil
        }

        let rawCurrentTime = (dict["currentTime"] as? NSNumber)?.doubleValue ?? 0
        let initialTime = (rawCurrentTime.isFinite && rawCurrentTime > 0) ? rawCurrentTime : 0

        let rawDuration = (dict["duration"] as? NSNumber)?.doubleValue ?? 0
        let isLive = (dict["isLive"] as? Bool) ?? rawDuration.isInfinite
        let duration = (rawDuration.isFinite && rawDuration > 0) ? rawDuration : 0

        let width = CGFloat(max(0, (dict["width"] as? NSNumber)?.doubleValue ?? 0))
        let height = CGFloat(max(0, (dict["height"] as? NSNumber)?.doubleValue ?? 0))
        let sourceIndex = (dict["index"] as? NSNumber)?.intValue ?? 0

        var headers: [String: String] = [:]
        if let rawHeaders = dict["headers"] as? [String: Any] {
            for (k, v) in rawHeaders {
                headers[k] = "\(v)"
            }
        }

        return CustomPlayerMediaItem(
            url: finalURL,
            title: title,
            pageURL: pageURL,
            referer: referer,
            origin: origin,
            posterURL: posterURL,
            initialTime: initialTime,
            duration: duration,
            width: width,
            height: height,
            sourceIndex: sourceIndex,
            isLive: isLive,
            userAgent: userAgent,
            customHeaders: headers
        )
    }

    static func formatTime(_ seconds: TimeInterval) -> String {
        guard seconds.isFinite && seconds > 0 else { return "00:00" }
        let total = Int(seconds.rounded(.down))
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        if h > 0 {
            return String(format: "%d:%02d:%02d", h, m, s)
        }
        return String(format: "%02d:%02d", m, s)
    }
}

final class CustomPlayerSettings {
    static let shared = CustomPlayerSettings()
    static let didUpdateNotification = Notification.Name("CustomPlayerSettingsDidUpdateNotification")

    private enum Keys {
        static let isEnabled = "simple_custom_player_enabled_v1"
        static let interceptFullscreen = "simple_custom_player_intercept_fullscreen_v1"
        static let showFloatingButton = "simple_custom_player_floating_button_v1"
        static let skipSeconds = "simple_custom_player_skip_seconds_v1"
        static let defaultRate = "simple_custom_player_default_rate_v1"
        static let longPressRate = "simple_custom_player_long_press_rate_v1"
        static let rememberProgress = "simple_custom_player_remember_progress_v1"
        static let autoRotateLandscape = "simple_custom_player_auto_rotate_landscape_v1"
        static let syncProgressBack = "simple_custom_player_sync_progress_back_v1"
    }

    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    var isEnabled: Bool {
        get { defaults.object(forKey: Keys.isEnabled) as? Bool ?? true }
        set {
            defaults.set(newValue, forKey: Keys.isEnabled)
            notifyChanged()
        }
    }

    var interceptFullscreen: Bool {
        get { defaults.object(forKey: Keys.interceptFullscreen) as? Bool ?? true }
        set {
            defaults.set(newValue, forKey: Keys.interceptFullscreen)
            notifyChanged()
        }
    }

    var showFloatingButton: Bool {
        get { defaults.object(forKey: Keys.showFloatingButton) as? Bool ?? true }
        set {
            defaults.set(newValue, forKey: Keys.showFloatingButton)
            notifyChanged()
        }
    }

    var skipSeconds: Double {
        get {
            let v = defaults.double(forKey: Keys.skipSeconds)
            return v >= 3 ? v : 10
        }
        set {
            defaults.set(max(3, min(60, newValue)), forKey: Keys.skipSeconds)
            notifyChanged()
        }
    }

    var defaultRate: Float {
        get {
            let v = defaults.float(forKey: Keys.defaultRate)
            return v >= 0.5 ? v : 1.0
        }
        set {
            defaults.set(max(0.5, min(3.0, newValue)), forKey: Keys.defaultRate)
            notifyChanged()
        }
    }

    var longPressRate: Float {
        get {
            let v = defaults.float(forKey: Keys.longPressRate)
            return v >= 1.25 ? v : 2.0
        }
        set {
            defaults.set(max(1.25, min(4.0, newValue)), forKey: Keys.longPressRate)
            notifyChanged()
        }
    }

    var rememberProgress: Bool {
        get { defaults.object(forKey: Keys.rememberProgress) as? Bool ?? true }
        set {
            defaults.set(newValue, forKey: Keys.rememberProgress)
            notifyChanged()
        }
    }

    var autoRotateLandscape: Bool {
        get { defaults.object(forKey: Keys.autoRotateLandscape) as? Bool ?? true }
        set {
            defaults.set(newValue, forKey: Keys.autoRotateLandscape)
            notifyChanged()
        }
    }

    var syncProgressBack: Bool {
        get { defaults.object(forKey: Keys.syncProgressBack) as? Bool ?? true }
        set {
            defaults.set(newValue, forKey: Keys.syncProgressBack)
            notifyChanged()
        }
    }

    func shouldEnable(forHost host: String?) -> Bool {
        guard isEnabled else { return false }
        guard let cleanHost = host?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !cleanHost.isEmpty else {
            return true
        }
        return DomainSettingsStore.shared.getBool(domain: cleanHost, setting: "customPlayer", defaultVal: true)
    }

    private func notifyChanged() {
        NotificationCenter.default.post(name: Self.didUpdateNotification, object: nil)
    }
}

final class CustomPlayerProgressStore {
    static let shared = CustomPlayerProgressStore()

    private struct Entry: Codable {
        let time: TimeInterval
        let updatedAt: TimeInterval
    }

    private let storageKey = "simple_custom_player_progress_v1"
    private let maxEntries = 200
    private let defaults: UserDefaults
    private var cache: [String: Entry]?
    private let lock = NSLock()

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    private func normalizedKey(for url: URL) -> String {
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            return url.absoluteString
        }
        components.fragment = nil
        // Strip volatile signature query params only if path itself is a concrete media file
        let ext = url.pathExtension.lowercased()
        let isMediaFile = ["mp4", "m3u8", "mov", "webm", "m4v", "mkv"].contains(ext)
        if isMediaFile, let items = components.queryItems, !items.isEmpty {
            let volatileKeys: Set<String> = ["token", "sig", "signature", "expires", "expire", "wsTime", "auth_key", "sv", "se", "st", "sp", "sr"]
            let kept = items.filter { !volatileKeys.contains($0.name) }
            components.queryItems = kept.isEmpty ? nil : kept
        }
        return components.string ?? url.absoluteString
    }

    private func loadCacheLocked() -> [String: Entry] {
        if let cache = cache {
            return cache
        }
        guard let data = defaults.data(forKey: storageKey),
              let decoded = try? JSONDecoder().decode([String: Entry].self, from: data) else {
            cache = [:]
            return [:]
        }
        cache = decoded
        return decoded
    }

    private func persistLocked(_ map: [String: Entry]) {
        cache = map
        if let data = try? JSONEncoder().encode(map) {
            defaults.set(data, forKey: storageKey)
        }
    }

    func savedProgress(for url: URL) -> TimeInterval? {
        let key = normalizedKey(for: url)
        lock.lock()
        defer { lock.unlock() }
        let map = loadCacheLocked()
        guard let entry = map[key], entry.time.isFinite, entry.time >= 3 else {
            return nil
        }
        return entry.time
    }

    func saveProgress(_ time: TimeInterval, duration: TimeInterval, for url: URL) {
        guard time.isFinite else { return }
        let key = normalizedKey(for: url)
        lock.lock()
        defer { lock.unlock() }
        var map = loadCacheLocked()

        if time < 3 || (duration.isFinite && duration > 0 && duration - time < 5) {
            if map.removeValue(forKey: key) != nil {
                persistLocked(map)
            }
            return
        }

        map[key] = Entry(time: time, updatedAt: Date().timeIntervalSince1970)
        if map.count > maxEntries {
            let sorted = map.sorted { $0.value.updatedAt > $1.value.updatedAt }
            var trimmed: [String: Entry] = [:]
            for pair in sorted.prefix(maxEntries) {
                trimmed[pair.key] = pair.value
            }
            map = trimmed
        }
        persistLocked(map)
    }

    func clearAll() {
        lock.lock()
        defer { lock.unlock() }
        cache = [:]
        defaults.removeObject(forKey: storageKey)
    }
}

enum CustomPlayerOrientationManager {
    static var supportedOrientations: UIInterfaceOrientationMask = .portrait

    static func setPlayerMode(
        _ enabled: Bool,
        preferredMask: UIInterfaceOrientationMask? = nil,
        in viewController: UIViewController
    ) {
        if enabled {
            supportedOrientations = .allButUpsideDown
            if let mask = preferredMask {
                requestOrientation(mask, in: viewController)
            } else {
                notifyOrientationUpdate(in: viewController)
            }
        } else {
            supportedOrientations = .portrait
            requestOrientation(.portrait, in: viewController)
        }
    }

    static func requestOrientation(_ mask: UIInterfaceOrientationMask, in viewController: UIViewController) {
        notifyOrientationUpdate(in: viewController)
        if #available(iOS 16.0, *) {
            if let scene = viewController.view.window?.windowScene {
                let prefs = UIWindowScene.GeometryPreferences.iOS(interfaceOrientations: mask)
                scene.requestGeometryUpdate(prefs) { _ in }
            }
        } else {
            let target: UIInterfaceOrientation
            if mask == .landscapeRight || mask == .landscape {
                target = .landscapeRight
            } else if mask == .landscapeLeft {
                target = .landscapeLeft
            } else {
                target = .portrait
            }
            UIDevice.current.setValue(target.rawValue, forKey: "orientation")
            UIViewController.attemptRotationToDeviceOrientation()
        }
    }

    static func notifyOrientationUpdate(in viewController: UIViewController) {
        if #available(iOS 16.0, *) {
            viewController.setNeedsUpdateOfSupportedInterfaceOrientations()
        } else {
            UIViewController.attemptRotationToDeviceOrientation()
        }
    }
}

enum CustomPlayerScript {
    static func makeUserScript(interceptFullscreen: Bool, showFloatingButton: Bool) -> WKUserScript {
        WKUserScript(
            source: makeUserScriptSource(
                interceptFullscreen: interceptFullscreen,
                showFloatingButton: showFloatingButton
            ),
            injectionTime: .atDocumentStart,
            forMainFrameOnly: false
        )
    }

    static func makeSyncTimeScriptSource(time: TimeInterval) -> String {
        let safeTime = (time.isFinite && time >= 0) ? time : 0
        return """
        (function() {
            try {
                if (typeof window.__simple_player_sync_time__ === 'function') {
                    window.__simple_player_sync_time__(\(safeTime));
                }
            } catch(e) {}
        })();
        """
    }

    static let manualScanScriptSource: String = """
    (function() {
        try {
            if (typeof window.__simple_player_manual_scan__ === 'function') {
                return window.__simple_player_manual_scan__();
            }
            var videos = document.querySelectorAll('video');
            var list = [];
            for (var i = 0; i < videos.length; i++) {
                var v = videos[i];
                var url = '';
                if (v.currentSrc && !v.currentSrc.startsWith('blob:') && !v.currentSrc.startsWith('data:')) {
                    url = v.currentSrc;
                } else if (v.src && !v.src.startsWith('blob:') && !v.src.startsWith('data:')) {
                    url = v.src;
                } else {
                    var srcs = v.querySelectorAll('source');
                    for (var j = 0; j < srcs.length; j++) {
                        var s = srcs[j].src || srcs[j].getAttribute('src') || '';
                        if (s && !s.startsWith('blob:') && !s.startsWith('data:')) {
                            url = s;
                            break;
                        }
                    }
                }
                if (url) {
                    list.push({
                        url: url,
                        title: document.title || '',
                        pageUrl: window.location.href || '',
                        referer: window.location.href || '',
                        origin: window.location.origin || '',
                        poster: v.poster || '',
                        currentTime: isFinite(v.currentTime) ? v.currentTime : 0,
                        duration: isFinite(v.duration) ? v.duration : 0,
                        isLive: v.duration === Infinity,
                        width: v.videoWidth || Math.round(v.getBoundingClientRect().width) || 0,
                        height: v.videoHeight || Math.round(v.getBoundingClientRect().height) || 0,
                        index: i
                    });
                }
            }
            if (list.length > 0 && window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.PlayerBridge) {
                window.webkit.messageHandlers.PlayerBridge.postMessage({
                    action: 'open',
                    item: list[0],
                    candidates: list,
                    manual: true
                });
                return 'opened';
            }
            if (videos.length > 0 && window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.PlayerBridge) {
                window.webkit.messageHandlers.PlayerBridge.postMessage({
                    action: 'blobFallback',
                    count: videos.length,
                    manual: true
                });
                return 'blob';
            }
            return 'none';
        } catch(e) {
            return 'error';
        }
    })();
    """

    static func makeUserScriptSource(interceptFullscreen: Bool, showFloatingButton: Bool) -> String {
        let interceptFlag = interceptFullscreen ? "true" : "false"
        let buttonFlag = showFloatingButton ? "true" : "false"
        return """
        (function() {
            if (window.__simple_custom_player_installed__) {
                if (typeof window.__simple_player_update_config__ === 'function') {
                    window.__simple_player_update_config__(\(interceptFlag), \(buttonFlag));
                }
                return;
            }
            window.__simple_custom_player_installed__ = true;

            var config = {
                interceptFullscreen: \(interceptFlag),
                showFloatingButton: \(buttonFlag)
            };

            window.__simple_player_update_config__ = function(intercept, showBtn) {
                config.interceptFullscreen = !!intercept;
                config.showFloatingButton = !!showBtn;
                if (!config.showFloatingButton) {
                    hideOverlay();
                } else {
                    scheduleUpdateOverlay();
                }
            };

            var activeVideo = null;
            var trackedVideo = null;
            var overlayHost = null;
            var overlayBtn = null;
            var hideTimer = null;
            var updateRaf = null;
            var lastAutoOpenTime = 0;

            function postBridge(payload) {
                try {
                    if (window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.PlayerBridge) {
                        window.webkit.messageHandlers.PlayerBridge.postMessage(payload);
                        return true;
                    }
                } catch(e) {}
                return false;
            }

            function isPlayableRemoteURL(u) {
                if (!u || typeof u !== 'string') return false;
                var trimmed = u.trim();
                if (!trimmed) return false;
                var lower = trimmed.toLowerCase();
                if (lower.indexOf('blob:') === 0 || lower.indexOf('data:') === 0 || lower.indexOf('javascript:') === 0 || lower.indexOf('about:') === 0) {
                    return false;
                }
                return lower.indexOf('http://') === 0 || lower.indexOf('https://') === 0 || trimmed.charAt(0) === '/' || trimmed.indexOf('./') === 0 || trimmed.indexOf('../') === 0;
            }

            function resolveAbsoluteURL(u) {
                try {
                    return new URL(u, window.location.href).href;
                } catch(e) {
                    return u;
                }
            }

            function findPerformanceMediaFallback() {
                try {
                    if (!window.performance || typeof performance.getEntriesByType !== 'function') return '';
                    var entries = performance.getEntriesByType('resource');
                    if (!entries || entries.length === 0) return '';
                    for (var i = entries.length - 1; i >= 0; i--) {
                        var name = entries[i].name || '';
                        if (!isPlayableRemoteURL(name)) continue;
                        var lower = name.toLowerCase();
                        if (lower.indexOf('.m3u8') !== -1 || lower.indexOf('.mp4') !== -1 || lower.indexOf('.mov') !== -1 || lower.indexOf('.m4v') !== -1 || lower.indexOf('.webm') !== -1) {
                            if (lower.indexOf('.ts') === -1 && lower.indexOf('.m4s') === -1) {
                                return name;
                            }
                        }
                    }
                } catch(e) {}
                return '';
            }

            function extractSourceURL(video) {
                if (!video) return '';
                try {
                    if (isPlayableRemoteURL(video.currentSrc)) {
                        return resolveAbsoluteURL(video.currentSrc);
                    }
                    if (isPlayableRemoteURL(video.src)) {
                        return resolveAbsoluteURL(video.src);
                    }
                    var attrSrc = video.getAttribute && video.getAttribute('src');
                    if (isPlayableRemoteURL(attrSrc)) {
                        return resolveAbsoluteURL(attrSrc);
                    }
                    var sources = video.querySelectorAll ? video.querySelectorAll('source') : [];
                    var bestFallback = '';
                    for (var i = 0; i < sources.length; i++) {
                        var s = sources[i].src || (sources[i].getAttribute && sources[i].getAttribute('src')) || '';
                        if (!isPlayableRemoteURL(s)) continue;
                        var type = (sources[i].getAttribute && sources[i].getAttribute('type') || '').toLowerCase();
                        var abs = resolveAbsoluteURL(s);
                        if (type.indexOf('mpegurl') !== -1 || abs.toLowerCase().indexOf('.m3u8') !== -1) {
                            return abs;
                        }
                        if (!bestFallback) {
                            bestFallback = abs;
                        }
                    }
                    if (bestFallback) return bestFallback;
                } catch(e) {}
                return '';
            }

            function buildMediaItem(video, index, fallbackURL) {
                var src = extractSourceURL(video) || fallbackURL || '';
                if (!src) return null;
                var rect = video && video.getBoundingClientRect ? video.getBoundingClientRect() : { width: 0, height: 0 };
                var title = '';
                try {
                    title = (video && video.getAttribute && (video.getAttribute('data-title') || video.getAttribute('title') || video.getAttribute('aria-label'))) || '';
                    if (!title) {
                        var ogTitle = document.querySelector('meta[property="og:title"]');
                        title = (ogTitle && ogTitle.getAttribute('content')) || document.title || '';
                    }
                } catch(e) {
                    title = document.title || '';
                }
                var poster = '';
                try {
                    poster = (video && video.poster) ? resolveAbsoluteURL(video.poster) : '';
                } catch(e) {}
                var dur = (video && typeof video.duration === 'number') ? video.duration : 0;
                var cur = (video && typeof video.currentTime === 'number' && isFinite(video.currentTime)) ? video.currentTime : 0;
                return {
                    url: src,
                    title: (title || '').trim(),
                    pageUrl: window.location.href || '',
                    referer: window.location.href || '',
                    origin: window.location.origin || '',
                    poster: poster,
                    currentTime: cur,
                    duration: isFinite(dur) ? dur : 0,
                    isLive: dur === Infinity,
                    width: (video && video.videoWidth) || Math.round(rect.width) || 0,
                    height: (video && video.videoHeight) || Math.round(rect.height) || 0,
                    index: index || 0
                };
            }

            function collectAllVideos() {
                var videos = document.getElementsByTagName('video');
                var items = [];
                var seen = {};
                for (var i = 0; i < videos.length; i++) {
                    var item = buildMediaItem(videos[i], i, '');
                    if (item && !seen[item.url]) {
                        seen[item.url] = true;
                        items.push(item);
                    }
                }
                if (items.length === 0 && videos.length > 0) {
                    var perfUrl = findPerformanceMediaFallback();
                    if (perfUrl) {
                        var fallbackItem = buildMediaItem(videos[0], 0, perfUrl);
                        if (fallbackItem) {
                            items.push(fallbackItem);
                        }
                    }
                }
                return items;
            }

            function openCustomPlayerForVideo(video, manualTrigger) {
                var now = Date.now();
                if (!manualTrigger && now - lastAutoOpenTime < 500) {
                    return true;
                }
                var fallbackUrl = findPerformanceMediaFallback();
                var item = buildMediaItem(video, 0, '');
                if (!item && fallbackUrl) {
                    item = buildMediaItem(video, 0, fallbackUrl);
                }
                if (!item) {
                    var rawSrc = video ? (video.currentSrc || video.src || '') : '';
                    if (rawSrc.indexOf('blob:') === 0) {
                        postBridge({
                            action: 'blobFallback',
                            manual: !!manualTrigger,
                            pageUrl: window.location.href || ''
                        });
                    }
                    return false;
                }

                lastAutoOpenTime = now;
                activeVideo = video || null;
                var allCandidates = collectAllVideos();
                if (allCandidates.length === 0) {
                    allCandidates = [item];
                } else {
                    var found = false;
                    for (var i = 0; i < allCandidates.length; i++) {
                        if (allCandidates[i].url === item.url) {
                            found = true;
                            item.index = i;
                            break;
                        }
                    }
                    if (!found) {
                        allCandidates.unshift(item);
                    }
                }

                try {
                    if (video && typeof video.pause === 'function') {
                        video.pause();
                    }
                    if (video && typeof video.webkitExitFullscreen === 'function') {
                        video.webkitExitFullscreen();
                    }
                } catch(e) {}

                hideOverlay();
                return postBridge({
                    action: 'open',
                    item: item,
                    candidates: allCandidates,
                    manual: !!manualTrigger
                });
            }

            window.__simple_player_sync_time__ = function(seconds) {
                try {
                    if (!activeVideo) return;
                    if (typeof seconds === 'number' && isFinite(seconds) && seconds >= 0) {
                        var dur = activeVideo.duration;
                        if (isFinite(dur) && dur > 0) {
                            activeVideo.currentTime = Math.min(seconds, Math.max(0, dur - 0.5));
                        } else {
                            activeVideo.currentTime = seconds;
                        }
                    }
                } catch(e) {}
            };

            window.__simple_player_manual_scan__ = function() {
                var target = findBestVisibleVideo() || activeVideo || document.querySelector('video');
                if (target) {
                    if (openCustomPlayerForVideo(target, true)) {
                        return 'opened';
                    }
                    return 'blob';
                }
                var perfUrl = findPerformanceMediaFallback();
                if (perfUrl) {
                    var item = buildMediaItem(null, 0, perfUrl);
                    if (item) {
                        postBridge({
                            action: 'open',
                            item: item,
                            candidates: [item],
                            manual: true
                        });
                        return 'opened';
                    }
                }
                return 'none';
            };

            function findBestVisibleVideo() {
                var videos = document.getElementsByTagName('video');
                var best = null;
                var bestScore = 0;
                var vw = window.innerWidth || document.documentElement.clientWidth || 390;
                var vh = window.innerHeight || document.documentElement.clientHeight || 844;
                for (var i = 0; i < videos.length; i++) {
                    var v = videos[i];
                    var rect = v.getBoundingClientRect();
                    if (rect.width < 140 || rect.height < 80) continue;
                    var visW = Math.min(rect.right, vw) - Math.max(rect.left, 0);
                    var visH = Math.min(rect.bottom, vh) - Math.max(rect.top, 0);
                    if (visW < 80 || visH < 50) continue;
                    var area = visW * visH;
                    var score = area + (!v.paused ? 1000000 : 0);
                    if (score > bestScore) {
                        bestScore = score;
                        best = v;
                    }
                }
                return best;
            }

            function ensureOverlay() {
                if (overlayHost && overlayHost.isConnected) return overlayHost;
                if (!document.documentElement) return null;
                overlayHost = document.createElement('div');
                overlayHost.setAttribute('data-simple-player-host', '1');
                overlayHost.style.cssText = 'position:fixed;z-index:2147483646;pointer-events:none;display:none;top:0;left:0;width:0;height:0;';
                var shadow = overlayHost.attachShadow ? overlayHost.attachShadow({ mode: 'open' }) : overlayHost;
                var style = document.createElement('style');
                style.textContent =
                    '.sb-pill{pointer-events:auto;display:inline-flex;align-items:center;gap:5px;' +
                    'padding:6px 11px;border-radius:999px;border:0.5px solid rgba(255,255,255,0.28);' +
                    'background:rgba(20,20,24,0.72);backdrop-filter:blur(12px);-webkit-backdrop-filter:blur(12px);' +
                    'color:#fff;font:600 12px/1 -apple-system,BlinkMacSystemFont,sans-serif;' +
                    'box-shadow:0 4px 14px rgba(0,0,0,0.32);cursor:pointer;white-space:nowrap;' +
                    '-webkit-tap-highlight-color:transparent;user-select:none;-webkit-user-select:none;}' +
                    '.sb-pill:active{transform:scale(0.94);background:rgba(30,30,36,0.9);}' +
                    '.sb-icon{width:12px;height:12px;display:block;fill:currentColor;}';
                var btn = document.createElement('button');
                btn.type = 'button';
                btn.className = 'sb-pill';
                btn.setAttribute('aria-label', '使用浏览器播放器播放');
                btn.innerHTML = '<svg class="sb-icon" viewBox="0 0 16 16"><path d="M4 2.5l9 5.5-9 5.5V2.5z"/></svg><span>播放器</span>';
                btn.addEventListener('click', function(e) {
                    e.preventDefault();
                    e.stopPropagation();
                    if (trackedVideo) {
                        openCustomPlayerForVideo(trackedVideo, true);
                    }
                }, true);
                btn.addEventListener('touchend', function(e) {
                    e.stopPropagation();
                }, true);
                shadow.appendChild(style);
                shadow.appendChild(btn);
                overlayBtn = btn;
                document.documentElement.appendChild(overlayHost);
                return overlayHost;
            }

            function hideOverlay() {
                if (hideTimer) {
                    clearTimeout(hideTimer);
                    hideTimer = null;
                }
                if (overlayHost) {
                    overlayHost.style.display = 'none';
                }
            }

            function positionOverlayForVideo(video) {
                if (!config.showFloatingButton || !video) {
                    hideOverlay();
                    return;
                }
                var hasSrc = !!extractSourceURL(video);
                if (!hasSrc && !findPerformanceMediaFallback()) {
                    hideOverlay();
                    return;
                }
                var rect = video.getBoundingClientRect();
                var vw = window.innerWidth || document.documentElement.clientWidth || 390;
                var vh = window.innerHeight || document.documentElement.clientHeight || 844;
                if (rect.width < 140 || rect.height < 80 || rect.bottom < 40 || rect.top > vh - 40) {
                    hideOverlay();
                    return;
                }
                var host = ensureOverlay();
                if (!host) return;
                trackedVideo = video;
                var rightEdge = Math.min(rect.right, vw);
                var topEdge = Math.max(rect.top, 8);
                var leftPos = Math.max(8, rightEdge - 84);
                var topPos = Math.min(vh - 44, topEdge + 10);
                host.style.display = 'block';
                host.style.left = Math.round(leftPos) + 'px';
                host.style.top = Math.round(topPos) + 'px';
                if (hideTimer) clearTimeout(hideTimer);
                hideTimer = setTimeout(function() {
                    if (trackedVideo && trackedVideo.paused) {
                        hideOverlay();
                    }
                }, 4500);
            }

            function scheduleUpdateOverlay() {
                if (!config.showFloatingButton) return;
                if (updateRaf) return;
                updateRaf = setTimeout(function() {
                    updateRaf = null;
                    var best = findBestVisibleVideo();
                    if (best) {
                        positionOverlayForVideo(best);
                    } else {
                        hideOverlay();
                    }
                }, 120);
            }

            function findVideoInElement(el) {
                if (!el) return null;
                if (el.tagName === 'VIDEO') return el;
                if (typeof el.querySelector === 'function') {
                    var inner = el.querySelector('video');
                    if (inner) return inner;
                }
                return null;
            }

            function hookFullscreenAPIs() {
                if (window.HTMLVideoElement && HTMLVideoElement.prototype) {
                    var proto = HTMLVideoElement.prototype;
                    var origEnter = proto.webkitEnterFullscreen;
                    if (typeof origEnter === 'function') {
                        proto.webkitEnterFullscreen = function() {
                            if (config.interceptFullscreen && openCustomPlayerForVideo(this, false)) {
                                return;
                            }
                            return origEnter.apply(this, arguments);
                        };
                    }
                    var origEnterFS = proto.webkitEnterFullScreen;
                    if (typeof origEnterFS === 'function') {
                        proto.webkitEnterFullScreen = function() {
                            if (config.interceptFullscreen && openCustomPlayerForVideo(this, false)) {
                                return;
                            }
                            return origEnterFS.apply(this, arguments);
                        };
                    }
                    var origSetMode = proto.webkitSetPresentationMode;
                    if (typeof origSetMode === 'function') {
                        proto.webkitSetPresentationMode = function(mode) {
                            if (mode === 'fullscreen' && config.interceptFullscreen && openCustomPlayerForVideo(this, false)) {
                                return;
                            }
                            return origSetMode.apply(this, arguments);
                        };
                    }
                }

                if (window.Element && Element.prototype) {
                    var elProto = Element.prototype;
                    var origReq = elProto.requestFullscreen;
                    if (typeof origReq === 'function') {
                        elProto.requestFullscreen = function() {
                            if (config.interceptFullscreen) {
                                var v = findVideoInElement(this);
                                if (v && openCustomPlayerForVideo(v, false)) {
                                    return Promise.resolve();
                                }
                            }
                            return origReq.apply(this, arguments);
                        };
                    }
                    var origWebkitReq = elProto.webkitRequestFullscreen;
                    if (typeof origWebkitReq === 'function') {
                        elProto.webkitRequestFullscreen = function() {
                            if (config.interceptFullscreen) {
                                var v = findVideoInElement(this);
                                if (v && openCustomPlayerForVideo(v, false)) {
                                    return;
                                }
                            }
                            return origWebkitReq.apply(this, arguments);
                        };
                    }
                }
            }

            hookFullscreenAPIs();

            document.addEventListener('webkitbeginfullscreen', function(e) {
                if (!config.interceptFullscreen) return;
                var target = e.target;
                if (target && target.tagName === 'VIDEO') {
                    if (openCustomPlayerForVideo(target, false)) {
                        e.preventDefault();
                        e.stopPropagation();
                    }
                }
            }, true);

            function bindMediaEvents() {
                document.addEventListener('play', function(e) {
                    if (e.target && e.target.tagName === 'VIDEO') {
                        e.target.setAttribute('playsinline', 'true');
                        e.target.setAttribute('webkit-playsinline', 'true');
                        positionOverlayForVideo(e.target);
                    }
                }, true);
                document.addEventListener('loadedmetadata', function(e) {
                    if (e.target && e.target.tagName === 'VIDEO') {
                        e.target.setAttribute('playsinline', 'true');
                        e.target.setAttribute('webkit-playsinline', 'true');
                        scheduleUpdateOverlay();
                    }
                }, true);
                document.addEventListener('touchend', function(e) {
                    if (!config.showFloatingButton) return;
                    var t = e.target;
                    if (t && (t.tagName === 'VIDEO' || (t.closest && t.closest('.video-player, .player-container, .html5-video-player, [class*="player"]')))) {
                        scheduleUpdateOverlay();
                    }
                }, { capture: true, passive: true });
                window.addEventListener('scroll', scheduleUpdateOverlay, { passive: true });
                window.addEventListener('resize', scheduleUpdateOverlay, { passive: true });
                document.addEventListener('DOMContentLoaded', scheduleUpdateOverlay, { once: true });
                window.addEventListener('load', scheduleUpdateOverlay, { once: true });
            }

            bindMediaEvents();
        })();
        """
    }
}
