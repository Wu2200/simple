import UIKit
import WebKit

extension BrowserViewController {
    func presentFindInPage() {
        guard !tabs.isEmpty, tabs.indices.contains(activeTabIndex) else { return }
        guard homeView.alpha < 0.5, !activeTab.isDisplayingFailurePage else {
            showToastNotice("请先打开网页")
            return
        }
        if addressField.isFirstResponder {
            addressField.resignFirstResponder()
        }

        if #available(iOS 16.0, *) {
            let webView = activeTab.webView
            webView.isFindInteractionEnabled = true
            if let findInteraction = webView.findInteraction {
                findInteraction.presentFindNavigator(showingReplace: false)
                return
            }
        }

        presentLegacyFindInPagePrompt(initialQuery: nil)
    }

    private func presentLegacyFindInPagePrompt(initialQuery: String?) {
        let alert = UIAlertController(title: "页内查找", message: nil, preferredStyle: .alert)
        alert.addTextField { tf in
            tf.placeholder = "输入要查找的文字"
            tf.text = initialQuery
            tf.clearButtonMode = .whileEditing
            tf.returnKeyType = .search
        }
        alert.addAction(UIAlertAction(title: "上一个", style: .default) { [weak self] _ in
            let query = alert.textFields?.first?.text ?? ""
            self?.runLegacyFindInPage(query: query, forward: false)
        })
        alert.addAction(UIAlertAction(title: "下一个", style: .default) { [weak self] _ in
            let query = alert.textFields?.first?.text ?? ""
            self?.runLegacyFindInPage(query: query, forward: true)
        })
        alert.addAction(UIAlertAction(title: "取消", style: .cancel))
        present(alert, animated: true)
    }

    private func runLegacyFindInPage(query rawQuery: String, forward: Bool) {
        let query = rawQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return }
        guard let data = try? JSONSerialization.data(withJSONObject: [query], options: []),
              let jsonArray = String(data: data, encoding: .utf8) else {
            return
        }
        let dir = forward ? "false" : "true"
        let js = "(function(){var q=(\(jsonArray))[0];return !!window.find(q,false,\(dir),true,false,false,false);})();"
        activeTab.webView.evaluateJavaScript(js) { [weak self] result, _ in
            let found = (result as? Bool) ?? false
            if !found {
                self?.showToastNotice("未找到“\(query)”")
            }
        }
    }
}
