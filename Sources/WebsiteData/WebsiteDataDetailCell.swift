import UIKit
import WebKit

final class WebsiteDataDetailCell: UITableViewCell {
    static let reuseIdentifier = "WebsiteDataDetailCell"

    private let logoImageView = UIImageView()
    private let domainLabel = UILabel()
    private let lockBadge = UIView()
    private let lockIcon = UIImageView()
    private let detailLabel = UILabel()
    private let countBadgeLabel = UILabel()
    private var lockBadgeWidthConstraint: NSLayoutConstraint?

    override init(style: UITableViewCell.CellStyle, reuseIdentifier: String?) {
        super.init(style: style, reuseIdentifier: reuseIdentifier)
        backgroundColor = .clear

        logoImageView.translatesAutoresizingMaskIntoConstraints = false
        logoImageView.contentMode = .scaleAspectFit
        logoImageView.layer.cornerRadius = 6
        logoImageView.clipsToBounds = true

        domainLabel.translatesAutoresizingMaskIntoConstraints = false
        domainLabel.font = .systemFont(ofSize: 15.5, weight: .semibold)
        domainLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        lockBadge.translatesAutoresizingMaskIntoConstraints = false
        lockBadge.backgroundColor = UIColor(red: 0.12, green: 0.65, blue: 0.45, alpha: 1.0)
        lockBadge.layer.cornerRadius = 8.5
        lockBadge.clipsToBounds = true

        lockIcon.translatesAutoresizingMaskIntoConstraints = false
        let lockConfig = UIImage.SymbolConfiguration(pointSize: 9.5, weight: .bold)
        lockIcon.image = UIImage(systemName: "lock.fill", withConfiguration: lockConfig)
        lockIcon.tintColor = .white
        lockIcon.contentMode = .scaleAspectFit
        lockBadge.addSubview(lockIcon)

        detailLabel.translatesAutoresizingMaskIntoConstraints = false
        detailLabel.font = .systemFont(ofSize: 12.5, weight: .regular)
        detailLabel.textColor = .secondaryLabel
        detailLabel.lineBreakMode = .byTruncatingTail

        countBadgeLabel.translatesAutoresizingMaskIntoConstraints = false
        countBadgeLabel.font = .systemFont(ofSize: 12, weight: .medium)
        countBadgeLabel.textColor = .tertiaryLabel
        countBadgeLabel.textAlignment = .right

        contentView.addSubview(logoImageView)
        contentView.addSubview(domainLabel)
        contentView.addSubview(lockBadge)
        contentView.addSubview(detailLabel)
        contentView.addSubview(countBadgeLabel)

        let badgeWidth = lockBadge.widthAnchor.constraint(equalToConstant: 17)
        lockBadgeWidthConstraint = badgeWidth

        NSLayoutConstraint.activate([
            logoImageView.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: 16),
            logoImageView.centerYAnchor.constraint(equalTo: contentView.centerYAnchor),
            logoImageView.widthAnchor.constraint(equalToConstant: 28),
            logoImageView.heightAnchor.constraint(equalToConstant: 28),

            domainLabel.leadingAnchor.constraint(equalTo: logoImageView.trailingAnchor, constant: 14),
            domainLabel.topAnchor.constraint(equalTo: contentView.topAnchor, constant: 12),

            lockBadge.leadingAnchor.constraint(equalTo: domainLabel.trailingAnchor, constant: 6),
            lockBadge.centerYAnchor.constraint(equalTo: domainLabel.centerYAnchor),
            lockBadge.trailingAnchor.constraint(lessThanOrEqualTo: countBadgeLabel.leadingAnchor, constant: -6),
            badgeWidth,
            lockBadge.heightAnchor.constraint(equalToConstant: 17),

            lockIcon.centerXAnchor.constraint(equalTo: lockBadge.centerXAnchor),
            lockIcon.centerYAnchor.constraint(equalTo: lockBadge.centerYAnchor),
            lockIcon.widthAnchor.constraint(equalToConstant: 10),
            lockIcon.heightAnchor.constraint(equalToConstant: 10),

            countBadgeLabel.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -12),
            countBadgeLabel.centerYAnchor.constraint(equalTo: domainLabel.centerYAnchor),

            detailLabel.leadingAnchor.constraint(equalTo: domainLabel.leadingAnchor),
            detailLabel.topAnchor.constraint(equalTo: domainLabel.bottomAnchor, constant: 3),
            detailLabel.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -16),
            detailLabel.bottomAnchor.constraint(lessThanOrEqualTo: contentView.bottomAnchor, constant: -10)
        ])
    }

    required init?(coder: NSCoder) { nil }

    func configureForMainGroup(group: MainDomainGroup, countText: String) {
        domainLabel.text = group.mainDomain
        detailLabel.text = Self.formatDataTypes(group.allDataTypes)
        countBadgeLabel.text = countText
        accessoryType = .disclosureIndicator

        let greenColor = UIColor(red: 0.12, green: 0.65, blue: 0.45, alpha: 1.0)
        if group.hasLocked {
            lockBadge.isHidden = false
            lockBadgeWidthConstraint?.constant = 17
            domainLabel.textColor = group.allLocked ? greenColor : .label
        } else {
            lockBadge.isHidden = true
            lockBadgeWidthConstraint?.constant = 0
            domainLabel.textColor = .label
        }

        loadFavicon(for: group.mainDomain)
    }

    func configure(record: WKWebsiteDataRecord, isLocked: Bool, showChevron: Bool = true, countText: String = "") {
        domainLabel.text = record.displayName
        detailLabel.text = Self.formatDataTypes(record.dataTypes)
        countBadgeLabel.text = countText

        accessoryType = showChevron ? .disclosureIndicator : .none

        let greenColor = UIColor(red: 0.12, green: 0.65, blue: 0.45, alpha: 1.0)
        if isLocked {
            domainLabel.textColor = greenColor
            lockBadge.isHidden = false
            lockBadgeWidthConstraint?.constant = 17
        } else {
            domainLabel.textColor = .label
            lockBadge.isHidden = true
            lockBadgeWidthConstraint?.constant = 0
        }

        loadFavicon(for: record.displayName)
    }

    private func loadFavicon(for domain: String) {
        if let cached = FaviconLoader.shared.cachedFavicon(for: domain) {
            logoImageView.image = cached
        } else {
            logoImageView.image = UIImage(systemName: "globe", withConfiguration: UIImage.SymbolConfiguration(pointSize: 22, weight: .regular))?.withTintColor(.systemGray3, renderingMode: .alwaysOriginal)
            FaviconLoader.shared.loadFavicon(for: domain) { [weak self] image in
                DispatchQueue.main.async {
                    if let image = image, self?.domainLabel.text == domain {
                        self?.logoImageView.image = image
                    }
                }
            }
        }
    }

    static func formatDataTypes(_ types: Set<String>) -> String {
        var names: [String] = []

        if types.contains(WKWebsiteDataTypeCookies) {
            names.append("Cookies")
        }
        if types.contains(WKWebsiteDataTypeDiskCache) {
            names.append("磁盘缓存")
        }
        if types.contains(WKWebsiteDataTypeMemoryCache) {
            names.append("缓存")
        }
        if types.contains(WKWebsiteDataTypeOfflineWebApplicationCache) {
            names.append("离线缓存")
        }
        if types.contains(WKWebsiteDataTypeIndexedDBDatabases) {
            names.append("索引数据库")
        }
        if types.contains(WKWebsiteDataTypeLocalStorage) {
            names.append("本地存储")
        }
        if types.contains(WKWebsiteDataTypeSessionStorage) {
            names.append("会话存储")
        }
        if types.contains(WKWebsiteDataTypeWebSQLDatabases) {
            names.append("WebSQL")
        }
        for t in types {
            if t.contains("Fetch") && !names.contains("系统缓存") {
                names.append("系统缓存")
            }
        }

        if names.isEmpty {
            return "网站数据"
        }
        return names.joined(separator: ",")
    }
}
