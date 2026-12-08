import UIKit
import WebKit

final class WebsiteRelatedDomainsViewController: UIViewController, UITableViewDataSource, UITableViewDelegate {
    private let mainDomain: String
    private var records: [WKWebsiteDataRecord]
    private let onDataChanged: () -> Void
    private let tableView = UITableView(frame: .zero, style: .plain)

    init(mainDomain: String, records: [WKWebsiteDataRecord], onDataChanged: @escaping () -> Void) {
        self.mainDomain = mainDomain
        self.records = records
        self.onDataChanged = onDataChanged
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { nil }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground
        title = mainDomain

        setupNavigationBar()
        setupHeaderView()
        setupTableView()
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        onDataChanged()
    }

    private func setupNavigationBar() {
        updateRightBarButton()
    }

    private func updateRightBarButton() {
        let allLocked = !records.isEmpty && records.allSatisfy { CookieLockStore.shared.isLocked(domain: $0.displayName) }
        let title = allLocked ? "全部解锁" : "全部锁定"
        let lockItem = UIBarButtonItem(
            title: title,
            style: .plain,
            target: self,
            action: #selector(handleToggleAllLock)
        )
        if mainDomain != "其他域名" {
            let queryItem = UIBarButtonItem(
                title: "查询关联",
                style: .plain,
                target: self,
                action: #selector(handleOpenQuery)
            )
            navigationItem.rightBarButtonItems = [lockItem, queryItem]
        } else {
            navigationItem.rightBarButtonItems = [lockItem]
        }
    }

    @objc private func handleOpenQuery() {
        let queryVC = AssociatedDomainsQueryViewController(mainDomain: mainDomain)
        let nav = UINavigationController(rootViewController: queryVC)
        present(nav, animated: true)
    }

    @objc private func handleToggleAllLock() {
        let allLocked = !records.isEmpty && records.allSatisfy { CookieLockStore.shared.isLocked(domain: $0.displayName) }
        let allNames = records.map { $0.displayName }
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        if allLocked {
            CookieLockStore.shared.unlockAll(domains: allNames)
            CookieLockStore.shared.unlock(domain: mainDomain)
        } else {
            CookieLockStore.shared.lockAll(domains: allNames)
            CookieLockStore.shared.lock(domain: mainDomain)
        }
        updateRightBarButton()
        tableView.reloadData()
    }

