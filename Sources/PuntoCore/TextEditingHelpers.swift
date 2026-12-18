import Foundation

public struct ExtractedCaretWord: Equatable, Sendable {
    public let word: String
    public let trailingSpace: String
    public let startUTF16: Int

    public init(word: String, trailingSpace: String, startUTF16: Int) {
        self.word = word
        self.trailingSpace = trailingSpace
        self.startUTF16 = startUTF16
    }
}

public enum TextEditingHelpers {
    public static func mirrorCapitalization(from source: String, onto target: String) -> String {
        guard !source.isEmpty, !target.isEmpty else { return target }

        let srcChars = Array(source)
        let tgtChars = Array(target)

        if srcChars.count == tgtChars.count {
            var out = ""
            out.reserveCapacity(target.count)
            for (sc, tc) in zip(srcChars, tgtChars) {
                let sStr = String(sc)
                let tStr = String(tc)
                let isUpper = sStr == sStr.uppercased() && sStr != sStr.lowercased()
                let isLower = sStr == sStr.lowercased() && sStr != sStr.uppercased()
                if isUpper {
                    out += tStr.uppercased()
                } else if isLower {
                    out += tStr.lowercased()
                } else {
                    out += tStr
                }
            }
            return out
        }

        let cased = srcChars.filter {
            let s = String($0)
            return s.uppercased() != s.lowercased()
        }
        guard !cased.isEmpty else { return target }

        let allUpper = cased.allSatisfy {
            let s = String($0)
            return s == s.uppercased()
        }
        if allUpper {
            return target.uppercased()
        }

        let firstStr = String(cased[0])
        let firstUpper = firstStr == firstStr.uppercased()
        let restLower = cased.dropFirst().allSatisfy {
            let s = String($0)
            return s == s.lowercased()
        }
        if firstUpper && restLower {
            return String(tgtChars[0]).uppercased() + String(tgtChars.dropFirst()).lowercased()
        }

        return target
    }

    public static func normalizedCaseInsensitiveMatch(value: String, endUTF16: Int, expected: String) -> String? {
        guard !expected.isEmpty else { return nil }
        let ns = value as NSString
        let len = expected.utf16.count
        guard endUTF16 >= len, endUTF16 <= ns.length else { return nil }
        let actual = ns.substring(with: NSRange(location: endUTF16 - len, length: len))
        let normActual = actual.replacingOccurrences(of: "\u{00a0}", with: " ").lowercased()
        let normExpected = expected.replacingOccurrences(of: "\u{00a0}", with: " ").lowercased()
        return normActual == normExpected ? actual : nil
    }

    public static func isInlineAutocompleteSelection(
        value: String,
        rangeLocation: Int,
        rangeLength: Int,
        typedWord: String,
        isSpotlight: Bool
    ) -> Bool {
        let valueLen = (value as NSString).length
        guard rangeLength > 0, rangeLocation >= 0, rangeLocation + rangeLength == valueLen else {
            return false
        }
        if !typedWord.isEmpty {
            if normalizedCaseInsensitiveMatch(value: value, endUTF16: rangeLocation, expected: typedWord) != nil {
                return true
            }
            if isSpotlight && rangeLocation > 0 {
                return true
            }
            return false
        }
        return isSpotlight && rangeLocation > 0
    }

    public static func extractWordBeforeCaret(value: String, caretUTF16: Int, maxLength: Int = 64) -> ExtractedCaretWord? {
        let ns = value as NSString
        guard caretUTF16 > 0, caretUTF16 <= ns.length else { return nil }

        let prefix = ns.substring(to: caretUTF16)
        var chars = Array(prefix)
        var trailingSpace = ""

        if let last = chars.last, last == " " || last == "\u{00a0}" {
            trailingSpace = " "
            chars.removeLast()
            if let prev = chars.last, prev.isWhitespace {
                return nil
            }
        }

        var wordChars: [Character] = []
        for ch in chars.reversed() {
            if ch.isWhitespace {
                break
            }
            wordChars.append(ch)
        }
        guard !wordChars.isEmpty, wordChars.count <= maxLength else { return nil }
        wordChars.reverse()
        let word = String(wordChars)

        let hasLetter = word.unicodeScalars.contains { scalar in
            let v = scalar.value
            return (0x0400...0x04FF).contains(v) || (0x41...0x5A).contains(v) || (0x61...0x7A).contains(v)
        }
        guard hasLetter else { return nil }

        let startUTF16 = caretUTF16 - word.utf16.count - trailingSpace.utf16.count
        guard startUTF16 >= 0 else { return nil }
        return ExtractedCaretWord(word: word, trailingSpace: trailingSpace, startUTF16: startUTF16)
    }

    public static func detectToRussian(for word: String) -> Bool? {
        var cyrillic = 0
        var latin = 0
        for scalar in word.unicodeScalars {
            let v = scalar.value
            if (0x0400...0x04FF).contains(v) {
                cyrillic += 1
            } else if (0x41...0x5A).contains(v) || (0x61...0x7A).contains(v) {
                latin += 1
            }
        }
        guard cyrillic > 0 || latin > 0 else { return nil }
        return latin >= cyrillic
    }
}
