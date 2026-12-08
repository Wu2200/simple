import UIKit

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
