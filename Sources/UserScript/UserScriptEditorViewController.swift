import UIKit

final class UserScriptEditorViewController: UIViewController, UITextViewDelegate {
    private var script: UserScript?
    var onSave: ((UserScript) -> Void)?

    let nameField = UITextField()
    let matchField = UITextView()
    private let matchPlaceholderLabel = UILabel()
    private let codeHeaderLabel = UILabel()
    let overwriteClipboardButton = TouchButton()
    let textView = UITextView()
    private var isMatchAutoSyncedFromCode = false
    private var draftExcludedHosts: [String] = []
    private var overwriteFeedbackWorkItem: DispatchWorkItem?

    init(script: UserScript?) {
        self.script = script
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { nil }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = script == nil ? "新建油猴脚本" : "编辑脚本"
        view.backgroundColor = .systemGroupedBackground

        navigationItem.rightBarButtonItem = UIBarButtonItem(
            title: "保存",
            style: .done,
            target: self,
            action: #selector(handleSave)
        )
        navigationItem.leftBarButtonItem = UIBarButtonItem(
            title: "取消",
            style: .plain,
            target: self,
            action: #selector(handleCancel)
        )

        nameField.translatesAutoresizingMaskIntoConstraints = false
        nameField.backgroundColor = .secondarySystemGroupedBackground
        nameField.layer.cornerRadius = 10
        nameField.clipsToBounds = true
        nameField.placeholder = "脚本名称"
        nameField.font = .systemFont(ofSize: 15)

        let namePadding = UIView(frame: CGRect(x: 0, y: 0, width: 14, height: 1))
        nameField.leftView = namePadding
        nameField.leftViewMode = .always

        matchField.translatesAutoresizingMaskIntoConstraints = false
        matchField.backgroundColor = .secondarySystemGroupedBackground
        matchField.layer.cornerRadius = 10
        matchField.clipsToBounds = true
        matchField.font = .systemFont(ofSize: 14)
        matchField.textColor = .label
        matchField.autocapitalizationType = .none
        matchField.autocorrectionType = .no
        matchField.spellCheckingType = .no
        matchField.smartQuotesType = .no
        matchField.smartDashesType = .no
        matchField.smartInsertDeleteType = .no
        matchField.textContainerInset = UIEdgeInsets(top: 8, left: 10, bottom: 8, right: 10)
        matchField.delegate = self

        matchPlaceholderLabel.translatesAutoresizingMaskIntoConstraints = false
        matchPlaceholderLabel.font = .systemFont(ofSize: 14)
        matchPlaceholderLabel.textColor = .placeholderText
        matchPlaceholderLabel.text = "匹配规则"
        matchPlaceholderLabel.isUserInteractionEnabled = false
        matchField.addSubview(matchPlaceholderLabel)

        textView.translatesAutoresizingMaskIntoConstraints = false
        textView.backgroundColor = .secondarySystemGroupedBackground
        textView.layer.cornerRadius = 12
        textView.clipsToBounds = true
        textView.font = .monospacedSystemFont(ofSize: 13, weight: .regular)
        textView.autocapitalizationType = .none
        textView.autocorrectionType = .no
        textView.spellCheckingType = .no
        textView.smartQuotesType = .no
        textView.smartDashesType = .no
        textView.smartInsertDeleteType = .no
        textView.textContainerInset = UIEdgeInsets(top: 12, left: 10, bottom: 12, right: 10)
        textView.delegate = self

        codeHeaderLabel.translatesAutoresizingMaskIntoConstraints = false
        codeHeaderLabel.font = .systemFont(ofSize: 12.5, weight: .medium)
        codeHeaderLabel.textColor = .secondaryLabel
        codeHeaderLabel.text = "脚本代码"

        overwriteClipboardButton.translatesAutoresizingMaskIntoConstraints = false
        configureOverwriteButton(isSuccessState: false)
        overwriteClipboardButton.addTarget(self, action: #selector(handleOverwriteFromClipboard), for: .touchUpInside)

        if let currentScript = script {
            nameField.text = currentScript.name
            textView.text = currentScript.code
            draftExcludedHosts = UserScriptStore.shared.effectiveExcludedHosts(for: currentScript)
            let parsed = UserScriptStore.shared.parseMetadata(from: currentScript.code)
            if parsed.hasExplicitMatchRules {
                matchField.text = Self.formattedMatchText(
                    basePattern: parsed.match,
                    hasExplicitCodeRules: true,
                    excludedHosts: draftExcludedHosts
                )
                isMatchAutoSyncedFromCode = true
            } else {
                matchField.text = Self.formattedMatchText(
                    basePattern: currentScript.matchPattern,
                    hasExplicitCodeRules: false,
                    excludedHosts: draftExcludedHosts
                )
                isMatchAutoSyncedFromCode = false
            }
        } else {
            let defaultCode = "(function() {\n    'use strict';\n})();"
            textView.text = defaultCode
            nameField.text = ""
            matchField.text = ""
            draftExcludedHosts = []
            isMatchAutoSyncedFromCode = false
        }
        updateMatchPlaceholderVisibility()
        updateCodeHeaderLabel()

        view.addSubview(nameField)
        view.addSubview(matchField)
        view.addSubview(codeHeaderLabel)
        view.addSubview(overwriteClipboardButton)
        view.addSubview(textView)

        NSLayoutConstraint.activate([
            nameField.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 12),
            nameField.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor, constant: 16),
            nameField.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor, constant: -16),
            nameField.heightAnchor.constraint(equalToConstant: 42),

            matchField.topAnchor.constraint(equalTo: nameField.bottomAnchor, constant: 10),
            matchField.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor, constant: 16),
            matchField.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor, constant: -16),
            matchField.heightAnchor.constraint(equalToConstant: 54),

            matchPlaceholderLabel.topAnchor.constraint(equalTo: matchField.frameLayoutGuide.topAnchor, constant: 8),
            matchPlaceholderLabel.leadingAnchor.constraint(equalTo: matchField.frameLayoutGuide.leadingAnchor, constant: 15),
            matchPlaceholderLabel.trailingAnchor.constraint(equalTo: matchField.frameLayoutGuide.trailingAnchor, constant: -15),

            overwriteClipboardButton.topAnchor.constraint(equalTo: matchField.bottomAnchor, constant: 10),
            overwriteClipboardButton.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor, constant: -16),
            overwriteClipboardButton.heightAnchor.constraint(equalToConstant: 30),

            codeHeaderLabel.centerYAnchor.constraint(equalTo: overwriteClipboardButton.centerYAnchor),
            codeHeaderLabel.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor, constant: 20),
            codeHeaderLabel.trailingAnchor.constraint(lessThanOrEqualTo: overwriteClipboardButton.leadingAnchor, constant: -10),

            textView.topAnchor.constraint(equalTo: overwriteClipboardButton.bottomAnchor, constant: 8),
            textView.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor, constant: 16),
            textView.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor, constant: -16),
            textView.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -12)
        ])
    }

    private func configureOverwriteButton(isSuccessState: Bool) {
        var config = UIButton.Configuration.filled()
        config.cornerStyle = .capsule
        config.contentInsets = NSDirectionalEdgeInsets(top: 5, leading: 11, bottom: 5, trailing: 11)
        config.imagePadding = 5
        if isSuccessState {
            config.title = "已覆盖"
            config.image = UIImage(
                systemName: "checkmark",
                withConfiguration: UIImage.SymbolConfiguration(pointSize: 11.5, weight: .semibold)
            )
            config.baseBackgroundColor = UIColor.systemGreen.withAlphaComponent(0.16)
            config.baseForegroundColor = .systemGreen
        } else {
            config.title = "从粘贴板覆盖"
            config.image = UIImage(
                systemName: "doc.on.clipboard",
                withConfiguration: UIImage.SymbolConfiguration(pointSize: 11.5, weight: .medium)
            )
            config.baseBackgroundColor = .tertiarySystemFill
            config.baseForegroundColor = .label
        }
        config.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { incoming in
            var outgoing = incoming
            outgoing.font = .systemFont(ofSize: 12.5, weight: .medium)
            return outgoing
        }
        overwriteClipboardButton.configuration = config
    }

    private func updateCodeHeaderLabel() {
        let code = textView.text ?? ""
        let trimmedCount = code.trimmingCharacters(in: .whitespacesAndNewlines).count
        if trimmedCount == 0 {
            codeHeaderLabel.text = "脚本代码"
            return
        }
        let byteCount = code.utf8.count
        if byteCount >= 1024 {
            let kb = Double(byteCount) / 1024.0
            codeHeaderLabel.text = String(format: "脚本代码 · %.1f KB", kb)
        } else {
            codeHeaderLabel.text = "脚本代码 · \(code.count) 字"
        }
    }

    @discardableResult
    func applyCodeFromClipboard(_ content: String) -> Bool {
        guard !content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return false
        }
        textView.resignFirstResponder()
        textView.text = content
        textView.selectedRange = NSRange(location: 0, length: 0)
        textView.setContentOffset(.zero, animated: false)
        textViewDidChange(textView)

        if (nameField.text?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true) {
            let parsed = UserScriptStore.shared.parseMetadata(from: content)
            if !parsed.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                nameField.text = parsed.name
            }
        }
        return true
    }

    @objc private func handleOverwriteFromClipboard() {
        guard let clipboard = UIPasteboard.general.string,
              applyCodeFromClipboard(clipboard) else {
            let alert = UIAlertController(
                title: "粘贴板为空",
                message: "请先复制新的脚本代码，再点击「从粘贴板覆盖」。",
                preferredStyle: .alert
            )
            alert.addAction(UIAlertAction(title: "好", style: .default))
            present(alert, animated: true)
            return
        }

        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        overwriteFeedbackWorkItem?.cancel()
        configureOverwriteButton(isSuccessState: true)

        let resetWorkItem = DispatchWorkItem { [weak self] in
            self?.configureOverwriteButton(isSuccessState: false)
        }
        overwriteFeedbackWorkItem = resetWorkItem
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5, execute: resetWorkItem)
    }

    private static func splitMatchTokens(_ raw: String) -> [String] {
        raw.components(separatedBy: CharacterSet(charactersIn: ",\n;"))
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    private static func formattedMatchText(
        basePattern: String,
        hasExplicitCodeRules: Bool,
        excludedHosts: [String]
    ) -> String {
        let excludedSet = Set(
            excludedHosts
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
                .filter { !$0.isEmpty }
        )
        var tokens: [String] = []
        for token in splitMatchTokens(basePattern) {
            if !hasExplicitCodeRules && token.hasPrefix("!") {
                let clean = String(token.dropFirst()).trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                if excludedSet.contains(clean) {
                    continue
                }
            }
            if !tokens.contains(where: { $0.lowercased() == token.lowercased() }) {
                tokens.append(token)
            }
        }

        if !hasExplicitCodeRules && tokens.isEmpty && !excludedHosts.isEmpty {
            tokens.append("*")
        }

        for host in excludedHosts {
            let clean = host.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard !clean.isEmpty else { continue }
            let token = "!\(clean)"
            if !tokens.contains(where: { $0.lowercased() == token }) {
                tokens.append(token)
            }
        }

        if !hasExplicitCodeRules && tokens == ["*"] {
            return ""
        }
        return tokens.joined(separator: ", ")
    }

    private func updateMatchPlaceholderVisibility() {
        matchPlaceholderLabel.isHidden = !(matchField.text ?? "").isEmpty
    }

    func textViewDidChange(_ textView: UITextView) {
        if textView === matchField {
            let parsed = UserScriptStore.shared.parseMetadata(from: self.textView.text ?? "")
            let tokens = Self.splitMatchTokens(matchField.text ?? "")
            let codeTokensLower = Set(
                Self.splitMatchTokens(parsed.hasExplicitMatchRules ? parsed.match : "")
                    .map { $0.lowercased() }
            )
            var updatedExcludes: [String] = []
            for token in tokens where token.hasPrefix("!") {
                if parsed.hasExplicitMatchRules && codeTokensLower.contains(token.lowercased()) {
                    continue
                }
                let clean = String(token.dropFirst()).trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                if !clean.isEmpty && !updatedExcludes.contains(clean) {
                    updatedExcludes.append(clean)
                }
            }
            draftExcludedHosts = updatedExcludes
            updateMatchPlaceholderVisibility()
            return
        }
        if textView === self.textView {
            let parsed = UserScriptStore.shared.parseMetadata(from: self.textView.text ?? "")
            if parsed.hasExplicitMatchRules {
                let updatedText = Self.formattedMatchText(
                    basePattern: parsed.match,
                    hasExplicitCodeRules: true,
                    excludedHosts: draftExcludedHosts
                )
                if matchField.text != updatedText {
                    matchField.text = updatedText
                }
                isMatchAutoSyncedFromCode = true
            } else if isMatchAutoSyncedFromCode {
                matchField.text = Self.formattedMatchText(
                    basePattern: "*",
                    hasExplicitCodeRules: false,
                    excludedHosts: draftExcludedHosts
                )
                isMatchAutoSyncedFromCode = false
            }
            updateMatchPlaceholderVisibility()
            updateCodeHeaderLabel()
        }
    }

    @objc func handleSave() {
        let codeText = textView.text ?? ""
        var nameText = nameField.text?.trimmingCharacters(in: .whitespaces) ?? ""
        let manualMatchText = matchField.text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

        let parsed = UserScriptStore.shared.parseMetadata(from: codeText)
        if nameText.isEmpty { nameText = parsed.name }

        let tokens = Self.splitMatchTokens(manualMatchText)
        let codeTokensLower = Set(
            Self.splitMatchTokens(parsed.hasExplicitMatchRules ? parsed.match : "")
                .map { $0.lowercased() }
        )

        var manualIncludes: [String] = []
        var finalExcludedHosts: [String] = []

        for token in tokens {
            if token.hasPrefix("!") {
                if parsed.hasExplicitMatchRules && codeTokensLower.contains(token.lowercased()) {
                    continue
                }
                let cleanHost = String(token.dropFirst()).trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                if !cleanHost.isEmpty && !finalExcludedHosts.contains(cleanHost) {
                    finalExcludedHosts.append(cleanHost)
                }
            } else {
                if !manualIncludes.contains(token) {
                    manualIncludes.append(token)
                }
            }
        }

        let finalMatchText: String
        if parsed.hasExplicitMatchRules {
            finalMatchText = parsed.match
        } else if !manualIncludes.isEmpty {
            finalMatchText = manualIncludes.joined(separator: ", ")
        } else {
            finalMatchText = "*"
        }

        let item = UserScript(
            id: script?.id ?? UUID().uuidString,
            name: nameText,
            matchPattern: finalMatchText,
            code: codeText,
            isEnabled: script?.isEnabled ?? true,
            runAt: parsed.runAt,
            version: parsed.version ?? script?.version,
            namespace: parsed.namespace ?? script?.namespace,
            updateURL: parsed.updateURL ?? script?.updateURL,
            downloadURL: parsed.downloadURL ?? script?.downloadURL,
            excludedHosts: finalExcludedHosts
        )

        onSave?(item)
        dismiss(animated: true)
    }

    @objc private func handleCancel() {
        dismiss(animated: true)
    }
}
