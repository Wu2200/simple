import UIKit
import WebKit

extension TabItem {
    func saveImageToPhotos(from imageString: String) {
        let raw = imageString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else {
            delegate?.tabRequestShowToast("获取图片失败")
            return
        }

        if raw.contains("image/svg+xml") {
            convertSvgToImage(urlString: raw) { [weak self] img in
                if let img = img {
                    self?.writeImageToAlbum(img)
                } else {
                    self?.delegate?.tabRequestShowToast("保存图片失败")
                }
            }
            return
        }

        if raw.hasPrefix("data:") {
            guard let commaIndex = raw.firstIndex(of: ",") else {
                delegate?.tabRequestShowToast("图片格式无效")
                return
            }
            let meta = String(raw[..<commaIndex])
            let payload = String(raw[raw.index(after: commaIndex)...])

            if meta.contains("base64") {
                guard let data = Data(base64Encoded: payload, options: [.ignoreUnknownCharacters]),
                      let image = UIImage(data: data) else {
                    delegate?.tabRequestShowToast("图片解析失败")
                    return
                }
                writeImageToAlbum(image)
            } else {
                guard let decodedString = payload.removingPercentEncoding,
                      let _ = decodedString.data(using: .utf8) else {
                    delegate?.tabRequestShowToast("图片解析失败")
                    return
                }
                if meta.contains("image/svg+xml") {
                    convertSvgToImage(urlString: raw) { [weak self] img in
                        if let img = img {
                            self?.writeImageToAlbum(img)
                        } else {
                            self?.delegate?.tabRequestShowToast("保存图片失败")
                        }
                    }
                    return
                }
                guard let data = Data(base64Encoded: payload, options: [.ignoreUnknownCharacters]),
                      let image = UIImage(data: data) else {
                    delegate?.tabRequestShowToast("图片解析失败")
                    return
                }
                writeImageToAlbum(image)
            }
            return
        }

        if raw.hasPrefix("blob:") {
            let escapedBlob = raw.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
            let js = """
            (function() {
                return new Promise(function(resolve) {
                    fetch("\(escapedBlob)")
                        .then(function(r) { return r.blob(); })
                        .then(function(b) {
                            var reader = new FileReader();
                            reader.onloadend = function() { resolve({ success: true, data: reader.result }); };
                            reader.onerror = function() { resolve({ success: false, error: '读取Blob失败' }); };
                            reader.readAsDataURL(b);
                        })
                        .catch(function(e) { resolve({ success: false, error: e.toString() }); });
                });
            })();
            """
            webView.evaluateJavaScript(js) { [weak self] result, _ in
                guard let self = self else { return }
                if let dict = result as? [String: Any],
                   let success = dict["success"] as? Bool, success,
                   let dataUrl = dict["data"] as? String {
                    self.saveImageToPhotos(from: dataUrl)
                    return
                }
                self.delegate?.tabRequestShowToast("读取Blob图片失败")
            }
            return
        }

        guard let url = URL(string: raw) else {
            delegate?.tabRequestShowToast("无效图片链接")
            return
        }

        var request = URLRequest(url: url, cachePolicy: .returnCacheDataElseLoad, timeoutInterval: 12.0)
        request.setValue(webView.customUserAgent ?? UserAgentStore.shared.getSelectedUA(), forHTTPHeaderField: "User-Agent")
        if let currentURL = webView.url?.absoluteString {
            request.setValue(currentURL, forHTTPHeaderField: "Referer")
        }

        URLSession.shared.dataTask(with: request) { [weak self] data, response, error in
            if let httpResponse = response as? HTTPURLResponse, httpResponse.statusCode == 403 {
                var retryReq = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 12.0)
                let allHeaders = (self?.webView.customUserAgent).map { ["User-Agent": $0] } ?? [:]
                for (k, v) in allHeaders {
                    retryReq.setValue(v, forHTTPHeaderField: k)
                }
                URLSession.shared.dataTask(with: retryReq) { [weak self] retryData, retryResp, retryErr in
                    self?.handleDownloadedImageData(data: retryData, response: retryResp, error: retryErr, originalURLString: raw)
                }.resume()
                return
            }
            self?.handleDownloadedImageData(data: data, response: response, error: error, originalURLString: raw)
        }.resume()
    }

    private func convertSvgToImage(urlString: String, completion: @escaping (UIImage?) -> Void) {
        let escaped = urlString.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
        let js = """
        (function() {
            return new Promise(function(resolve) {
                var img = new Image();
                img.crossOrigin = 'anonymous';
                img.onload = function() {
                    var c = document.createElement('canvas');
                    c.width = img.naturalWidth || 300;
                    c.height = img.naturalHeight || 300;
                    var ctx = c.getContext('2d');
                    ctx.drawImage(img, 0, 0);
                    resolve(c.toDataURL('image/png'));
                };
                img.onerror = function() { resolve(null); };
                img.src = "\(escaped)";
            });
        })();
        """
        webView.evaluateJavaScript(js) { result, _ in
            if let dataUrl = result as? String, let comma = dataUrl.firstIndex(of: ",") {
                let base64 = String(dataUrl[dataUrl.index(after: comma)...])
                if let data = Data(base64Encoded: base64, options: .ignoreUnknownCharacters),
                   let image = UIImage(data: data) {
                    completion(image)
                    return
                }
            }
            completion(nil)
        }
    }

    private func handleDownloadedImageData(data: Data?, response: URLResponse?, error: Error?, originalURLString: String) {
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            if let data = data, let image = UIImage(data: data), (response as? HTTPURLResponse).map({ (200...299).contains($0.statusCode) }) ?? true {
                self.writeImageToAlbum(image)
                return
            }

            let escaped = originalURLString.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
            let fallbackJS = """
            (function() {
                var targetSrc = "\(escaped)";
                var imgs = document.querySelectorAll('img');
                for (var i = 0; i < imgs.length; i++) {
                    if (imgs[i].currentSrc === targetSrc || imgs[i].src === targetSrc) {
                        try {
                            var c = document.createElement('canvas');
                            c.width = imgs[i].naturalWidth || imgs[i].width;
                            c.height = imgs[i].naturalHeight || imgs[i].height;
                            var ctx = c.getContext('2d');
                            ctx.drawImage(imgs[i], 0, 0);
                            return c.toDataURL('image/png');
                        } catch(e) {}
                    }
                }
                return null;
            })();
            """
            self.webView.evaluateJavaScript(fallbackJS) { [weak self] result, _ in
                if let dataUrl = result as? String, dataUrl.hasPrefix("data:image/") {
                    self?.saveImageToPhotos(from: dataUrl)
                    return
                }
                self?.delegate?.tabRequestShowToast("下载图片失败")
            }
        }
    }

    private func writeImageToAlbum(_ image: UIImage) {
        UIImageWriteToSavedPhotosAlbum(image, self, #selector(image(_:didFinishSavingWithError:contextInfo:)), nil)
    }

    @objc private func image(_ image: UIImage, didFinishSavingWithError error: Error?, contextInfo: UnsafeRawPointer) {
        DispatchQueue.main.async { [weak self] in
            if error != nil {
                self?.delegate?.tabRequestShowToast("保存图片失败")
            } else {
                self?.delegate?.tabRequestShowToast("已保存图片到相册")
            }
        }
    }
}
