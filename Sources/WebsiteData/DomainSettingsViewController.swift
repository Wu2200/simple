import UIKit

final class DomainSettingsViewController: UITableViewController {
    private let domain: String
    var onSettingsChanged: (() -> Void)?
    var onFullscreenChanged: ((Bool) -> Void)?
    var onExtractText: (() -> Void)?

    init(domain: String, onSettingsChanged: (() -> Void)?) {
        self.domain = domain
        self.onSettingsChanged = onSettingsChanged
        super.init(style: .insetGrouped)
    }

    required init?(coder: NSCoder) { nil }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = domain
        navigationItem.rightBarButtonItem = UIBarButtonItem(title: "完成", style: .done, target: self, action: #selector(handleDone))
    }

    @objc private func handleDone() {
        dismiss(animated: true)
    }

    override func numberOfSections(in tableView: UITableView) -> Int {
        return 2
    }

    override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
        return section == 0 ? 5 : 1
    }

    override func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let cell = UITableViewCell(style: .default, reuseIdentifier: nil)

        if indexPath.section == 0 {
            let switchView = UISwitch()
            switchView.tag = indexPath.row

            if indexPath.row == 0 {
                cell.textLabel?.text = "全屏浏览"
                switchView.isOn = DomainSettingsStore.shared.getBool(domain: domain, setting: "autoFullscreen", defaultVal: false)
                switchView.isEnabled = true
                switchView.addTarget(self, action: #selector(handleSwitchChanged(_:)), for: .valueChanged)
            } else if indexPath.row == 1 {
                cell.textLabel?.text = "广告过滤"
                switchView.isOn = DomainSettingsStore.shared.getBool(domain: domain, setting: "adBlock", defaultVal: true)
                switchView.isEnabled = true
                switchView.addTarget(self, action: #selector(handleSwitchChanged(_:)), for: .valueChanged)
            } else if indexPath.row == 2 {
                cell.textLabel?.text = "用户脚本"
                switchView.isOn = DomainSettingsStore.shared.getBool(domain: domain, setting: "userScripts", defaultVal: true)
                switchView.isEnabled = true
                switchView.addTarget(self, action: #selector(handleSwitchChanged(_:)), for: .valueChanged)
            } else if indexPath.row == 3 {
                cell.textLabel?.text = "信任网站证书"
                switchView.isOn = CertificateTrustStore.shared.isHostTrusted(domain)
                switchView.isEnabled = true
                switchView.addTarget(self, action: #selector(handleSwitchChanged(_:)), for: .valueChanged)
            } else if indexPath.row == 4 {
                cell.textLabel?.text = "自定义播放器"
                switchView.isOn = DomainSettingsStore.shared.getBool(domain: domain, setting: "customPlayer", defaultVal: true)
                switchView.isEnabled = true
                switchView.addTarget(self, action: #selector(handleSwitchChanged(_:)), for: .valueChanged)
            }
            cell.accessoryView = switchView
        } else {
            cell.textLabel?.text = "获取网页所有文字"
            cell.textLabel?.textColor = .systemBlue
            cell.textLabel?.textAlignment = .center
        }

        return cell
    }

    @objc private func handleSwitchChanged(_ sender: UISwitch) {
        if sender.tag == 0 {
            DomainSettingsStore.shared.setBool(domain: domain, setting: "autoFullscreen", value: sender.isOn)
            onFullscreenChanged?(sender.isOn)
        } else if sender.tag == 1 {
            DomainSettingsStore.shared.setBool(domain: domain, setting: "adBlock", value: sender.isOn)
            onSettingsChanged?()
        } else if sender.tag == 2 {
            DomainSettingsStore.shared.setBool(domain: domain, setting: "userScripts", value: sender.isOn)
            onSettingsChanged?()
        } else if sender.tag == 3 {
            if sender.isOn {
                CertificateTrustStore.shared.trustHost(domain)
            } else {
                CertificateTrustStore.shared.untrustHost(domain)
            }
            onSettingsChanged?()
        } else if sender.tag == 4 {
            DomainSettingsStore.shared.setBool(domain: domain, setting: "customPlayer", value: sender.isOn)
            onSettingsChanged?()
        }
    }

    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        if indexPath.section == 1 {
            dismiss(animated: true) { [weak self] in
                self?.onExtractText?()
            }
        }
    }
}
