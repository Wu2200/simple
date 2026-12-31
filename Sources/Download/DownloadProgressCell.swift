import UIKit

final class DownloadProgressCell: UITableViewCell {
    private let titleLabel = UILabel()
    private let detailLabel = UILabel()
    private let progressView = UIProgressView(progressViewStyle: .default)
    private let errorLabel = UILabel()
    private let retryButton = UIButton(type: .system)
    private let removeButton = UIButton(type: .system)

    var taskID: String = ""
    var onRemove: (() -> Void)?
    var onRetry: (() -> Void)?

    override init(style: UITableViewCell.CellStyle, reuseIdentifier: String?) {
        super.init(style: style, reuseIdentifier: reuseIdentifier)
        setupViews()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        setupViews()
    }

    private func setupViews() {
        selectionStyle = .none

        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        titleLabel.font = .systemFont(ofSize: 15, weight: .semibold)
        titleLabel.textColor = .label
        titleLabel.lineBreakMode = .byTruncatingMiddle

        detailLabel.translatesAutoresizingMaskIntoConstraints = false
        detailLabel.font = .systemFont(ofSize: 12, weight: .regular)
        detailLabel.textColor = .secondaryLabel
        detailLabel.textAlignment = .right

        progressView.translatesAutoresizingMaskIntoConstraints = false
        progressView.layer.cornerRadius = 2
        progressView.clipsToBounds = true

        errorLabel.translatesAutoresizingMaskIntoConstraints = false
        errorLabel.font = .systemFont(ofSize: 12, weight: .medium)
        errorLabel.textColor = .systemRed
        errorLabel.numberOfLines = 2
        errorLabel.isHidden = true

        retryButton.translatesAutoresizingMaskIntoConstraints = false
        retryButton.setImage(UIImage(systemName: "arrow.clockwise.circle.fill"), for: .normal)
        retryButton.tintColor = .systemBlue
        retryButton.addTarget(self, action: #selector(handleRetry), for: .touchUpInside)
        retryButton.isHidden = true

        removeButton.translatesAutoresizingMaskIntoConstraints = false
        removeButton.setImage(UIImage(systemName: "xmark.circle.fill"), for: .normal)
        removeButton.tintColor = .systemGray3
        removeButton.addTarget(self, action: #selector(handleRemove), for: .touchUpInside)

        let actionStack = UIStackView(arrangedSubviews: [retryButton, removeButton])
        actionStack.translatesAutoresizingMaskIntoConstraints = false
        actionStack.axis = .horizontal
        actionStack.spacing = 8
        actionStack.alignment = .center

        let topRow = UIStackView(arrangedSubviews: [titleLabel, detailLabel, actionStack])
        topRow.translatesAutoresizingMaskIntoConstraints = false
        topRow.axis = .horizontal
        topRow.spacing = 8
        topRow.alignment = .center

        let mainStack = UIStackView(arrangedSubviews: [topRow, progressView, errorLabel])
        mainStack.translatesAutoresizingMaskIntoConstraints = false
        mainStack.axis = .vertical
        mainStack.spacing = 6

        contentView.addSubview(mainStack)

        NSLayoutConstraint.activate([
            retryButton.widthAnchor.constraint(equalToConstant: 24),
            retryButton.heightAnchor.constraint(equalToConstant: 24),
            removeButton.widthAnchor.constraint(equalToConstant: 24),
            removeButton.heightAnchor.constraint(equalToConstant: 24),
            progressView.heightAnchor.constraint(equalToConstant: 4),

            mainStack.topAnchor.constraint(equalTo: contentView.topAnchor, constant: 10),
            mainStack.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: 16),
            mainStack.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -16),
            mainStack.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -10)
        ])
    }

    @objc private func handleRemove() {
        onRemove?()
    }

    @objc private func handleRetry() {
        onRetry?()
    }

    func configure(with item: ActiveDownloadItem) {
        self.taskID = item.id
        titleLabel.text = item.filename
        if item.isFailed {
            progressView.progressTintColor = .systemRed
            progressView.progress = 1.0
            detailLabel.text = "下载失败"
            detailLabel.textColor = .systemRed
            let reason = item.errorMessage ?? "网络连接断开"
            errorLabel.text = "失败原因: \(reason)"
            errorLabel.isHidden = false
            retryButton.isHidden = false
        } else if item.isRetrying {
            progressView.progressTintColor = .systemOrange
            progressView.progress = item.progress
            detailLabel.text = item.statusText ?? "正在重试"
            detailLabel.textColor = .systemOrange
            errorLabel.isHidden = true
            retryButton.isHidden = true
        } else {
            progressView.progressTintColor = .systemBlue
            progressView.progress = item.progress
            detailLabel.textColor = .secondaryLabel
            errorLabel.isHidden = true
            retryButton.isHidden = true

            let percent = Int(item.progress * 100)
            if let statusText = item.statusText, !statusText.isEmpty, item.totalBytes == 0 && item.writtenBytes == 0 {
                detailLabel.text = statusText
            } else {
                let writtenStr = ByteCountFormatter.string(fromByteCount: item.writtenBytes, countStyle: .file)
                let totalStr = item.totalBytes > 0 ? ByteCountFormatter.string(fromByteCount: item.totalBytes, countStyle: .file) : ""
                detailLabel.text = totalStr.isEmpty ? "\(writtenStr) • \(percent)%" : "\(writtenStr)/\(totalStr) • \(percent)%"
            }
        }
    }
}
