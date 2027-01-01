import UIKit

final class TabGridViewController: UIViewController, UICollectionViewDataSource, UICollectionViewDelegateFlowLayout {
    private var tabs: [TabItem]
    private var activeIndex: Int
    private var collectionView: UICollectionView?
    private let addButton = TouchButton()
    private let flowLayout = UICollectionViewFlowLayout()
    private var hasScrolledToActiveTabInitially = false

    var onSelectTab: ((Int) -> Void)?
    var onCloseTab: ((Int) -> Void)?
    var onClearAllTabs: (() -> Void)?
    var onNewTab: (() -> Void)?

    init(tabs: [TabItem], activeIndex: Int) {
        self.tabs = tabs
        self.activeIndex = activeIndex
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) {
        nil
    }

    override func viewDidLoad() {
        super.viewDidLoad()

        title = "标签页"
        view.backgroundColor = .systemGroupedBackground

        flowLayout.minimumInteritemSpacing = 12
        flowLayout.minimumLineSpacing = 16
        flowLayout.sectionInset = UIEdgeInsets(top: 16, left: 16, bottom: 88, right: 16)

        let cv = UICollectionView(frame: .zero, collectionViewLayout: flowLayout)
        cv.translatesAutoresizingMaskIntoConstraints = false
        cv.backgroundColor = .clear
        cv.dataSource = self
        cv.delegate = self
        cv.alwaysBounceVertical = true
        cv.showsVerticalScrollIndicator = false
        cv.register(TabGridCell.self, forCellWithReuseIdentifier: "TabGridCell")
        self.collectionView = cv

        addButton.translatesAutoresizingMaskIntoConstraints = false

        var configuration = UIButton.Configuration.filled()
        configuration.image = UIImage(
            systemName: "plus",
            withConfiguration: UIImage.SymbolConfiguration(pointSize: 20, weight: .medium)
        )
        configuration.cornerStyle = .capsule
        configuration.baseBackgroundColor = .systemBlue
        configuration.baseForegroundColor = .white

        addButton.configuration = configuration
        addButton.layer.shadowColor = UIColor.black.cgColor
        addButton.layer.shadowOpacity = 0.1
        addButton.layer.shadowRadius = 8
        addButton.layer.shadowOffset = CGSize(width: 0, height: 3)
        addButton.addTarget(self, action: #selector(handleNewTab), for: .touchUpInside)

        view.addSubview(cv)
        view.addSubview(addButton)

        NSLayoutConstraint.activate([
            cv.topAnchor.constraint(equalTo: view.topAnchor),
            cv.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            cv.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            cv.bottomAnchor.constraint(equalTo: view.bottomAnchor),

            addButton.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            addButton.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -12),
            addButton.widthAnchor.constraint(equalToConstant: 48),
            addButton.heightAnchor.constraint(equalToConstant: 48)
        ])

        navigationItem.leftBarButtonItem = UIBarButtonItem(
            image: UIImage(systemName: "trash"),
            style: .plain,
            target: self,
            action: #selector(handleClearAllTabs)
        )
        navigationItem.rightBarButtonItem = UIBarButtonItem(
            title: "完成",
            style: .done,
            target: self,
            action: #selector(handleDone)
        )
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        guard isViewLoaded, collectionView != nil else { return }
        updateLayoutInsets()

        if !hasScrolledToActiveTabInitially && !tabs.isEmpty && view.bounds.height > 0 {
            hasScrolledToActiveTabInitially = true
            DispatchQueue.main.async { [weak self] in
                guard let self = self,
                      self.isViewLoaded,
                      let collectionView = self.collectionView,
                      !self.tabs.isEmpty else {
                    return
                }
                collectionView.layoutIfNeeded()
                let targetIndex = min(max(self.activeIndex, 0), self.tabs.count - 1)
                if collectionView.numberOfSections > 0,
                   collectionView.numberOfItems(inSection: 0) > targetIndex {
                    collectionView.scrollToItem(
                        at: IndexPath(item: targetIndex, section: 0),
                        at: .centeredVertically,
                        animated: false
                    )
                }
            }
        }
    }

