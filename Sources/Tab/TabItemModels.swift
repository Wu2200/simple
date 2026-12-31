import UIKit
import WebKit

protocol TabItemDelegate: AnyObject {
    func tabDidUpdate(_ tab: TabItem)
    func tabDidFail(_ tab: TabItem, error: Error)
    func tabDidRedirect(_ tab: TabItem, to url: URL)
    func tabRequestNewTab(url: URL, inBackground: Bool)
    func tabRequestCreatePopupTab(_ tab: TabItem, configuration: WKWebViewConfiguration, navigationAction: WKNavigationAction) -> WKWebView?
    func tabRequestCloseTab(_ tab: TabItem)
    func tabProcessTerminated(_ tab: TabItem)
    func tabDidReplaceWebView(_ tab: TabItem, oldWebView: WKWebView)
    func tabRequestGoBack(_ tab: TabItem)
    func tabRequestShowToast(_ message: String)
    func tabRequestCustomContextMenu(title: String, url: URL?, imageURLString: String?)
    func tabRequestAlert(_ tab: TabItem, message: String, completionHandler: @escaping () -> Void)
    func tabRequestConfirm(_ tab: TabItem, message: String, completionHandler: @escaping (Bool) -> Void)
    func tabRequestPrompt(_ tab: TabItem, prompt: String, defaultText: String?, completionHandler: @escaping (String?) -> Void)
    func tabRequestOpenCustomPlayer(_ tab: TabItem, item: CustomPlayerMediaItem, candidates: [CustomPlayerMediaItem])
}

final class WeakScriptMessageHandler: NSObject, WKScriptMessageHandler {
    weak var target: WKScriptMessageHandler?

    init(target: WKScriptMessageHandler) {
        self.target = target
        super.init()
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        target?.userContentController(userContentController, didReceive: message)
    }
}
