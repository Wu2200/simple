import CryptoKit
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
    static let defaultRemoteCompatibilityPolyfillURL = "https://raw.githubusercontent.com/Wu2200/simple/main/Scripts/compat_polyfill.js"

    private let configKey = "simple_perf_boost_config_v1"
    private let customPolyfillRemoteURLKey = "simple_compat_polyfill_remote_url_v1"
    private let customPolyfillFileName = "compat_polyfill_override.js"
    private static let customPolyfillBaseHashKey = "simple_compat_polyfill_override_base_hash_v1"
    private let stateLock = NSLock()
    private var cachedConfig: PerformanceBoostConfig
    private var compatSourceRevision: UInt64 = 1
    private var cachedCompatSource: String
    private var cachedCompatibilityScript: WKUserScript

    private init() {
        if let data = UserDefaults.standard.data(forKey: configKey),
           let decoded = try? JSONDecoder().decode(PerformanceBoostConfig.self, from: data) {
            cachedConfig = decoded
        } else {
            cachedConfig = PerformanceBoostConfig.defaultConfig()
        }

        let initialSource = Self.loadEffectiveCompatibilitySource(
            overrideURL: Self.resolveOverrideFileURL(fileName: customPolyfillFileName)
        )
        cachedCompatSource = initialSource
        cachedCompatibilityScript = Self.buildUserScript(from: initialSource)

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleWillEnterForeground),
            name: UIApplication.willEnterForegroundNotification,
            object: nil
        )
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    @objc private func handleWillEnterForeground() {
        reloadCompatibilityPolyfillIfChangedOnDisk()
    }

    private static func resolveOverrideFileURL(fileName: String) -> URL {
        let fm = FileManager.default
        let docsDir = fm.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? fm.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        if !fm.fileExists(atPath: docsDir.path) {
            try? fm.createDirectory(at: docsDir, withIntermediateDirectories: true)
        }
        return docsDir.appendingPathComponent(fileName)
    }

    private static func bundledCompatibilityPolyfillURL() -> URL? {
        let candidateBundles = [Bundle.main, Bundle(for: PerformanceBoostManager.self)]
        for bundle in candidateBundles {
            if let url = bundle.url(forResource: "compat_polyfill", withExtension: "js") {
                return url
            }
        }
        return nil
    }

    private static func loadBundledCompatibilityPolyfillSource() -> String {
        if let url = bundledCompatibilityPolyfillURL(),
           let raw = try? String(contentsOf: url, encoding: .utf8) {
            let normalized = raw.hasPrefix("\u{FEFF}") ? String(raw.dropFirst()) : raw
            if !normalized.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return normalized
            }
        }
        return "(function(){})();"
    }

    private static func sha256Hex(of text: String) -> String {
        let digest = SHA256.hash(data: Data(text.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    static var bundledCompatibilityPolyfillHash: String {
        sha256Hex(of: defaultCompatibilityPolyfillSource)
    }

    private static func isOverrideActiveForCurrentBuild(overrideURL: URL) -> Bool {
        let savedBaseHash = UserDefaults.standard.string(forKey: customPolyfillBaseHashKey)
        if savedBaseHash == bundledCompatibilityPolyfillHash {
            return true
        }
        if let bundleURL = bundledCompatibilityPolyfillURL(),
           let overrideAttrs = try? FileManager.default.attributesOfItem(atPath: overrideURL.path),
           let bundleAttrs = try? FileManager.default.attributesOfItem(atPath: bundleURL.path),
           let overrideDate = overrideAttrs[.modificationDate] as? Date,
           let bundleDate = bundleAttrs[.modificationDate] as? Date,
           overrideDate > bundleDate {
            return true
        }
        return false
    }

    private static func loadEffectiveCompatibilitySource(overrideURL: URL) -> String {
        if let raw = try? String(contentsOf: overrideURL, encoding: .utf8) {
            let normalized = raw.hasPrefix("\u{FEFF}") ? String(raw.dropFirst()) : raw
            if !normalized.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                if isOverrideActiveForCurrentBuild(overrideURL: overrideURL) {
                    return normalized
                }
                try? FileManager.default.removeItem(at: overrideURL)
                UserDefaults.standard.removeObject(forKey: customPolyfillBaseHashKey)
            }
        }
        return defaultCompatibilityPolyfillSource
    }

    private static func buildUserScript(from source: String) -> WKUserScript {
        WKUserScript(
            source: source,
            injectionTime: .atDocumentStart,
            forMainFrameOnly: false
        )
    }

    private func postUpdatedNotification(userInfo: [AnyHashable: Any]? = nil) {
        if Thread.isMainThread {
            NotificationCenter.default.post(name: Self.didUpdateNotification, object: nil, userInfo: userInfo)
        } else {
            DispatchQueue.main.async {
                NotificationCenter.default.post(name: Self.didUpdateNotification, object: nil, userInfo: userInfo)
            }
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
            postUpdatedNotification()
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

    var customCompatibilityPolyfillRemoteURL: String? {
        get {
            let raw = UserDefaults.standard.string(forKey: customPolyfillRemoteURLKey)?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return (raw?.isEmpty == false) ? raw : Self.defaultRemoteCompatibilityPolyfillURL
        }
        set {
            let trimmed = newValue?.trimmingCharacters(in: .whitespacesAndNewlines)
            if let trimmed = trimmed, !trimmed.isEmpty {
                UserDefaults.standard.set(trimmed, forKey: customPolyfillRemoteURLKey)
            } else {
                UserDefaults.standard.removeObject(forKey: customPolyfillRemoteURLKey)
            }
        }
    }

    func customCompatibilityPolyfillFileURL() -> URL {
        return Self.resolveOverrideFileURL(fileName: customPolyfillFileName)
    }

    var hasCustomCompatibilityPolyfill: Bool {
        let fileURL = customCompatibilityPolyfillFileURL()
        guard let raw = try? String(contentsOf: fileURL, encoding: .utf8) else {
            return false
        }
        let normalized = raw.hasPrefix("\u{FEFF}") ? String(raw.dropFirst()) : raw
        guard !normalized.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return false
        }
        return Self.isOverrideActiveForCurrentBuild(overrideURL: fileURL)
    }

    func effectiveCompatibilityPolyfillSource() -> String {
        stateLock.lock()
        let src = cachedCompatSource
        stateLock.unlock()
        return src
    }

    @discardableResult
    func saveCustomCompatibilityPolyfill(_ source: String) -> Bool {
        let normalized = source.hasPrefix("\u{FEFF}") ? String(source.dropFirst()) : source
        guard !normalized.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return false
        }
        let fileURL = customCompatibilityPolyfillFileURL()
        do {
            try normalized.write(to: fileURL, atomically: true, encoding: .utf8)
        } catch {
            return false
        }
        UserDefaults.standard.set(Self.bundledCompatibilityPolyfillHash, forKey: Self.customPolyfillBaseHashKey)

        stateLock.lock()
        cachedCompatSource = normalized
        cachedCompatibilityScript = Self.buildUserScript(from: normalized)
        compatSourceRevision &+= 1
        stateLock.unlock()

        postUpdatedNotification()
        return true
    }

    func resetCustomCompatibilityPolyfill() {
        let fileURL = customCompatibilityPolyfillFileURL()
        try? FileManager.default.removeItem(at: fileURL)
        UserDefaults.standard.removeObject(forKey: Self.customPolyfillBaseHashKey)
        stateLock.lock()
        cachedCompatSource = Self.defaultCompatibilityPolyfillSource
        cachedCompatibilityScript = Self.buildUserScript(from: Self.defaultCompatibilityPolyfillSource)
        compatSourceRevision &+= 1
        stateLock.unlock()

        postUpdatedNotification()
    }

    func reloadCompatibilityPolyfillIfChangedOnDisk() {
        let diskSource = Self.loadEffectiveCompatibilitySource(overrideURL: customCompatibilityPolyfillFileURL())
        var changed = false
        stateLock.lock()
        if diskSource != cachedCompatSource {
            cachedCompatSource = diskSource
            cachedCompatibilityScript = Self.buildUserScript(from: diskSource)
            compatSourceRevision &+= 1
            changed = true
        }
        stateLock.unlock()
        if changed {
            postUpdatedNotification()
        }
    }

    func updateCompatibilityPolyfillFromRemote(urlString: String, completion: @escaping (Bool, String?) -> Void) {
        let trimmed = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed),
              let scheme = url.scheme?.lowercased(),
              scheme == "https" || scheme == "http",
              url.host != nil else {
            DispatchQueue.main.async {
                completion(false, "请输入有效的 http/https 补丁链接")
            }
            return
        }

        customCompatibilityPolyfillRemoteURL = trimmed

        let config = URLSessionConfiguration.ephemeral
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.timeoutIntervalForRequest = 20
        config.timeoutIntervalForResource = 30
        let session = URLSession(configuration: config)

        session.dataTask(with: url) { [weak self] data, response, error in
            defer { session.finishTasksAndInvalidate() }
            guard let self = self else { return }

            if let error = error {
                DispatchQueue.main.async {
                    completion(false, "下载失败：\(error.localizedDescription)")
                }
                return
            }

            if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
                DispatchQueue.main.async {
                    completion(false, "服务器返回异常状态码：HTTP \(http.statusCode)")
                }
                return
            }

            guard let data = data,
                  let text = String(data: data, encoding: .utf8) else {
                DispatchQueue.main.async {
                    completion(false, "无法以 UTF-8 文本解析补丁内容")
                }
                return
            }

            let normalized = text.hasPrefix("\u{FEFF}") ? String(text.dropFirst()) : text
            let body = normalized.trimmingCharacters(in: .whitespacesAndNewlines)
            let prefixLower = String(body.prefix(512)).lowercased()
            if body.isEmpty ||
                prefixLower.hasPrefix("<!doctype html") ||
                prefixLower.hasPrefix("<html") ||
                prefixLower.hasPrefix("<?xml") {
                DispatchQueue.main.async {
                    completion(false, "下载内容不是有效的 JS 补丁脚本")
                }
                return
            }

            let saved = self.saveCustomCompatibilityPolyfill(normalized)
            DispatchQueue.main.async {
                if saved {
                    completion(true, nil)
                } else {
                    completion(false, "写入本地补丁文件失败")
                }
            }
        }.resume()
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
        postUpdatedNotification(userInfo: ["host": cleanHost])
    }

    func clearHostOverride(forHost host: String) {
        let cleanHost = host.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !cleanHost.isEmpty else { return }
        DomainSettingsStore.shared.removeSetting(domain: cleanHost, setting: Self.domainSettingKey)
        postUpdatedNotification(userInfo: ["host": cleanHost])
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
        let polyfill = config.alwaysApplyCompatibilityPolyfills
        stateLock.lock()
        let rev = compatSourceRevision
        stateLock.unlock()
        return "\(polyfill ? 1 : 0)|\(rev)"
    }

    func activeUserScripts(forHost host: String?) -> [WKUserScript] {
        guard config.alwaysApplyCompatibilityPolyfills else { return [] }
        stateLock.lock()
        let script = cachedCompatibilityScript
        stateLock.unlock()
        return [script]
    }

    static var compatibilityPolyfillScriptSource: String {
        return defaultCompatibilityPolyfillSource
    }

    static let defaultCompatibilityPolyfillSource: String = loadBundledCompatibilityPolyfillSource()
}