    override func viewWillTransition(to size: CGSize, with coordinator: UIViewControllerTransitionCoordinator) {
        super.viewWillTransition(to: size, with: coordinator)
        coordinator.animate(alongsideTransition: { [weak self] _ in
            self?.updateLayoutInsets()
            self?.view.layoutIfNeeded()
        }, completion: { [weak self] _ in
            self?.updateLayoutInsets()
        })
    }

    private func updateLayoutInsets() {
        guard isViewLoaded, let cv = collectionView, let layout = cv.collectionViewLayout as? UICollectionViewFlowLayout else { return }

        let safe = cv.safeAreaInsets
        let padding: CGFloat = 16
        let spacing: CGFloat = 16
        let totalWidth = cv.bounds.width
        guard totalWidth > 0 else { return }

        let leftInset = max(padding, safe.left + 12)
        let rightInset = max(padding, safe.right + 12)
        let usableWidth = max(120, totalWidth - leftInset - rightInset)
        let isLandscape = totalWidth > cv.bounds.height
        let columns: CGFloat = (isLandscape && usableWidth >= 520) ? 4 : 2

        let itemWidth = floor((usableWidth - spacing * (columns - 1)) / columns)
        let itemHeight = floor(itemWidth * (isLandscape ? 1.2 : 1.35))

        let newItemSize = CGSize(width: itemWidth, height: itemHeight)
        let sizeChanged = layout.itemSize != newItemSize
        if sizeChanged {
            layout.itemSize = newItemSize
        }

        let totalTabs = tabs.count
        let rows = max(1, Int(ceil(Double(totalTabs) / Double(columns))))
        let totalCardsHeight = CGFloat(rows) * itemHeight + CGFloat(max(0, rows - 1)) * spacing

        let bottomSpace: CGFloat = 88
        let topBarHeight = (navigationController?.navigationBar.frame.height ?? 44) + view.safeAreaInsets.top
        let availableHeight = view.bounds.height - topBarHeight - bottomSpace

        let targetTop: CGFloat
        if availableHeight > totalCardsHeight && totalTabs > 0 {
            targetTop = availableHeight - totalCardsHeight + 16
        } else {
            targetTop = 16
        }

        let newInsets = UIEdgeInsets(top: max(16, targetTop), left: leftInset, bottom: bottomSpace, right: rightInset)
        if layout.sectionInset != newInsets || sizeChanged {
            layout.sectionInset = newInsets
            layout.invalidateLayout()
        }
    }

    func reloadGrid() {
        guard isViewLoaded, let cv = collectionView else { return }
        cv.reloadData()
    }

    func collectionView(_ collectionView: UICollectionView, numberOfItemsInSection section: Int) -> Int {
        tabs.count
    }

    func collectionView(
        _ collectionView: UICollectionView,
        cellForItemAt indexPath: IndexPath
    ) -> UICollectionViewCell {
        let cell = collectionView.dequeueReusableCell(
            withReuseIdentifier: "TabGridCell",
            for: indexPath
        ) as! TabGridCell

        guard indexPath.item < tabs.count else { return cell }
        let tab = tabs[indexPath.item]
        cell.configure(tab: tab, isActive: indexPath.item == activeIndex)

        cell.onClose = { [weak self] in
            guard let self = self, let currentIndex = self.tabs.firstIndex(where: { $0.id == tab.id }) else { return }
            self.closeTab(at: currentIndex)
        }

        return cell
    }

    func collectionView(_ collectionView: UICollectionView, didSelectItemAt indexPath: IndexPath) {
        guard indexPath.item < tabs.count else { return }
        onSelectTab?(indexPath.item)
        dismiss(animated: true)
    }

    func collectionView(
        _ collectionView: UICollectionView,
        layout collectionViewLayout: UICollectionViewLayout,
        sizeForItemAt indexPath: IndexPath
    ) -> CGSize {
        let width = floor((view.bounds.width - 44) / 2)
        return CGSize(width: width, height: floor(width * 1.35))
    }

    private func closeTab(at index: Int) {
        guard tabs.indices.contains(index) else {
            return
        }

        tabs.remove(at: index)

        if activeIndex == index {
            activeIndex = max(0, index - 1)
        } else if activeIndex > index {
            activeIndex -= 1
        }

        updateLayoutInsets()
        reloadGrid()
        onCloseTab?(index)

        if tabs.isEmpty {
            dismiss(animated: true)
        }
    }

