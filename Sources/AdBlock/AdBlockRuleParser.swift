import Foundation

extension AdBlockManager {
    func isValidWebKitPattern(_ pattern: String) -> Bool {
        guard !pattern.isEmpty,
              pattern.count < 1024,
              pattern.unicodeScalars.allSatisfy({ $0.value >= 0x20 && $0.value <= 0x7E }),
              !pattern.contains("(?"),
              !pattern.contains("[:") else {
            return false
        }

        let key = pattern as NSString
        if let cached = patternValidationCache.object(forKey: key) {
            return cached.boolValue
        }

        let disallowedEscapes: Set<Character> = [
            "d", "D", "w", "W", "s", "S", "b", "B", "p", "P", "k", "x", "u",
            "0", "1", "2", "3", "4", "5", "6", "7", "8", "9"
        ]

        let chars = Array(pattern)
        var openParens = 0
        var inCharClass = false
        var charClassLength = 0
        var escaped = false
        var previousUnescaped: Character?

        for (index, ch) in chars.enumerated() {
            if escaped {
                if disallowedEscapes.contains(ch) {
                    patternValidationCache.setObject(NSNumber(value: false), forKey: key)
                    return false
                }
                escaped = false
                if inCharClass {
                    charClassLength += 1
                }
                previousUnescaped = nil
                continue
            }

            if ch == "\\" {
                escaped = true
                continue
            }

            if inCharClass {
                if ch == "]" {
                    if charClassLength == 0 {
                        patternValidationCache.setObject(NSNumber(value: false), forKey: key)
                        return false
                    }
                    inCharClass = false
                    previousUnescaped = "]"
                } else {
                    charClassLength += 1
                }
                continue
            }

            if ch == "[" {
                inCharClass = true
                charClassLength = 0
                previousUnescaped = "["
                continue
            }

            if ch == "]" || ch == "{" || ch == "}" {
                patternValidationCache.setObject(NSNumber(value: false), forKey: key)
                return false
            }

            if ch == "(" {
                openParens += 1
                previousUnescaped = "("
                continue
            }

            if ch == ")" {
                openParens -= 1
                if openParens < 0 || previousUnescaped == "(" || previousUnescaped == "|" {
                    patternValidationCache.setObject(NSNumber(value: false), forKey: key)
                    return false
                }
                previousUnescaped = ")"
                continue
            }

            if ch == "^" && index != 0 {
                patternValidationCache.setObject(NSNumber(value: false), forKey: key)
                return false
            }

            if ch == "$" && index != chars.count - 1 {
                patternValidationCache.setObject(NSNumber(value: false), forKey: key)
                return false
            }

            if ch == "|" {
                if index == 0 || index == chars.count - 1 || previousUnescaped == "(" || previousUnescaped == "|" {
                    patternValidationCache.setObject(NSNumber(value: false), forKey: key)
                    return false
                }
                previousUnescaped = "|"
                continue
            }

            if ch == "*" || ch == "+" || ch == "?" {
                if index == 0 || previousUnescaped == "(" || previousUnescaped == "|" || previousUnescaped == "^" {
                    patternValidationCache.setObject(NSNumber(value: false), forKey: key)
                    return false
                }
                if previousUnescaped == "*" || previousUnescaped == "+" || previousUnescaped == "?" {
                    patternValidationCache.setObject(NSNumber(value: false), forKey: key)
                    return false
                }
                previousUnescaped = ch
                continue
            }

            previousUnescaped = ch
        }

        if escaped || inCharClass || openParens != 0 {
            patternValidationCache.setObject(NSNumber(value: false), forKey: key)
            return false
        }

        let isValid = (try? NSRegularExpression(pattern: pattern)) != nil
        patternValidationCache.setObject(NSNumber(value: isValid), forKey: key)
        return isValid
    }

    private func isOverbroadExceptionPattern(rawPattern: String, filter: String) -> Bool {
        let trimmedRaw = rawPattern.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let strippedRaw = trimmedRaw
            .replacingOccurrences(of: "|", with: "")
            .replacingOccurrences(of: "*", with: "")
            .replacingOccurrences(of: "^", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)

        if strippedRaw.isEmpty || strippedRaw == "http://" || strippedRaw == "https://" || strippedRaw == "http:" || strippedRaw == "https:" || strippedRaw == "://" || strippedRaw == "http" || strippedRaw == "https" {
            return true
        }

        let trivialFilters: Set<String> = [
            ".*", "^.*", ".*$", "^.*$", ".+", "^.+", ".+$", "^.+$",
            "^[a-z]+://([^/:]+\\.)?.*",
            "^[a-z]+://([^/:]+\\.)?.*[^a-zA-Z0-9_.-]"
        ]
        return trivialFilters.contains(filter)
    }