final class PerformanceBoostSettingsViewController: UITableViewController {
    var onSettingsChanged: (() -> Void)?

    init() {
        super.init(style: .insetGrouped)
    }

    required init?(coder: NSCoder) { nil }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = "兼容与休眠"
        navigationItem.rightBarButtonItem = UIBarButtonItem(
            title: "完成",
            style: .done,
            target: self,
            action: #selector(handleDone)
        )
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        tableView.reloadData()
    }

    @objc private func handleDone() {
        dismiss(animated: true)
    }

    override func numberOfSections(in tableView: UITableView) -> Int {
        return 2
    }

    override func tableView(_ tableView: UITableView, titleForHeaderInSection section: Int) -> String? {
        switch section {
        case 0: return "基础策略"
        default: return "内置兼容补丁热修改"
        }
    }

    override func tableView(_ tableView: UITableView, titleForFooterInSection section: Int) -> String? {
        guard section == 1 else { return nil }
        return "可免重新打包直接编辑或从远程链接更新兼容补丁；也可在 iOS「文件」App 中直接修改 \(PerformanceBoostManager.shared.customCompatibilityPolyfillFileURL().lastPathComponent)。"
    }

    override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
        switch section {
        case 0: return 2
        default: return 3
        }
    }

    override func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let cell = UITableViewCell(style: .subtitle, reuseIdentifier: nil)
        cell.detailTextLabel?.textColor = .secondaryLabel
        cell.detailTextLabel?.numberOfLines = 0

        let cfg = PerformanceBoostManager.shared.config

        if indexPath.section == 0 {
            cell.selectionStyle = .none
            let toggle = UISwitch()
            toggle.addTarget(self, action: #selector(handleSwitchChanged(_:)), for: .valueChanged)
            switch indexPath.row {
            case 0:
                cell.textLabel?.text = "老系统接口兼容补丁"
                cell.detailTextLabel?.text = "补齐现代 JS 接口、Popover API 与 CSS light-dark()，减少旧版内核报错及透明化"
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

        let manager = PerformanceBoostManager.shared
        cell.selectionStyle = .default
        switch indexPath.row {
        case 0:
            cell.textLabel?.text = "编辑内置兼容补丁"
            if manager.hasCustomCompatibilityPolyfill {
                let len = manager.effectiveCompatibilityPolyfillSource().count
                cell.detailTextLabel?.text = "当前：自定义热覆盖（\(len) 字符）"
            } else {
                cell.detailTextLabel?.text = "当前：出厂内置（含 JS API + Popover + CSS light-dark 修复）"
            }
            cell.accessoryType = .disclosureIndicator
        case 1:
            cell.textLabel?.text = "从远程链接更新补丁"
            cell.detailTextLabel?.text = manager.customCompatibilityPolyfillRemoteURL ?? "填写远程 JS 链接（如 GitHub Raw），免打包热更新"
            cell.accessoryType = .disclosureIndicator
        default:
            cell.textLabel?.text = "恢复出厂内置补丁"
            cell.textLabel?.textColor = manager.hasCustomCompatibilityPolyfill ? .systemRed : .secondaryLabel
            cell.detailTextLabel?.text = manager.hasCustomCompatibilityPolyfill ? "删除本地覆盖文件并恢复默认内置脚本" : "当前已是出厂内置版本"
            cell.accessoryType = .none
        }

        return cell
    }

    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        guard indexPath.section == 1 else { return }

        switch indexPath.row {
        case 0:
            let editorVC = CompatibilityPolyfillEditorViewController()
            editorVC.onSaved = { [weak self] in
                self?.tableView.reloadData()
                self?.onSettingsChanged?()
            }
            if let nav = navigationController {
                nav.pushViewController(editorVC, animated: true)
            } else {
                present(UINavigationController(rootViewController: editorVC), animated: true)
            }
        case 1:
            presentRemoteURLPrompt()
        default:
            confirmResetToDefault()
        }
    }

    private func presentRemoteURLPrompt() {
        let alert = UIAlertController(
            title: "从远程链接更新补丁",
            message: "请输入返回纯 JS 文本的 http/https 链接",
            preferredStyle: .alert
        )
        alert.addTextField { tf in
            tf.placeholder = PerformanceBoostManager.defaultRemoteCompatibilityPolyfillURL
            tf.text = PerformanceBoostManager.shared.customCompatibilityPolyfillRemoteURL
            tf.keyboardType = .URL
            tf.autocapitalizationType = .none
            tf.autocorrectionType = .no
        }
        alert.addAction(UIAlertAction(title: "取消", style: .cancel))
        alert.addAction(UIAlertAction(title: "下载并生效", style: .default) { [weak self] _ in
            let urlStr = alert.textFields?.first?.text ?? ""
            PerformanceBoostManager.shared.updateCompatibilityPolyfillFromRemote(urlString: urlStr) { [weak self] ok, errMsg in
                guard let self = self else { return }
                self.tableView.reloadData()
                if ok {
                    self.onSettingsChanged?()
                }
                let resultAlert = UIAlertController(
                    title: ok ? "补丁已更新" : "更新失败",
                    message: ok ? "已保存为自定义热覆盖，刷新页面即生效。" : (errMsg ?? "未知错误"),
                    preferredStyle: .alert
                )
                resultAlert.addAction(UIAlertAction(title: "确定", style: .default))
                self.present(resultAlert, animated: true)
            }
        })
        present(alert, animated: true)
    }

    private func confirmResetToDefault() {
        guard PerformanceBoostManager.shared.hasCustomCompatibilityPolyfill else { return }
        let alert = UIAlertController(
            title: "恢复出厂内置补丁",
            message: "将移除本地自定义修改，恢复为内置默认兼容补丁。",
            preferredStyle: .alert
        )
        alert.addAction(UIAlertAction(title: "取消", style: .cancel))
        alert.addAction(UIAlertAction(title: "恢复默认", style: .destructive) { [weak self] _ in
            PerformanceBoostManager.shared.resetCustomCompatibilityPolyfill()
            self?.tableView.reloadData()
            self?.onSettingsChanged?()
        })
        present(alert, animated: true)
    }

    @objc private func handleSwitchChanged(_ sender: UISwitch) {
        var cfg = PerformanceBoostManager.shared.config
        switch sender.tag {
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

final class CompatibilityPolyfillEditorViewController: UIViewController {
    var onSaved: (() -> Void)?

    private let textView = UITextView()

    override func viewDidLoad() {
        super.viewDidLoad()
        title = "编辑内置兼容补丁"
        view.backgroundColor = .systemGroupedBackground

        let saveItem = UIBarButtonItem(title: "保存", style: .done, target: self, action: #selector(handleSave))
        let resetItem = UIBarButtonItem(title: "还原默认", style: .plain, target: self, action: #selector(handleRestoreDefault))
        navigationItem.rightBarButtonItems = [saveItem, resetItem]

        if navigationController?.viewControllers.first === self {
            navigationItem.leftBarButtonItem = UIBarButtonItem(title: "关闭", style: .plain, target: self, action: #selector(handleClose))
        }

        textView.translatesAutoresizingMaskIntoConstraints = false
        textView.backgroundColor = .secondarySystemGroupedBackground
        textView.layer.cornerRadius = 12
        textView.clipsToBounds = true
        textView.font = .monospacedSystemFont(ofSize: 12.5, weight: .regular)
        textView.textColor = .label
        textView.autocapitalizationType = .none
        textView.autocorrectionType = .no
        textView.spellCheckingType = .no
        textView.smartQuotesType = .no
        textView.smartDashesType = .no
        textView.smartInsertDeleteType = .no
        textView.textContainerInset = UIEdgeInsets(top: 12, left: 10, bottom: 12, right: 10)
        textView.text = PerformanceBoostManager.shared.effectiveCompatibilityPolyfillSource()

        view.addSubview(textView)

        NSLayoutConstraint.activate([
            textView.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 12),
            textView.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 12),
            textView.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -12),
            textView.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -12)
        ])
    }

    @objc private func handleClose() {
        dismiss(animated: true)
    }

    @objc private func handleRestoreDefault() {
        textView.text = PerformanceBoostManager.defaultCompatibilityPolyfillSource
    }

    @objc private func handleSave() {
        let content = textView.text ?? ""
        guard PerformanceBoostManager.shared.saveCustomCompatibilityPolyfill(content) else {
            let alert = UIAlertController(title: "无法保存", message: "补丁代码不能为空", preferredStyle: .alert)
            alert.addAction(UIAlertAction(title: "确定", style: .default))
            present(alert, animated: true)
            return
        }
        onSaved?()
        if let nav = navigationController, nav.viewControllers.first !== self {
            nav.popViewController(animated: true)
        } else {
            dismiss(animated: true)
        }
    }
}
