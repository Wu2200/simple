import UIKit
import WebKit

struct PerformanceBoostConfig: Codable, Equatable {
    var isGlobalEnabled: Bool
    var alwaysApplyCompatibilityPolyfills: Bool
    var suspendBackgroundTabs: Bool

    static func defaultConfig() -> PerformanceBoostConfig {
        PerformanceBoostConfig(
            isGlobalEnabled: false,
            alwaysApplyCompatibilityPolyfills: true,
            suspendBackgroundTabs: true
        )
    }

    init(
        isGlobalEnabled: Bool,
        alwaysApplyCompatibilityPolyfills: Bool,
        suspendBackgroundTabs: Bool = true
    ) {
        self.isGlobalEnabled = isGlobalEnabled
        self.alwaysApplyCompatibilityPolyfills = alwaysApplyCompatibilityPolyfills
        self.suspendBackgroundTabs = suspendBackgroundTabs
    }

    init(from decoder: Decoder) throws {
        let defaults = Self.defaultConfig()
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.isGlobalEnabled = try c.decodeIfPresent(Bool.self, forKey: .isGlobalEnabled) ?? defaults.isGlobalEnabled
        self.alwaysApplyCompatibilityPolyfills = try c.decodeIfPresent(Bool.self, forKey: .alwaysApplyCompatibilityPolyfills) ?? defaults.alwaysApplyCompatibilityPolyfills
        self.suspendBackgroundTabs = try c.decodeIfPresent(Bool.self, forKey: .suspendBackgroundTabs) ?? defaults.suspendBackgroundTabs
    }
}

final class PerformanceBoostManager {
    static let shared = PerformanceBoostManager()
    static let didUpdateNotification = NSNotification.Name("PerformanceBoostManagerDidUpdateNotification")
    static let domainSettingKey = "performanceBoost"

    private let configKey = "simple_perf_boost_config_v1"
    private let stateLock = NSLock()
    private var cachedConfig: PerformanceBoostConfig

    private static let cachedCompatibilityScript: WKUserScript = {
        WKUserScript(
            source: compatibilityPolyfillScriptSource,
            injectionTime: .atDocumentStart,
            forMainFrameOnly: false
        )
    }()

    private init() {
        if let data = UserDefaults.standard.data(forKey: configKey),
           let decoded = try? JSONDecoder().decode(PerformanceBoostConfig.self, from: data) {
            cachedConfig = decoded
        } else {
            cachedConfig = PerformanceBoostConfig.defaultConfig()
        }
    }

    var config: PerformanceBoostConfig {
        get {
            stateLock.lock()
            let value = cachedConfig
            stateLock.unlock()
            return value
        }
        set {
            stateLock.lock()
            cachedConfig = newValue
            stateLock.unlock()
            if let data = try? JSONEncoder().encode(newValue) {
                UserDefaults.standard.set(data, forKey: configKey)
            }
            NotificationCenter.default.post(name: Self.didUpdateNotification, object: nil)
        }
    }

    var isGlobalEnabled: Bool {
        get { config.isGlobalEnabled }
        set {
            var updated = config
            updated.isGlobalEnabled = newValue
            config = updated
        }
    }

    func normalizedHost(_ host: String?) -> String? {
        guard let raw = host?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !raw.isEmpty else {
            return nil
        }
        return raw
    }

    func isEnabled(forHost host: String?) -> Bool {
        if let cleanHost = normalizedHost(host) {
            if let explicit = DomainSettingsStore.shared.optionalBool(domain: cleanHost, setting: Self.domainSettingKey) {
                return explicit
            }
            let root = DomainRelationEngine.rootDomain(of: cleanHost)
            if !root.isEmpty && root != cleanHost,
               let rootExplicit = DomainSettingsStore.shared.optionalBool(domain: root, setting: Self.domainSettingKey) {
                return rootExplicit
            }
        }
        return config.isGlobalEnabled
    }

    func setEnabled(_ enabled: Bool, forHost host: String) {
        let cleanHost = host.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !cleanHost.isEmpty else { return }
        DomainSettingsStore.shared.setBool(domain: cleanHost, setting: Self.domainSettingKey, value: enabled)
        NotificationCenter.default.post(name: Self.didUpdateNotification, object: nil, userInfo: ["host": cleanHost])
    }

