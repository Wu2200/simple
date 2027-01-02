import UIKit

extension BrowserViewController {
    func configureAddressLongPressMenu() {
        let longPress = UILongPressGestureRecognizer(target: self, action: #selector(handleAddressLongPress(_:)))
        longPress.minimumPressDuration = 0.42
        addressContentView.addGestureRecognizer(longPress)
    }

    @objc func handleAddressLongPress(_ gesture: UILongPressGestureRecognizer) {
        guard gesture.state == .began, !isAddressExpanded else { return }
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()

        dismissKeyboard()
        dismissCalloutMenu()
        isShowingLongPressMenu = true

        let targetRect = addressContentView.convert(addressContentView.bounds, to: view)
        let menuWidth: CGFloat = 272
        let menuHeight: CGFloat = 51

        let isAbove = targetRect.minY > 120
        let arrowDir: CalloutBubbleBackgroundView.ArrowDirection = isAbove ? .down : .up
        let menuY: CGFloat = isAbove ? (targetRect.minY - menuHeight - 6) : (targetRect.maxY + 6)
        let minX: CGFloat = 16
        let maxX: CGFloat = view.bounds.width - menuWidth - 16
        let menuX: CGFloat = min(max(minX, targetRect.midX - menuWidth / 2), maxX)
        let arrowOffset = targetRect.midX - menuX

        let overlay = UIView(frame: view.bounds)
        overlay.backgroundColor = .clear

        let tapDismiss = UITapGestureRecognizer(target: self, action: #selector(dismissCalloutMenu))
        overlay.addGestureRecognizer(tapDismiss)

        let menuView = AddressCalloutMenuView(arrowDirection: arrowDir, arrowOffset: arrowOffset)
        menuView.frame = CGRect(x: menuX, y: menuY, width: menuWidth, height: menuHeight)

        menuView.onCopy = { [weak self] in
            self?.dismissCalloutMenuAnimated(menuView, overlay: overlay) {
                self?.handleCalloutCopy()
            }
        }

        menuView.onPaste = { [weak self] in
            self?.dismissCalloutMenuAnimated(menuView, overlay: overlay) {
                self?.handleCalloutPaste()
            }
        }

        menuView.onEdit = { [weak self] in
            self?.dismissCalloutMenuAnimated(menuView, overlay: overlay) {
                self?.handleCalloutEdit()
            }
        }

        menuView.onPasteAndGo = { [weak self] in
            self?.dismissCalloutMenuAnimated(menuView, overlay: overlay) {
                self?.handleCalloutPasteAndGo()
            }
        }

        overlay.addSubview(menuView)
        view.addSubview(overlay)
        activeCalloutOverlay = overlay

        menuView.alpha = 0
        menuView.transform = CGAffineTransform(scaleX: 0.85, y: 0.85)

        UIView.animate(withDuration: 0.18, delay: 0, options: .curveEaseOut) {
            menuView.alpha = 1
            menuView.transform = .identity
        }
    }

    @objc func dismissCalloutMenu() {
        guard let overlay = activeCalloutOverlay else {
            isShowingLongPressMenu = false
            return
        }
        if let menu = overlay.subviews.first(where: { $0 is AddressCalloutMenuView }) {
            dismissCalloutMenuAnimated(menu, overlay: overlay, completion: nil)
        } else {
            overlay.removeFromSuperview()
            activeCalloutOverlay = nil
            isShowingLongPressMenu = false
        }
    }

    func dismissCalloutMenuAnimated(_ menu: UIView, overlay: UIView, completion: (() -> Void)?) {
        UIView.animate(withDuration: 0.14, animations: {
            menu.alpha = 0
            menu.transform = CGAffineTransform(scaleX: 0.88, y: 0.88)
        }) { [weak self] _ in
            overlay.removeFromSuperview()
            self?.activeCalloutOverlay = nil
            self?.isShowingLongPressMenu = false
            completion?()
        }
    }

    func handleCalloutCopy() {
        let currentText: String
        if let text = addressField.text, !text.isEmpty {
            currentText = text
        } else if let url = activeTab.url {
            currentText = formattedAddress(for: url)
        } else {
            currentText = ""
        }
        if !currentText.isEmpty {
            UIPasteboard.general.string = currentText
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
        }
    }

    func handleCalloutPaste() {
        if let paste = UIPasteboard.general.string, !paste.isEmpty {
            addressField.text = paste
            addressField.becomeFirstResponder()
            updateAddressEditingAppearance()
            updateAddressSuggestions(for: paste)
        }
    }

    func handleCalloutEdit() {
        if let url = activeTab.url {
            addressField.text = formattedAddress(for: url)
        }
        addressField.becomeFirstResponder()
        addressField.selectAll(nil)
        updateAddressEditingAppearance()
    }

    func handleCalloutPasteAndGo() {
        guard let paste = UIPasteboard.general.string,
              let url = destinationURL(from: paste) else {
            return
        }
        load(url: url)
    }

    func textFieldDidBeginEditing(_ textField: UITextField) {
        if textField == addressField {
            if let url = activeTab.url {
                textField.text = formattedAddress(for: url)
            }

            navigationStack.isHidden = true
            updateAddressEditingAppearance()

            editingDimmingView.isHidden = false
            UIView.animate(withDuration: 0.2) {
                self.editingDimmingView.alpha = 1
            }

            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak textField] in
                guard textField?.isFirstResponder == true else { return }
                textField?.selectAll(nil)
            }
        } else if textField == homeSearchField {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak textField] in
                guard textField?.isFirstResponder == true else { return }
                textField?.selectAll(nil)
            }
        }
    }

    func textFieldDidEndEditing(_ textField: UITextField) {
        if textField == addressField {
            if isTransitioningAddressExpansion {
                return
            }
            hideAddressSuggestions()
            if let url = activeTab.url {
                textField.text = formattedAddress(for: url)
            } else if textField.text?.isEmpty == true {
                textField.text = ""
            }

            navigationStack.isHidden = false
            updateAddressEditingAppearance()

            bottomPanelBottomConstraint?.constant = 0
            UIView.animate(withDuration: 0.2, animations: {
                self.view.layoutIfNeeded()
                self.editingDimmingView.alpha = 0
            }) { _ in
                self.editingDimmingView.isHidden = true
            }
        }
    }

    func textViewDidBeginEditing(_ textView: UITextView) {
        guard textView == expandedAddressTextView else { return }
        hideAddressSuggestions(animated: false)
        navigationStack.isHidden = true
        updateAddressEditingAppearance()
        editingDimmingView.isHidden = false
        UIView.animate(withDuration: 0.2) {
            self.editingDimmingView.alpha = 1
        }
    }

    func textViewDidChange(_ textView: UITextView) {
        guard textView == expandedAddressTextView else { return }
        updateExpandedAddressHeight(animated: true)
        updateAddressEditingAppearance()
    }

    func textViewDidEndEditing(_ textView: UITextView) {
        guard textView == expandedAddressTextView else { return }
        if isTransitioningAddressExpansion {
            return
        }
        collapseExpandedAddress(animated: true, restoreURL: !isSubmittingExpandedAddress, resignFocus: false)
    }

    func textView(_ textView: UITextView, shouldChangeTextIn range: NSRange, replacementText text: String) -> Bool {
        guard textView == expandedAddressTextView else { return true }
        if text == "\n" {
            let rawText = textView.text ?? ""
            isSubmittingExpandedAddress = true
            collapseExpandedAddress(animated: true, restoreURL: false, resignFocus: true)
            isSubmittingExpandedAddress = false
            if let url = destinationURL(from: rawText) {
                load(url: url)
            }
            return false
        }
        if text.contains("\n") || text.contains("\r") {
            let sanitized = text
                .replacingOccurrences(of: "\r", with: "")
                .replacingOccurrences(of: "\n", with: "")
            if let current = textView.text, let swiftRange = Range(range, in: current) {
                textView.text = current.replacingCharacters(in: swiftRange, with: sanitized)
                let newCursor = range.location + sanitized.utf16.count
                textView.selectedRange = NSRange(location: newCursor, length: 0)
                textViewDidChange(textView)
            }
            return false
        }
        return true
    }

    func textFieldShouldReturn(_ textField: UITextField) -> Bool {
        guard let text = textField.text, let url = destinationURL(from: text) else {
            return true
        }

        hideAddressSuggestions(animated: false)
        textField.resignFirstResponder()
        load(url: url)

        return true
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        if gestureRecognizer == fullscreenExitGesture {
            return isFullscreen
        }
        if gestureRecognizer == keyboardDismissTapGesture {
            if PerformanceDebugManager.shared.isTouchInDebugUI(touch) {
                return false
            }
            if let videoVC = activeVideoPlayerVC, touch.view?.isDescendant(of: videoVC.view) == true {
                return false
            }
            if touch.view?.isDescendant(of: miniAudioBar) == true {
                return false
            }
            guard addressField.isFirstResponder || expandedAddressTextView.isFirstResponder || homeSearchField.isFirstResponder else {
                return false
            }
            if touch.view?.isDescendant(of: bottomPanel) == true ||
               touch.view?.isDescendant(of: addressSuggestionsView) == true ||
               touch.view?.isDescendant(of: homeSearchContainer) == true ||
               touch.view?.isDescendant(of: webContainer) == true {
                return false
            }
            return true
        }
        return true
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer) -> Bool {
        if gestureRecognizer == fullscreenExitGesture {
            return true
        }
        if gestureRecognizer == keyboardDismissTapGesture {
            return true
        }
        return false
    }

    @objc func addressFieldDidChange() {
        updateAddressEditingAppearance()
        updateAddressSuggestions(for: addressField.text)
    }

    func updateAddressSuggestions(for rawText: String?) {
        let query = rawText?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard addressField.isFirstResponder, !query.isEmpty else {
            hideAddressSuggestions()
            return
        }
        let matches = AddressSuggestionMatcher.match(
            query: query,
            bookmarks: BookmarkStore.shared.loadAllNodes(),
            history: BrowserHistoryStore.shared.loadHistory(),
            limit: 8
        )
        addressSuggestionsView.update(items: matches, query: query)
    }

    func hideAddressSuggestions(animated: Bool = true) {
        addressSuggestionsView.hide(animated: animated)
    }

    @objc func clearAddressInput() {
        if isAddressExpanded {
            expandedAddressTextView.text = ""
            expandedAddressTextView.becomeFirstResponder()
            updateExpandedAddressHeight(animated: true)
            updateAddressEditingAppearance()
            hideAddressSuggestions()
            return
        }
        addressField.text = ""
        addressField.becomeFirstResponder()
        updateAddressEditingAppearance()
        hideAddressSuggestions()
    }

    @objc func dismissKeyboard() {
        view.endEditing(true)
    }

    @objc func keyboardWillChangeFrame(_ notification: Notification) {
        if isShowingLongPressMenu {
            return
        }

        guard !isFullscreen,
              let userInfo = notification.userInfo,
              let keyboardFrame = userInfo[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect,
              let duration = userInfo[UIResponder.keyboardAnimationDurationUserInfoKey] as? TimeInterval else {
            return
        }

        let frameInView = view.convert(keyboardFrame, from: nil)
        let overlap = max(0, view.bounds.maxY - frameInView.minY)
        let curve = userInfo[UIResponder.keyboardAnimationCurveUserInfoKey] as? UInt ?? 7
        let options = UIView.AnimationOptions(rawValue: curve << 16)

        if (addressField.isFirstResponder || expandedAddressTextView.isFirstResponder) && overlap > 0 {
            bottomPanelBottomConstraint?.constant = -overlap
            UIView.animate(withDuration: duration, delay: 0, options: options) {
                self.view.layoutIfNeeded()
            }
        } else if homeSearchField.isFirstResponder {
            if bottomPanelBottomConstraint?.constant != 0 {
                bottomPanelBottomConstraint?.constant = 0
            }
            let insets = UIEdgeInsets(top: 0, left: 0, bottom: overlap, right: 0)
            homeScrollView.contentInset = insets
            homeScrollView.scrollIndicatorInsets = insets
            let searchFrame = homeSearchContainer.convert(homeSearchContainer.bounds, to: homeScrollView)
            homeScrollView.scrollRectToVisible(searchFrame.insetBy(dx: 0, dy: -20), animated: true)
        } else {
            if bottomPanelBottomConstraint?.constant != 0 {
                bottomPanelBottomConstraint?.constant = 0
                UIView.animate(withDuration: duration, delay: 0, options: options) {
                    self.view.layoutIfNeeded()
                }
            }
        }
    }

    @objc func keyboardWillHide(_ notification: Notification) {
        homeScrollView.contentInset = .zero
        homeScrollView.scrollIndicatorInsets = .zero

        guard let userInfo = notification.userInfo,
              let duration = userInfo[UIResponder.keyboardAnimationDurationUserInfoKey] as? TimeInterval else {
            bottomPanelBottomConstraint?.constant = 0
            view.layoutIfNeeded()
            return
        }

        let curve = userInfo[UIResponder.keyboardAnimationCurveUserInfoKey] as? UInt ?? 7
        let options = UIView.AnimationOptions(rawValue: curve << 16)

        bottomPanelBottomConstraint?.constant = 0

        UIView.animate(withDuration: duration, delay: 0, options: options) {
            self.view.layoutIfNeeded()
        }
    }
}
