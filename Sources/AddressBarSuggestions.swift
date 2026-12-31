import UIKit

struct AddressSuggestionItem: Equatable {
    enum Kind: Equatable {
        case bookmark
        case history
    }

    let kind: Kind
    let title: String
    let urlString: String
    let url: URL
    let subtitle: String
}

enum AddressSuggestionMatcher {
    static func match(
        query rawQuery: String,
        bookmarks: [BookmarkItem],
        history: [BrowserHistoryItem],
        limit: Int = 8
    ) -> [AddressSuggestionItem] {
        let trimmed = rawQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, limit > 0 else { return [] }

        let tokens = trimmed
            .lowercased()
            .split(whereSeparator: { $0.isWhitespace })
            .map(String.init)
        guard !tokens.isEmpty else { return [] }

        struct Candidate {
            let item: AddressSuggestionItem
            let score: Int
            let orderIndex: Int
        }

        var seenURLs = Set<String>()
        var candidates: [Candidate] = []
        var orderCounter = 0

        func normalizedKey(for urlString: String) -> String {
            var s = urlString.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            while s.hasSuffix("/") && s.count > 8 {
                s.removeLast()
            }
            return s
        }

        func displaySubtitle(for url: URL, fallback: String) -> String {
            guard let host = url.host, !host.isEmpty else { return fallback }
            let cleanHost = host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
            let path = url.path
            if path.isEmpty || path == "/" {
                return cleanHost
            }
            return cleanHost + path
        }

        func computeScore(title: String, urlString: String, host: String, isBookmark: Bool) -> Int? {
            let lowerTitle = title.lowercased()
            let lowerURL = urlString.lowercased()
            let lowerHost = host.lowercased()
            let cleanHost = lowerHost.hasPrefix("www.") ? String(lowerHost.dropFirst(4)) : lowerHost

            for token in tokens {
                if !lowerTitle.contains(token) && !lowerURL.contains(token) {
                    return nil
                }
            }

            let fullQuery = trimmed.lowercased()
            var score = isBookmark ? 20 : 0

            if lowerTitle.hasPrefix(fullQuery) {
                score += 100
            } else if cleanHost.hasPrefix(fullQuery) || lowerHost.hasPrefix(fullQuery) {
                score += 90
            } else if lowerTitle.contains(fullQuery) {
                score += 65
            } else if cleanHost.contains(fullQuery) || lowerURL.contains(fullQuery) {
                score += 50
            } else {
                score += 30
            }

            return score
        }

        for bookmark in bookmarks where !bookmark.isFolder {
            let rawURL = bookmark.urlString.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let url = URL(string: rawURL),
                  let scheme = url.scheme?.lowercased(),
                  scheme == "http" || scheme == "https" else {
                continue
            }
            let key = normalizedKey(for: rawURL)
            guard !seenURLs.contains(key) else { continue }
            let host = url.host ?? ""
            let title = bookmark.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? (host.isEmpty ? rawURL : host)
                : bookmark.title
            guard let score = computeScore(title: title, urlString: rawURL, host: host, isBookmark: true) else {
                continue
            }
            seenURLs.insert(key)
            candidates.append(Candidate(
                item: AddressSuggestionItem(
                    kind: .bookmark,
                    title: title,
                    urlString: rawURL,
                    url: url,
                    subtitle: displaySubtitle(for: url, fallback: rawURL)
                ),
                score: score,
                orderIndex: orderCounter
            ))
            orderCounter += 1
        }

        for entry in history {
            let rawURL = entry.urlString.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let url = URL(string: rawURL),
                  let scheme = url.scheme?.lowercased(),
                  scheme == "http" || scheme == "https" else {
                continue
            }
            let key = normalizedKey(for: rawURL)
            guard !seenURLs.contains(key) else { continue }
            let host = url.host ?? ""
            let title = entry.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? (host.isEmpty ? rawURL : host)
                : entry.title
            guard let score = computeScore(title: title, urlString: rawURL, host: host, isBookmark: false) else {
                continue
            }
            seenURLs.insert(key)
            candidates.append(Candidate(
                item: AddressSuggestionItem(
                    kind: .history,
                    title: title,
                    urlString: rawURL,
                    url: url,
                    subtitle: displaySubtitle(for: url, fallback: rawURL)
                ),
                score: score,
                orderIndex: orderCounter
            ))
            orderCounter += 1
        }

        candidates.sort {
            if $0.score != $1.score {
                return $0.score > $1.score
            }
            return $0.orderIndex < $1.orderIndex
        }

        return Array(candidates.prefix(limit)).map(\.item)
    }
}

private final class AddressSuggestionCell: UITableViewCell {
    static let reuseID = "AddressSuggestionCell"