    func clearHostOverride(forHost host: String) {
        let cleanHost = host.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !cleanHost.isEmpty else { return }
        DomainSettingsStore.shared.removeSetting(domain: cleanHost, setting: Self.domainSettingKey)
        NotificationCenter.default.post(name: Self.didUpdateNotification, object: nil, userInfo: ["host": cleanHost])
    }

    func shouldAllowUserScripts(forHost host: String?) -> Bool {
        if let cleanHost = normalizedHost(host) {
            if !DomainSettingsStore.shared.getBool(domain: cleanHost, setting: "userScripts", defaultVal: true) {
                return false
            }
        }
        return true
    }

    func boostSignature(forHost host: String?) -> String {
        let cfg = config
        let boosted = isEnabled(forHost: host)
        let polyfill = cfg.alwaysApplyCompatibilityPolyfills || boosted
        return "\(polyfill ? 1 : 0)|\(boosted ? 1 : 0)"
    }

    func activeUserScripts(forHost host: String?) -> [WKUserScript] {
        let cfg = config
        let boosted = isEnabled(forHost: host)
        var result: [WKUserScript] = []

        if cfg.alwaysApplyCompatibilityPolyfills || boosted {
            result.append(Self.cachedCompatibilityScript)
        }

        return result
    }

    static let compatibilityPolyfillScriptSource: String = """
    (function() {
        if (window.__simple_compat_polyfilled__) return;
        window.__simple_compat_polyfilled__ = true;
        var applied = [];

        try {
            if (typeof Promise === 'function' && typeof Promise.withResolvers !== 'function') {
                Promise.withResolvers = function() {
                    var resolve, reject;
                    var promise = new Promise(function(res, rej) {
                        resolve = res;
                        reject = rej;
                    });
                    return { promise: promise, resolve: resolve, reject: reject };
                };
                applied.push('Promise.withResolvers');
            }
        } catch (e) {}

        try {
            if (typeof Object.groupBy !== 'function') {
                Object.groupBy = function(items, callbackFn) {
                    var result = Object.create(null);
                    var i = 0;
                    for (var item of items) {
                        var key = callbackFn(item, i++);
                        if (!Object.prototype.hasOwnProperty.call(result, key)) {
                            result[key] = [];
                        }
                        result[key].push(item);
                    }
                    return result;
                };
                applied.push('Object.groupBy');
            }
        } catch (e) {}

        try {
            if (typeof Map === 'function' && typeof Map.groupBy !== 'function') {
                Map.groupBy = function(items, callbackFn) {
                    var result = new Map();
                    var i = 0;
                    for (var item of items) {
                        var key = callbackFn(item, i++);
                        var list = result.get(key);
                        if (!list) {
                            list = [];
                            result.set(key, list);
                        }
                        list.push(item);
                    }
                    return result;
                };
                applied.push('Map.groupBy');
            }
        } catch (e) {}

        try {
            if (typeof AbortSignal === 'function' && typeof AbortSignal.any !== 'function') {
                AbortSignal.any = function(signals) {
                    var controller = new AbortController();
                    var list = Array.from(signals || []);
                    for (var i = 0; i < list.length; i++) {
                        if (list[i] && list[i].aborted) {
                            controller.abort(list[i].reason);
                            return controller.signal;
                        }
                    }
                    var onAbort = function(ev) {
                        var src = ev && ev.target ? ev.target : null;
                        for (var j = 0; j < list.length; j++) {
                            if (list[j]) {
                                list[j].removeEventListener('abort', onAbort);
                            }
                        }
                        controller.abort(src ? src.reason : undefined);
                    };
                    for (var k = 0; k < list.length; k++) {
                        if (list[k]) {
                            list[k].addEventListener('abort', onAbort, { once: true });
                        }
                    }
                    return controller.signal;
                };
                applied.push('AbortSignal.any');
            }
        } catch (e) {}

        try {
            if (typeof URL === 'function' && typeof URL.canParse !== 'function') {
                URL.canParse = function(url, base) {
                    try {
                        new URL(url, base);
                        return true;
                    } catch (_) {
                        return false;
                    }
                };
                applied.push('URL.canParse');
            }
            if (typeof URL === 'function' && typeof URL.parse !== 'function') {
                URL.parse = function(url, base) {
                    try {
                        return new URL(url, base);
                    } catch (_) {
                        return null;
                    }
                };
                applied.push('URL.parse');
            }
        } catch (e) {}

        try {
            if (typeof Element === 'function' && Element.prototype && typeof Element.prototype.checkVisibility !== 'function') {
                Element.prototype.checkVisibility = function(options) {
                    if (!this.isConnected) return false;
                    var checkOpacity = !!(options && (options.checkOpacity || options.opacityProperty));
                    var checkVisibilityCSS = !!(options && (options.checkVisibilityCSS || options.visibilityProperty));
                    var cur = this;
                    while (cur && cur.nodeType === 1) {
                        var cs = window.getComputedStyle(cur);
                        if (!cs || cs.display === 'none') return false;
                        if (checkOpacity && parseFloat(cs.opacity) === 0) return false;
                        if (checkVisibilityCSS && (cs.visibility === 'hidden' || cs.visibility === 'collapse')) return false;
                        cur = cur.parentElement;
                    }
                    return true;
                };
                applied.push('Element.checkVisibility');
            }
        } catch (e) {}

        try {
            if (typeof Set === 'function' && Set.prototype) {
                if (typeof Set.prototype.union !== 'function') {
                    Set.prototype.union = function(other) {
                        var out = new Set(this);
                        for (var v of other) out.add(v);
                        return out;
                    };
                    applied.push('Set.methods');
                }
                if (typeof Set.prototype.intersection !== 'function') {
                    Set.prototype.intersection = function(other) {
                        var out = new Set();
                        var otherSet = other instanceof Set ? other : new Set(other);
                        for (var v of this) {
                            if (otherSet.has(v)) out.add(v);
                        }
                        return out;
                    };
                }
                if (typeof Set.prototype.difference !== 'function') {
                    Set.prototype.difference = function(other) {
                        var out = new Set(this);
                        for (var v of other) out.delete(v);
                        return out;
                    };
                }
                if (typeof Set.prototype.symmetricDifference !== 'function') {
                    Set.prototype.symmetricDifference = function(other) {
                        var out = new Set(this);
                        for (var v of other) {
                            if (out.has(v)) out.delete(v);
                            else out.add(v);
                        }
                        return out;
                    };
                }
                if (typeof Set.prototype.isSubsetOf !== 'function') {
                    Set.prototype.isSubsetOf = function(other) {
                        var otherSet = other instanceof Set ? other : new Set(other);
                        for (var v of this) {
                            if (!otherSet.has(v)) return false;
                        }
                        return true;
                    };
                }
                if (typeof Set.prototype.isSupersetOf !== 'function') {
                    Set.prototype.isSupersetOf = function(other) {
                        for (var v of other) {
                            if (!this.has(v)) return false;
                        }
                        return true;
                    };
                }
                if (typeof Set.prototype.isDisjointFrom !== 'function') {
                    Set.prototype.isDisjointFrom = function(other) {
                        for (var v of other) {
                            if (this.has(v)) return false;
                        }
                        return true;
                    };
                }
            }
        } catch (e) {}

        try {
            if (typeof window.requestIdleCallback !== 'function') {
                window.requestIdleCallback = function(cb, opts) {
                    var start = Date.now();
                    var delay = (opts && typeof opts.timeout === 'number') ? Math.min(opts.timeout, 50) : 24;
                    return setTimeout(function() {
                        cb({
                            didTimeout: false,
                            timeRemaining: function() {
                                return Math.max(0, 12 - (Date.now() - start));
                            }
                        });
                    }, delay);
                };
                window.cancelIdleCallback = function(id) {
                    clearTimeout(id);
                };
                applied.push('requestIdleCallback');
            }
        } catch (e) {}

        try {
            if (typeof ReadableStream === 'function' && ReadableStream.prototype && typeof ReadableStream.prototype[Symbol.asyncIterator] !== 'function') {
                ReadableStream.prototype[Symbol.asyncIterator] = function() {
                    var reader = this.getReader();
                    return {
                        next: function() { return reader.read(); },
                        return: function() {
                            try { reader.releaseLock(); } catch (_) {}
                            return Promise.resolve({ done: true, value: undefined });
                        },
                        [Symbol.asyncIterator]: function() { return this; }
                    };
                };
                applied.push('ReadableStream.asyncIterator');
            }
        } catch (e) {}

        try {
            if (typeof ArrayBuffer === 'function' && ArrayBuffer.prototype && typeof ArrayBuffer.prototype.transfer !== 'function') {
                ArrayBuffer.prototype.transfer = function(newByteLength) {
                    var len = newByteLength === undefined ? this.byteLength : Math.max(0, Number(newByteLength) || 0);
                    var next = new ArrayBuffer(len);
                    var copyLen = Math.min(this.byteLength, len);
                    new Uint8Array(next, 0, copyLen).set(new Uint8Array(this, 0, copyLen));
                    return next;
                };
                applied.push('ArrayBuffer.transfer');
            }
        } catch (e) {}

        try {
            if (typeof RegExp === 'function' && typeof RegExp.escape !== 'function') {
                RegExp.escape = function(str) {
                    return String(str).replace(/[\\\\^$.*+?()[\\]{}|]/g, '\\\\$&');
                };
                applied.push('RegExp.escape');
            }
        } catch (e) {}

        try {
            if (typeof Promise === 'function' && typeof Promise.try !== 'function') {
                Promise.try = function(fn) {
                    var args = Array.prototype.slice.call(arguments, 1);
                    return new Promise(function(resolve) {
                        resolve(fn.apply(undefined, args));
                    });
                };
                applied.push('Promise.try');
            }
        } catch (e) {}

        try {
            if (typeof URLSearchParams === 'function' && URLSearchParams.prototype && !('size' in URLSearchParams.prototype)) {
                Object.defineProperty(URLSearchParams.prototype, 'size', {
                    get: function() {
                        var count = 0;
                        this.forEach(function() { count++; });
                        return count;
                    },
                    configurable: true
                });
                applied.push('URLSearchParams.size');
            }
        } catch (e) {}

        try {
            if (typeof Error === 'function' && typeof Error.isError !== 'function') {
                Error.isError = function(val) {
                    return val instanceof Error || Object.prototype.toString.call(val) === '[object Error]';
                };
                applied.push('Error.isError');
            }
        } catch (e) {}

        window.__simple_compat_applied__ = applied;
    })();
    """
}