    private func setupHeaderView() {
        let header = UIView()
        header.backgroundColor = .clear

        let label = UILabel()
        label.translatesAutoresizingMaskIntoConstraints = false
        label.text = "主站点共 \(records.count) 个域名。点击单项可独立切换锁定；锁定的站点仅保护登录凭据，缓存文件在清理时仍会被正常释放。"
        label.textColor = .secondaryLabel
        label.font = .systemFont(ofSize: 13, weight: .regular)
        label.numberOfLines = 0

        header.addSubview(label)

        if mainDomain != "其他域名" {
            let queryButton = UIButton(type: .system)
            queryButton.translatesAutoresizingMaskIntoConstraints = false
            queryButton.setTitle("查询关联域名", for: .normal)
            queryButton.titleLabel?.font = .systemFont(ofSize: 14, weight: .medium)
            queryButton.addTarget(self, action: #selector(handleOpenQuery), for: .touchUpInside)

            header.addSubview(queryButton)

            NSLayoutConstraint.activate([
                label.topAnchor.constraint(equalTo: header.topAnchor, constant: 12),
                label.leadingAnchor.constraint(equalTo: header.leadingAnchor, constant: 16),
                label.trailingAnchor.constraint(equalTo: header.trailingAnchor, constant: -16),

                queryButton.topAnchor.constraint(equalTo: label.bottomAnchor, constant: 8),
                queryButton.leadingAnchor.constraint(equalTo: header.leadingAnchor, constant: 16),
                queryButton.bottomAnchor.constraint(equalTo: header.bottomAnchor, constant: -10)
            ])
        } else {
            NSLayoutConstraint.activate([
                label.topAnchor.constraint(equalTo: header.topAnchor, constant: 12),
                label.bottomAnchor.constraint(equalTo: header.bottomAnchor, constant: -12),
                label.leadingAnchor.constraint(equalTo: header.leadingAnchor, constant: 16),
                label.trailingAnchor.constraint(equalTo: header.trailingAnchor, constant: -16)
            ])
        }

        let targetSize = CGSize(width: UIScreen.main.bounds.width, height: UIView.layoutFittingCompressedSize.height)
        let size = header.systemLayoutSizeFitting(targetSize, withHorizontalFittingPriority: .required, verticalFittingPriority: .fittingSizeLevel)
        header.frame = CGRect(x: 0, y: 0, width: size.width, height: max(size.height, 46))
        tableView.tableHeaderView = header
    }

    private func setupTableView() {
        tableView.translatesAutoresizingMaskIntoConstraints = false
        tableView.backgroundColor = .systemBackground
        tableView.dataSource = self
        tableView.delegate = self
        tableView.register(WebsiteDataDetailCell.self, forCellReuseIdentifier: WebsiteDataDetailCell.reuseIdentifier)
        tableView.rowHeight = 64
        tableView.separatorInset = UIEdgeInsets(top: 0, left: 60, bottom: 0, right: 0)

        view.addSubview(tableView)
        NSLayoutConstraint.activate([
            tableView.topAnchor.constraint(equalTo: view.topAnchor),
            tableView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            tableView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            tableView.trailingAnchor.constraint(equalTo: view.trailingAnchor)
        ])
    }

    func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
        return records.count
    }

    func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        guard let cell = tableView.dequeueReusableCell(withIdentifier: WebsiteDataDetailCell.reuseIdentifier, for: indexPath) as? WebsiteDataDetailCell else {
            return UITableViewCell()
        }
        let record = records[indexPath.row]
        let isLocked = CookieLockStore.shared.isLocked(domain: record.displayName)
        cell.configure(record: record, isLocked: isLocked, showChevron: false, countText: "")
        return cell
    }

    func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        guard indexPath.row < records.count else { return }
        let record = records[indexPath.row]

        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        CookieLockStore.shared.toggleLock(domain: record.displayName)
        updateRightBarButton()

        if let cell = tableView.cellForRow(at: indexPath) as? WebsiteDataDetailCell {
            let isLocked = CookieLockStore.shared.isLocked(domain: record.displayName)
            cell.configure(record: record, isLocked: isLocked, showChevron: false, countText: "")
        }
    }

    func tableView(_ tableView: UITableView, trailingSwipeActionsConfigurationForRowAt indexPath: IndexPath) -> UISwipeActionsConfiguration? {
        guard indexPath.row < records.count else { return nil }
        let record = records[indexPath.row]
        let isLocked = CookieLockStore.shared.isLocked(domain: record.displayName)

        let deleteAction = UIContextualAction(style: .destructive, title: "删除") { [weak self] _, _, completion in
            WebsiteCleaner.shared.cleanSingleDomain(record: record, cacheOnly: false) {
                guard let self = self else { return }
                self.records.removeAll { $0.displayName == record.displayName }
                self.tableView.reloadData()
                self.updateRightBarButton()
                completion(true)
            }
        }

        let lockActionTitle = isLocked ? "解锁" : "锁定"
        let lockAction = UIContextualAction(style: .normal, title: lockActionTitle) { [weak self] _, _, completion in
            CookieLockStore.shared.toggleLock(domain: record.displayName)
            self?.updateRightBarButton()
            self?.tableView.reloadRows(at: [indexPath], with: .automatic)
            completion(true)
        }
        lockAction.backgroundColor = isLocked ? .systemGray : UIColor(red: 0.12, green: 0.65, blue: 0.45, alpha: 1.0)

        return UISwipeActionsConfiguration(actions: [deleteAction, lockAction])
    }
}