    private let iconContainer = UIView()
    private let iconView = UIImageView()
    private let titleLabel = UILabel()
    private let subtitleLabel = UILabel()

    override init(style: UITableViewCell.CellStyle, reuseIdentifier: String?) {
        super.init(style: style, reuseIdentifier: reuseIdentifier)
        backgroundColor = .clear
        contentView.backgroundColor = .clear

        let selectedBg = UIView()
        selectedBg.backgroundColor = UIColor.label.withAlphaComponent(0.08)
        selectedBackgroundView = selectedBg

        iconContainer.translatesAutoresizingMaskIntoConstraints = false
        iconContainer.layer.cornerRadius = 14
        iconContainer.layer.cornerCurve = .continuous
        iconContainer.clipsToBounds = true

        iconView.translatesAutoresizingMaskIntoConstraints = false
        iconView.contentMode = .scaleAspectFit
        iconContainer.addSubview(iconView)

        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        titleLabel.font = .systemFont(ofSize: 14.5, weight: .medium)
        titleLabel.textColor = .label
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.numberOfLines = 1

        subtitleLabel.translatesAutoresizingMaskIntoConstraints = false
        subtitleLabel.font = .systemFont(ofSize: 12, weight: .regular)
        subtitleLabel.textColor = .secondaryLabel
        subtitleLabel.lineBreakMode = .byTruncatingTail
        subtitleLabel.numberOfLines = 1

        let textStack = UIStackView(arrangedSubviews: [titleLabel, subtitleLabel])
        textStack.translatesAutoresizingMaskIntoConstraints = false
        textStack.axis = .vertical
        textStack.alignment = .fill
        textStack.spacing = 2

        contentView.addSubview(iconContainer)
        contentView.addSubview(textStack)

        NSLayoutConstraint.activate([
            iconContainer.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: 12),
            iconContainer.centerYAnchor.constraint(equalTo: contentView.centerYAnchor),
            iconContainer.widthAnchor.constraint(equalToConstant: 28),
            iconContainer.heightAnchor.constraint(equalToConstant: 28),

            iconView.centerXAnchor.constraint(equalTo: iconContainer.centerXAnchor),
            iconView.centerYAnchor.constraint(equalTo: iconContainer.centerYAnchor),
            iconView.widthAnchor.constraint(equalToConstant: 14),
            iconView.heightAnchor.constraint(equalToConstant: 14),

            textStack.leadingAnchor.constraint(equalTo: iconContainer.trailingAnchor, constant: 10),
            textStack.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -14),
            textStack.centerYAnchor.constraint(equalTo: contentView.centerYAnchor)
        ])
    }

    required init?(coder: NSCoder) { nil }

    func configure(with item: AddressSuggestionItem, query: String) {
        switch item.kind {
        case .bookmark:
            iconContainer.backgroundColor = UIColor.systemOrange.withAlphaComponent(0.15)
            iconView.tintColor = .systemOrange
            iconView.image = UIImage(
                systemName: "star.fill",
                withConfiguration: UIImage.SymbolConfiguration(pointSize: 12, weight: .semibold)
            )
        case .history:
            iconContainer.backgroundColor = UIColor.secondarySystemFill
            iconView.tintColor = .secondaryLabel
            iconView.image = UIImage(
                systemName: "clock",
                withConfiguration: UIImage.SymbolConfiguration(pointSize: 12, weight: .medium)
            )
        }

        titleLabel.attributedText = highlightedText(
            item.title,
            query: query,
            baseFont: .systemFont(ofSize: 14.5, weight: .medium),
            highlightFont: .systemFont(ofSize: 14.5, weight: .bold),
            baseColor: .label,
            highlightColor: .systemBlue
        )
        subtitleLabel.attributedText = highlightedText(
            item.subtitle,
            query: query,
            baseFont: .systemFont(ofSize: 12, weight: .regular),
            highlightFont: .systemFont(ofSize: 12, weight: .semibold),
            baseColor: .secondaryLabel,
            highlightColor: .systemBlue
        )
    }

    private func highlightedText(
        _ text: String,
        query: String,
        baseFont: UIFont,
        highlightFont: UIFont,
        baseColor: UIColor,
        highlightColor: UIColor
    ) -> NSAttributedString {
        let attr = NSMutableAttributedString(
            string: text,
            attributes: [.font: baseFont, .foregroundColor: baseColor]
        )
        let tokens = query
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .split(whereSeparator: { $0.isWhitespace })
            .map(String.init)
        let lowerNS = text.lowercased() as NSString
        for token in tokens where !token.isEmpty {
            var searchRange = NSRange(location: 0, length: lowerNS.length)
            while searchRange.location < lowerNS.length {
                let found = lowerNS.range(of: token, options: [], range: searchRange)
                if found.location == NSNotFound { break }
                attr.addAttributes([.font: highlightFont, .foregroundColor: highlightColor], range: found)
                let nextLocation = found.location + max(1, found.length)
                searchRange = NSRange(location: nextLocation, length: max(0, lowerNS.length - nextLocation))
            }
        }
        return attr
    }
}