    @objc private func handleClearAllTabs() {
        guard !tabs.isEmpty else { return }
        let alert = UIAlertController(title: "关闭所有标签页", message: "确定要关闭所有标签页吗？", preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "取消", style: .cancel))
        alert.addAction(UIAlertAction(title: "确定关闭", style: .destructive) { [weak self] _ in
            self?.onClearAllTabs?()
            self?.dismiss(animated: true)
        })
        present(alert, animated: true)
    }

    @objc private func handleNewTab() {
        dismiss(animated: true) { [weak self] in
            self?.onNewTab?()
        }
    }

    @objc private func handleDone() {
        dismiss(animated: true)
    }
}

final class TabGridCell: UICollectionViewCell {
    private let headerView = UIView()
    private let thumbnailView = UIImageView()
    private let titleLabel = UILabel()
    private let closeButton = TouchButton()

    var onClose: (() -> Void)?

    override init(frame: CGRect) {
        super.init(frame: frame)

        contentView.backgroundColor = .secondarySystemGroupedBackground
        contentView.layer.cornerRadius = 14
        contentView.layer.masksToBounds = true

        headerView.translatesAutoresizingMaskIntoConstraints = false
        headerView.backgroundColor = .secondarySystemGroupedBackground

        thumbnailView.translatesAutoresizingMaskIntoConstraints = false
        thumbnailView.contentMode = .scaleAspectFill
        thumbnailView.clipsToBounds = true
        thumbnailView.backgroundColor = .systemBackground

        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        titleLabel.font = .systemFont(ofSize: 12, weight: .medium)
        titleLabel.textColor = .label
        titleLabel.lineBreakMode = .byTruncatingTail

        closeButton.translatesAutoresizingMaskIntoConstraints = false
        closeButton.tintColor = .secondaryLabel
        closeButton.setImage(
            UIImage(
                systemName: "xmark.circle.fill",
                withConfiguration: UIImage.SymbolConfiguration(pointSize: 16, weight: .regular)
            ),
            for: .normal
        )
        closeButton.hitTestInsets = UIEdgeInsets(top: -12, left: -12, bottom: -12, right: -12)
        closeButton.addTarget(self, action: #selector(handleClose), for: .touchUpInside)

        headerView.addSubview(titleLabel)
        headerView.addSubview(closeButton)

        contentView.addSubview(headerView)
        contentView.addSubview(thumbnailView)

        NSLayoutConstraint.activate([
            headerView.topAnchor.constraint(equalTo: contentView.topAnchor),
            headerView.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
            headerView.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),
            headerView.heightAnchor.constraint(equalToConstant: 34),

            titleLabel.leadingAnchor.constraint(equalTo: headerView.leadingAnchor, constant: 10),
            titleLabel.trailingAnchor.constraint(equalTo: closeButton.leadingAnchor, constant: -4),
            titleLabel.centerYAnchor.constraint(equalTo: headerView.centerYAnchor),

            closeButton.trailingAnchor.constraint(equalTo: headerView.trailingAnchor, constant: -7),
            closeButton.centerYAnchor.constraint(equalTo: headerView.centerYAnchor),
            closeButton.widthAnchor.constraint(equalToConstant: 24),
            closeButton.heightAnchor.constraint(equalToConstant: 24),

            thumbnailView.topAnchor.constraint(equalTo: headerView.bottomAnchor),
            thumbnailView.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
            thumbnailView.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),
            thumbnailView.bottomAnchor.constraint(equalTo: contentView.bottomAnchor)
        ])
    }

    required init?(coder: NSCoder) {
        nil
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        titleLabel.text = nil
        thumbnailView.image = nil
        contentView.layer.borderWidth = 0
    }

    func configure(tab: TabItem, isActive: Bool) {
        titleLabel.text = tab.title.isEmpty ? "新标签页" : tab.title
        thumbnailView.image = tab.snapshot
        contentView.layer.borderWidth = isActive ? 2 : 0
        contentView.layer.borderColor = isActive ? UIColor.systemBlue.cgColor : UIColor.clear.cgColor
    }

    @objc private func handleClose() {
        onClose?()
    }
}