    private func splitNetworkRuleAndOptions(_ line: String) -> (pattern: String, options: [String]) {
        if line.hasPrefix("/") {
            var searchStart = line.index(after: line.startIndex)
            var lastSlashIndex: String.Index?
            var escaped = false

            while searchStart < line.endIndex {
                let ch = line[searchStart]
                if escaped {
                    escaped = false
                } else if ch == "\\" {
                    escaped = true
                } else if ch == "/" {
                    lastSlashIndex = searchStart
                }
                searchStart = line.index(after: searchStart)
            }

            if let slashIdx = lastSlashIndex {
                let afterSlash = line.index(after: slashIdx)
                if afterSlash < line.endIndex {
                    let remainder = String(line[afterSlash...])
                    if remainder.hasPrefix("$") {
                        let pattern = String(line[...slashIdx]).trimmingCharacters(in: .whitespacesAndNewlines)
                        let optionText = String(remainder.dropFirst())
                        let opts = optionText.isEmpty ? [] : optionText.split(separator: ",").map(String.init)
                        return (pattern, opts)
                    }
                }
                return (line.trimmingCharacters(in: .whitespacesAndNewlines), [])
            }
        }

        if let dollarIndex = line.lastIndex(of: "$") {
            let pattern = String(line[..<dollarIndex]).trimmingCharacters(in: .whitespacesAndNewlines)
            let optionText = String(line[line.index(after: dollarIndex)...])
            let opts = optionText.isEmpty ? [] : optionText.split(separator: ",").map(String.init)
            return (pattern, opts)
        }

        return (line.trimmingCharacters(in: .whitespacesAndNewlines), [])
    }

    func parseRule(_ rawLine: String) -> AdBlockParsedLine {
        var line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)

        let emptyIgnored = AdBlockParsedLine(
            networkRule: nil,
            isException: false,
            cosmeticRules: [],
            cosmeticExceptions: [],
            isUnsupported: false
        )
        let unsupportedResult = AdBlockParsedLine(
            networkRule: nil,
            isException: false,
            cosmeticRules: [],
            cosmeticExceptions: [],
            isUnsupported: true
        )

        guard !line.isEmpty,
              !line.hasPrefix("!"),
              !line.hasPrefix("！"),
              !line.hasPrefix("[") else {
            return emptyIgnored
        }

        if line.contains("##+js") ||
           line.contains("#%#") ||
           line.contains("#@%#") ||
           line.contains("#$#") ||
           line.contains("#@$#") ||
           line.contains("#$?#") ||
           line.contains("#@$?#") ||
           line.contains("##^") ||
           line.contains("#@#^") ||
           line.contains("#@?#") {
            return unsupportedResult
        }