final class PerformanceBoostSettingsViewController: UITableViewController {
    var onSettingsChanged: (() -> Void)?

    init() {
        super.init(style: .insetGrouped)
    }

    required init?(coder: NSCoder) { nil }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = "极速优化"
        navigationItem.rightBarButtonItem = UIBarButtonItem(
            title: "完成",
            style: .done,
            target: self,
            action: #selector(handleDone)
        )
    }

    @objc private func handleDone() {
        dismiss(animated: true)
    }

    override func numberOfSections(in tableView: UITableView) -> Int {
        return 2
    }

    override func tableView(_ tableView: UITableView, titleForHeaderInSection section: Int) -> String? {
        return section == 0 ? "全局模式" : "优化策略"
    }

    override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
        return section == 0 ? 1 : 2
    }

    override func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let cell = UITableViewCell(style: .subtitle, reuseIdentifier: nil)
        cell.selectionStyle = .none
        cell.detailTextLabel?.textColor = .secondaryLabel
        cell.detailTextLabel?.numberOfLines = 0

        let toggle = UISwitch()
        toggle.addTarget(self, action: #selector(handleSwitchChanged(_:)), for: .valueChanged)

        let cfg = PerformanceBoostManager.shared.config

        if indexPath.section == 0 {
            cell.textLabel?.text = "全局极速优化"
            cell.detailTextLabel?.text = "默认对所有网页启用强力性能优化"
            toggle.tag = 101
            toggle.isOn = cfg.isGlobalEnabled
            cell.accessoryView = toggle
            return cell
        }

        switch indexPath.row {
        case 0:
            cell.textLabel?.text = "老系统接口兼容补丁"
            cell.detailTextLabel?.text = "补齐现代网页所需接口，减少旧版内核报错卡顿"
            toggle.tag = 200
            toggle.isOn = cfg.alwaysApplyCompatibilityPolyfills
        default:
            cell.textLabel?.text = "后台标签自动休眠"
            cell.detailTextLabel?.text = "多标签时自动释放久未访问页面内存，防进程被杀"
            toggle.tag = 206
            toggle.isOn = cfg.suspendBackgroundTabs
        }

        cell.accessoryView = toggle
        return cell
    }

    @objc private func handleSwitchChanged(_ sender: UISwitch) {
        var cfg = PerformanceBoostManager.shared.config
        switch sender.tag {
        case 101:
            cfg.isGlobalEnabled = sender.isOn
        case 200:
            cfg.alwaysApplyCompatibilityPolyfills = sender.isOn
        case 206:
            cfg.suspendBackgroundTabs = sender.isOn
        default:
            return
        }
        PerformanceBoostManager.shared.config = cfg
        onSettingsChanged?()
    }
}
