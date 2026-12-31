import UIKit

final class CustomPlayerSettingsViewController: UITableViewController {
    private let settings = CustomPlayerSettings.shared

    init() {
        super.init(style: .insetGrouped)
    }

    required init?(coder: NSCoder) { nil }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = "播放器设置"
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
        return 3
    }

    override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
        switch section {
        case 0: return 3
        case 1: return 4
        default: return 4
        }
    }

    override func tableView(_ tableView: UITableView, titleForHeaderInSection section: Int) -> String? {
        switch section {
        case 0: return "接管与入口"
        case 1: return "播放偏好"
        default: return "手势与进度"
        }
    }

    override func tableView(_ tableView: UITableView, titleForFooterInSection section: Int) -> String? {
        switch section {
        case 0:
            return "开启后会在网页视频上植入轻量播放器按钮，并拦截网页全屏进入自定义播放页；对于加密或 MSE（blob）流会自动提示保留原网页播放。也可在网址栏锁图标中按域名单独开关。"
        default:
            return nil
        }
    }

    override func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        if indexPath.section == 0 {
            let cell = UITableViewCell(style: .default, reuseIdentifier: nil)
            cell.selectionStyle = .none
            let sw = UISwitch()
            sw.tag = indexPath.row
            sw.addTarget(self, action: #selector(handleSwitchChanged(_:)), for: .valueChanged)
            switch indexPath.row {
            case 0:
                cell.textLabel?.text = "启用自定义播放器"
                sw.isOn = settings.isEnabled
            case 1:
                cell.textLabel?.text = "拦截网页全屏进入播放器"
                sw.isOn = settings.interceptFullscreen
            default:
                cell.textLabel?.text = "在视频上显示浮动按钮"
                sw.isOn = settings.showFloatingButton
            }
            cell.accessoryView = sw
            return cell
        }

        if indexPath.section == 1 {
            let cell = UITableViewCell(style: .value1, reuseIdentifier: nil)
            cell.accessoryType = .disclosureIndicator
            switch indexPath.row {
            case 0:
                cell.textLabel?.text = "默认倍速"
                cell.detailTextLabel?.text = formatRate(settings.defaultRate)
            case 1:
                cell.textLabel?.text = "长按加速倍速"
                cell.detailTextLabel?.text = formatRate(settings.longPressRate)
            case 2:
                cell.textLabel?.text = "快进 / 快退步长"
                cell.detailTextLabel?.text = "\(Int(settings.skipSeconds.rounded())) 秒"
            default:
                cell.textLabel?.text = "预缓冲缓存时间"
                cell.detailTextLabel?.text = "\(Int(settings.forwardBufferDuration.rounded())) 秒"
            }
            return cell
        }

        if indexPath.row < 3 {
            let cell = UITableViewCell(style: .default, reuseIdentifier: nil)
            cell.selectionStyle = .none
            let sw = UISwitch()
            sw.tag = 10 + indexPath.row
            sw.addTarget(self, action: #selector(handleSwitchChanged(_:)), for: .valueChanged)
            switch indexPath.row {
            case 0:
                cell.textLabel?.text = "横屏视频自动旋转"
                sw.isOn = settings.autoRotateLandscape
            case 1:
                cell.textLabel?.text = "记住视频播放进度"
                sw.isOn = settings.rememberProgress
            default:
                cell.textLabel?.text = "退出时同步进度回原网页"
                sw.isOn = settings.syncProgressBack
            }
            cell.accessoryView = sw
            return cell
        }

        let cell = UITableViewCell(style: .default, reuseIdentifier: nil)
        cell.textLabel?.text = "清除已保存的播放进度"
        cell.textLabel?.textColor = .systemRed
        cell.textLabel?.textAlignment = .center
        return cell
    }

    @objc private func handleSwitchChanged(_ sender: UISwitch) {
        switch sender.tag {
        case 0: settings.isEnabled = sender.isOn
        case 1: settings.interceptFullscreen = sender.isOn
        case 2: settings.showFloatingButton = sender.isOn
        case 10: settings.autoRotateLandscape = sender.isOn
        case 11: settings.rememberProgress = sender.isOn
        case 12: settings.syncProgressBack = sender.isOn
        default: break
        }
    }

    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)

        if indexPath.section == 1 {
            switch indexPath.row {
            case 0:
                presentRatePicker(title: "默认倍速", options: [0.75, 1.0, 1.25, 1.5, 2.0]) { [weak self] rate in
                    self?.settings.defaultRate = rate
                    self?.tableView.reloadRows(at: [indexPath], with: .none)
                }
            case 1:
                presentRatePicker(title: "长按加速倍速", options: [1.5, 2.0, 2.5, 3.0]) { [weak self] rate in
                    self?.settings.longPressRate = rate
                    self?.tableView.reloadRows(at: [indexPath], with: .none)
                }
            case 2:
                presentSkipPicker { [weak self] seconds in
                    self?.settings.skipSeconds = seconds
                    self?.tableView.reloadRows(at: [indexPath], with: .none)
                }
            default:
                settings.presentForwardBufferDurationPrompt(
                    from: self,
                    onSaved: { [weak self] _ in
                        self?.tableView.reloadRows(at: [indexPath], with: .none)
                    },
                    onInvalid: { [weak self] in
                        let minVal = Int(CustomPlayerSettings.minForwardBufferDuration.rounded())
                        let maxVal = Int(CustomPlayerSettings.maxForwardBufferDuration.rounded())
                        let tip = UIAlertController(title: "无效输入", message: "请输入 \(minVal)–\(maxVal) 之间的秒数。", preferredStyle: .alert)
                        tip.addAction(UIAlertAction(title: "好", style: .default))
                        self?.present(tip, animated: true)
                    }
                )
            }
            return
        }

        if indexPath.section == 2 && indexPath.row == 3 {
            CustomPlayerProgressStore.shared.clearAll()
            let alert = UIAlertController(title: "已清除", message: "已清空所有本地视频播放进度。", preferredStyle: .alert)
            alert.addAction(UIAlertAction(title: "好", style: .default))
            present(alert, animated: true)
        }
    }

    private func formatRate(_ rate: Float) -> String {
        abs(rate - round(rate)) < 0.01 ? String(format: "%.1f×", rate) : String(format: "%.2g×", rate)
    }

    private func presentRatePicker(title: String, options: [Float], onSelect: @escaping (Float) -> Void) {
        let alert = UIAlertController(title: title, message: nil, preferredStyle: .actionSheet)
        for rate in options {
            alert.addAction(UIAlertAction(title: formatRate(rate), style: .default) { _ in
                onSelect(rate)
            })
        }
        alert.addAction(UIAlertAction(title: "取消", style: .cancel))
        if let popover = alert.popoverPresentationController {
            popover.sourceView = view
            popover.sourceRect = CGRect(x: view.bounds.midX, y: view.bounds.midY, width: 0, height: 0)
            popover.permittedArrowDirections = []
        }
        present(alert, animated: true)
    }

    private func presentSkipPicker(onSelect: @escaping (Double) -> Void) {
        let alert = UIAlertController(title: "快进 / 快退步长", message: nil, preferredStyle: .actionSheet)
        for seconds in [5.0, 10.0, 15.0, 30.0] {
            alert.addAction(UIAlertAction(title: "\(Int(seconds)) 秒", style: .default) { _ in
                onSelect(seconds)
            })
        }
        alert.addAction(UIAlertAction(title: "取消", style: .cancel))
        if let popover = alert.popoverPresentationController {
            popover.sourceView = view
            popover.sourceRect = CGRect(x: view.bounds.midX, y: view.bounds.midY, width: 0, height: 0)
            popover.permittedArrowDirections = []
        }
        present(alert, animated: true)
    }
}