        if line.contains("#@#") {
            guard let range = line.range(of: "#@#") else {
                return unsupportedResult
            }
            let domainsText = String(line[..<range.lowerBound])
            let selectorsText = String(line[range.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
            let parsedDomains = normalizedDomains(from: domainsText)
            let selectors = splitSelectorList(selectorsText)
            let exceptions = selectors.compactMap { sel -> AdBlockCosmeticException? in
                guard let valid = parseCosmeticRule(selector: sel, domains: parsedDomains.include) else { return nil }
                return AdBlockCosmeticException(domains: valid.domains, selector: valid.selector)
            }
            return AdBlockParsedLine(
                networkRule: nil,
                isException: false,
                cosmeticRules: [],
                cosmeticExceptions: exceptions,
                isUnsupported: exceptions.count != selectors.count || exceptions.isEmpty
            )
        }

        let cosmeticSeparator: String?
        if line.contains("##") {
            cosmeticSeparator = "##"
        } else if line.contains("#?#") {
            cosmeticSeparator = "#?#"
        } else {
            cosmeticSeparator = nil
        }

        if let sep = cosmeticSeparator, let range = line.range(of: sep) {
            let domainsText = String(line[..<range.lowerBound])
            let selectorsText = String(line[range.upperBound...])
                .trimmingCharacters(in: .whitespacesAndNewlines)

            let parsedDomains = normalizedDomains(from: domainsText)
            let selectors = splitSelectorList(selectorsText)

            let cosmeticRules = selectors.compactMap { selector in
                parseCosmeticRule(selector: selector, domains: parsedDomains.include, excludedDomains: parsedDomains.exclude)
            }

            return AdBlockParsedLine(
                networkRule: nil,
                isException: false,
                cosmeticRules: cosmeticRules,
                cosmeticExceptions: [],
                isUnsupported: cosmeticRules.count != selectors.count || cosmeticRules.isEmpty
            )
        }

        let isException = line.hasPrefix("@@")

        if isException {
            line = String(line.dropFirst(2))
        }

        let splitResult = splitNetworkRuleAndOptions(line)
        let rawPattern = splitResult.pattern
        let options = splitResult.options

        guard !rawPattern.isEmpty else {
            return unsupportedResult
        }

        var includeDomains: [String] = []
        var excludeDomains: [String] = []
        var includedResourceTypes = Set<String>()
        var excludedResourceTypes = Set<String>()
        var loadTypes = Set<String>()
        var isCaseSensitive = false

        let allResourceTypes: Set<String> = ["document", "image", "style-sheet", "script", "font", "raw", "media", "popup"]

        func mappedResourceType(_ token: String) -> String? {
            switch token {
            case "script":
                return "script"
            case "image":
                return "image"
            case "stylesheet", "css":
                return "style-sheet"
            case "font":
                return "font"
            case "media":
                return "media"
            case "xmlhttprequest", "xhr", "fetch", "ping", "websocket", "other", "object":
                return "raw"
            case "subdocument", "frame", "document", "doc":
                return "document"
            case "popup":
                return "popup"
            default:
                return nil
            }
        }

        for rawOption in options {
            let option = rawOption.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard !option.isEmpty else { continue }

            if option.hasPrefix("domain=") || option.hasPrefix("from=") {
                let prefixLen = option.hasPrefix("domain=") ? 7 : 5
                let domainStr = String(option.dropFirst(prefixLen))
                if domainStr.contains("/") || domainStr.contains("*") {
                    return unsupportedResult
                }
                let parsed = normalizedWebKitDomains(from: domainStr, separator: "|")
                if parsed.hasInvalidExclude || (parsed.include.isEmpty && parsed.exclude.isEmpty) {
                    return unsupportedResult
                }
                includeDomains.append(contentsOf: parsed.include)
                excludeDomains.append(contentsOf: parsed.exclude)
            } else if option == "third-party" || option == "3p" || option == "~first-party" || option == "~1p" {
                loadTypes.insert("third-party")
            } else if option == "~third-party" || option == "~3p" || option == "1p" || option == "first-party" {
                loadTypes.insert("first-party")
            } else if option == "match-case" {
                isCaseSensitive = true
            } else if option == "important" {
                continue
            } else if let resourceType = mappedResourceType(option) {
                includedResourceTypes.insert(resourceType)
            } else if option.hasPrefix("~") {
                let negated = String(option.dropFirst())
                if let resourceType = mappedResourceType(negated) {
                    excludedResourceTypes.insert(resourceType)
                } else {
                    return unsupportedResult
                }
            } else {
                return unsupportedResult
            }
        }

        if !includeDomains.isEmpty && !excludeDomains.isEmpty {
            return unsupportedResult
        }

        if loadTypes.count > 1 {
            return unsupportedResult
        }

        var finalResourceTypes: [String] = []
        if !includedResourceTypes.isEmpty {
            let remaining = includedResourceTypes.subtracting(excludedResourceTypes)
            guard !remaining.isEmpty else { return unsupportedResult }
            finalResourceTypes = Array(remaining).sorted()
        } else if !excludedResourceTypes.isEmpty {
            let remaining = allResourceTypes.subtracting(excludedResourceTypes)
            guard !remaining.isEmpty else { return unsupportedResult }
            finalResourceTypes = Array(remaining).sorted()
        }

        let filter: String
        if rawPattern.hasPrefix("/") && rawPattern.hasSuffix("/") && rawPattern.count > 2 {
            filter = String(rawPattern.dropFirst().dropLast())
        } else {
            filter = urlFilterPattern(from: rawPattern)
        }

        guard isValidWebKitPattern(filter) else {
            return unsupportedResult
        }

        if isException &&
           includeDomains.isEmpty &&
           excludeDomains.isEmpty &&
           finalResourceTypes.isEmpty &&
           loadTypes.isEmpty &&
           isOverbroadExceptionPattern(rawPattern: rawPattern, filter: filter) {
            return unsupportedResult
        }

        var trigger: [String: Any] = [
            "url-filter": filter,
            "url-filter-is-case-sensitive": isCaseSensitive
        ]

        if !includeDomains.isEmpty {
            trigger["if-domain"] = Array(Set(includeDomains)).sorted().map { "*\($0)" }
        } else if !excludeDomains.isEmpty {
            trigger["unless-domain"] = Array(Set(excludeDomains)).sorted().map { "*\($0)" }
        }

        if !finalResourceTypes.isEmpty {
            trigger["resource-type"] = finalResourceTypes
        }

        if !loadTypes.isEmpty {
            trigger["load-type"] = Array(loadTypes).sorted()
        }

        return AdBlockParsedLine(
            networkRule: [
                "trigger": trigger,
                "action": [
                    "type": isException ? "ignore-previous-rules" : "block"
                ]
            ],
            isException: isException,
            cosmeticRules: [],
            cosmeticExceptions: [],
            isUnsupported: false
        )
    }

    private func isBalancedSelector(_ selector: String) -> Bool {
        var parenDepth = 0
        var bracketDepth = 0
        var activeQuote: Character?
        var escaped = false

        for ch in selector {
            if escaped {
                escaped = false
                continue
            }
            if ch == "\\" {
                escaped = true
                continue
            }
            if let quote = activeQuote {
                if ch == quote {
                    activeQuote = nil
                }
                continue
            }
            if ch == "\"" || ch == "'" {
                activeQuote = ch
                continue
            }
            if ch == "(" {
                parenDepth += 1
            } else if ch == ")" {
                parenDepth -= 1
                if parenDepth < 0 { return false }
            } else if ch == "[" {
                bracketDepth += 1
            } else if ch == "]" {
                bracketDepth -= 1
                if bracketDepth < 0 { return false }
            }
        }

        return !escaped && activeQuote == nil && parenDepth == 0 && bracketDepth == 0
    }

    private func parseCosmeticRule(
        selector: String,
        domains: [String],
        excludedDomains: [String] = []
    ) -> AdBlockCosmeticRule? {
        let value = selector.trimmingCharacters(in: .whitespacesAndNewlines)

        guard !value.isEmpty,
              value.count <= 4096,
              !value.contains("\u{0000}"),
              !value.contains("{"),
              !value.contains("}"),
              !value.contains("<"),
              !value.contains(">style"),
              !value.hasPrefix("^"),
              isBalancedSelector(value) else {
            return nil
        }

        let lower = value.lowercased()
        let unsupportedPseudos = [
            ":has-text(",
            ":-abp-",
            ":upward(",
            ":xpath(",
            ":matches-css",
            ":matches-attr(",
            ":matches-prop(",
            ":matches-path(",
            ":style(",
            ":remove(",
            ":remove-attr(",
            ":remove-class(",
            ":watch-attr(",
            ":min-text-length(",
            ":others(",
            ":contains(",
            ":if(",
            ":if-not(",
            ":shadow(",
            ":nth-ancestor("
        ]
        for token in unsupportedPseudos {
            if lower.contains(token) {
                return nil
            }
        }

        return AdBlockCosmeticRule(
            domains: domains,
            excludedDomains: excludedDomains,
            selector: value
        )
    }

    private func splitSelectorList(_ text: String) -> [String] {
        guard text.contains(",") else {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? [] : [trimmed]
        }

        var result: [String] = []
        var current = ""
        var parenthesesDepth = 0
        var bracketsDepth = 0
        var quote: Character?

        for character in text {
            if let currentQuote = quote {
                current.append(character)

                if character == currentQuote {
                    quote = nil
                }

                continue
            }

            if character == "\"" || character == "'" {
                quote = character
                current.append(character)
                continue
            }

            if character == "(" {
                parenthesesDepth += 1
            } else if character == ")" {
                parenthesesDepth = max(0, parenthesesDepth - 1)
            } else if character == "[" {
                bracketsDepth += 1
            } else if character == "]" {
                bracketsDepth = max(0, bracketsDepth - 1)
            }

            if character == "," && parenthesesDepth == 0 && bracketsDepth == 0 {
                let value = current.trimmingCharacters(in: .whitespacesAndNewlines)

                if !value.isEmpty {
                    result.append(value)
                }

                current = ""
            } else {
                current.append(character)
            }
        }

        let value = current.trimmingCharacters(in: .whitespacesAndNewlines)

        if !value.isEmpty {
            result.append(value)
        }

        return result
    }

    func isValidWebKitDomain(_ domain: String) -> Bool {
        guard !domain.isEmpty,
              domain.count <= 253,
              !domain.contains(".."),
              !domain.hasPrefix("-"),
              !domain.hasSuffix("-"),
              !domain.hasPrefix("."),
              !domain.hasSuffix(".") else {
            return false
        }
        for scalar in domain.unicodeScalars {
            let v = scalar.value
            let isLowerAlpha = (v >= 97 && v <= 122)
            let isDigit = (v >= 48 && v <= 57)
            if !isLowerAlpha && !isDigit && v != 45 && v != 46 {
                return false
            }
        }
        return true
    }

    func normalizedWebKitDomains(
        from text: String,
        separator: Character = "|"
    ) -> (include: [String], exclude: [String], hasInvalidExclude: Bool) {
        var include: [String] = []
        var exclude: [String] = []
        var hasInvalidExclude = false

        for rawValue in text.split(separator: separator) {
            let trimmed = rawValue
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased()

            guard !trimmed.isEmpty, trimmed != "*" else {
                continue
            }

            if trimmed.hasPrefix("~") {
                let domain = String(trimmed.dropFirst())
                    .trimmingCharacters(in: CharacterSet(charactersIn: "."))
                if isValidWebKitDomain(domain) {
                    exclude.append(domain)
                } else {
                    hasInvalidExclude = true
                }
            } else {
                let domain = trimmed.trimmingCharacters(in: CharacterSet(charactersIn: "."))
                if isValidWebKitDomain(domain) {
                    include.append(domain)
                }
            }
        }

        return (include, exclude, hasInvalidExclude)
    }

    private func normalizedDomains(
        from text: String,
        separator: Character = ","
    ) -> (include: [String], exclude: [String]) {
        var include: [String] = []
        var exclude: [String] = []

        for rawValue in text.split(separator: separator) {
            let trimmed = rawValue
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased()

            guard !trimmed.isEmpty, trimmed != "*" else {
                continue
            }

            if trimmed.hasPrefix("~") {
                let domain = String(trimmed.dropFirst())
                    .trimmingCharacters(in: CharacterSet(charactersIn: "."))

                if !domain.isEmpty {
                    exclude.append(domain)
                }
            } else {
                let domain = trimmed.trimmingCharacters(in: CharacterSet(charactersIn: "."))
                if !domain.isEmpty {
                    include.append(domain)
                }
            }
        }

        return (include, exclude)
    }

    func urlFilterPattern(from pattern: String) -> String {
        var p = pattern.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !p.isEmpty else { return "" }

        var startsWithDomainAnchor = false
        var startsWithStartAnchor = false
        var endsWithEndAnchor = false
        var hasTrailingSeparator = false

        if p.hasPrefix("||") {
            startsWithDomainAnchor = true
            p = String(p.dropFirst(2))
        } else if p.hasPrefix("|") {
            startsWithStartAnchor = true
            p = String(p.dropFirst())
        }

        if p.hasSuffix("|") {
            endsWithEndAnchor = true
            p = String(p.dropLast())
        }

        if p.hasSuffix("^") {
            hasTrailingSeparator = true
            p = String(p.dropLast())
        }

        let containsSlash = p.contains("/")
        let specialChars: Set<Character> = [".", "?", "+", "$", "{", "}", "[", "]", "(", ")", "|", "\\"]
        var escaped = ""
        for char in p {
            if char == "*" {
                escaped.append(".*")
            } else if char == "^" {
                escaped.append("[^a-zA-Z0-9_.-]")
            } else if specialChars.contains(char) {
                escaped.append("\\\(char)")
            } else {
                escaped.append(char)
            }
        }

        while escaped.contains(".*.*") {
            escaped = escaped.replacingOccurrences(of: ".*.*", with: ".*")
        }

        var result = ""
        if startsWithDomainAnchor {
            result = "^[a-z]+://([^/:]+\\.)?" + escaped
        } else if startsWithStartAnchor {
            result = "^" + escaped
        } else {
            result = escaped
        }

        if hasTrailingSeparator {
            if endsWithEndAnchor || !containsSlash {
                result.append("[^a-zA-Z0-9_.-]")
            } else {
                result.append("([^a-zA-Z0-9_.-].*)?$")
                return result
            }
        }

        if endsWithEndAnchor {
            result.append("$")
        }

        return result
    }
}