final class AddressSuggestionsView: UIView, UITableViewDataSource, UITableViewDelegate {
    static let rowHeight: CGFloat = 52

    var onSelect: ((AddressSuggestionItem) -> Void)?

    private let blurView = UIVisualEffectView(effect: UIBlurEffect(style: .systemChromeMaterial))
    private let tableView = UITableView(frame: .zero, style: .plain)
    private var heightConstraint: NSLayoutConstraint?
    private var items: [AddressSuggestionItem] = []
    private var currentQuery: String = ""

    override init(frame: CGRect) {
        super.init(frame: frame)
        isHidden = true
        alpha = 0

        layer.cornerRadius = 16
        layer.cornerCurve = .continuous
        layer.shadowColor = UIColor.black.cgColor
        layer.shadowOpacity = 0.14
        layer.shadowRadius = 14
        layer.shadowOffset = CGSize(width: 0, height: 4)
        backgroundColor = .clear

        blurView.translatesAutoresizingMaskIntoConstraints = false
        blurView.layer.cornerRadius = 16
        blurView.layer.cornerCurve = .continuous
        blurView.layer.borderWidth = 0.5
        blurView.layer.borderColor = UIColor.separator.withAlphaComponent(0.35).cgColor
        blurView.clipsToBounds = true
        addSubview(blurView)

        tableView.translatesAutoresizingMaskIntoConstraints = false
        tableView.backgroundColor = .clear
        tableView.separatorInset = UIEdgeInsets(top: 0, left: 50, bottom: 0, right: 12)
        tableView.rowHeight = Self.rowHeight
        tableView.showsVerticalScrollIndicator = true
        tableView.keyboardDismissMode = .none
        tableView.dataSource = self
        tableView.delegate = self
        tableView.register(AddressSuggestionCell.self, forCellReuseIdentifier: AddressSuggestionCell.reuseID)
        blurView.contentView.addSubview(tableView)

        let height = heightConstraint ?? heightAnchor.constraint(equalToConstant: 0)
        height.priority = .defaultHigh
        heightConstraint = height

        NSLayoutConstraint.activate([
            height,
            blurView.topAnchor.constraint(equalTo: topAnchor),
            blurView.leadingAnchor.constraint(equalTo: leadingAnchor),
            blurView.trailingAnchor.constraint(equalTo: trailingAnchor),
            blurView.bottomAnchor.constraint(equalTo: bottomAnchor),

            tableView.topAnchor.constraint(equalTo: blurView.contentView.topAnchor),
            tableView.leadingAnchor.constraint(equalTo: blurView.contentView.leadingAnchor),
            tableView.trailingAnchor.constraint(equalTo: blurView.contentView.trailingAnchor),
            tableView.bottomAnchor.constraint(equalTo: blurView.contentView.bottomAnchor)
        ])
    }

    required init?(coder: NSCoder) { nil }

    func update(items: [AddressSuggestionItem], query: String) {
        self.items = items
        self.currentQuery = query
        tableView.reloadData()

        guard !items.isEmpty else {
            hide()
            return
        }

        let desiredHeight = CGFloat(items.count) * Self.rowHeight
        heightConstraint?.constant = min(desiredHeight, 312)
        if isHidden || alpha < 1 {
            isHidden = false
            UIView.animate(withDuration: 0.16, delay: 0, options: [.beginFromCurrentState, .curveEaseOut, .allowUserInteraction]) {
                self.alpha = 1
            }
        }
    }

    func hide(animated: Bool = true) {
        items = []
        currentQuery = ""
        guard !isHidden else { return }
        if !animated {
            layer.removeAllAnimations()
            alpha = 0
            isHidden = true
            tableView.reloadData()
            return
        }
        UIView.animate(withDuration: 0.14, delay: 0, options: [.beginFromCurrentState, .allowUserInteraction], animations: {
            self.alpha = 0
        }) { [weak self] finished in
            guard let self = self else { return }
            if finished && self.items.isEmpty {
                self.isHidden = true
                self.tableView.reloadData()
            }
        }
    }

    func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
        items.count
    }

    func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        guard let cell = tableView.dequeueReusableCell(withIdentifier: AddressSuggestionCell.reuseID, for: indexPath) as? AddressSuggestionCell else {
            return UITableViewCell()
        }
        cell.configure(with: items[indexPath.row], query: currentQuery)
        return cell
    }

    func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        guard items.indices.contains(indexPath.row) else { return }
        onSelect?(items[indexPath.row])
    }
}
