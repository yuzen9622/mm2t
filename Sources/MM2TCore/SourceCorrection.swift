import Foundation

/// A replacement in a sourced sentence can also appear as a shorter quotation or an SI measurement.
struct SourceCorrection {
    let old: String
    let new: String

    func apply(to text: String, translated: Bool) -> String {
        if translated, let measured = measurement(in: text) { return measured }
        let prefix = old.commonPrefix(with: new)
        let before = String(old.dropFirst(prefix.count))
        let after = String(new.dropFirst(prefix.count))
        let suffix = String(before.reversed()).commonPrefix(with: String(after.reversed()))
        let removed = String(before.dropLast(suffix.count))
        let inserted = String(after.dropLast(suffix.count))
        // Anchor partial quotes in the surrounding words. Never apply an insertion at every character.
        for radius in [8, 4, 2, 1, 0] {
            let left = String(prefix.suffix(radius))
            let right = String(suffix.reversed().prefix(radius))
            let phrase = left + removed + right
            guard phrase.count >= 2, old.ranges(of: phrase).count == 1, text.ranges(of: phrase).count == 1 else { continue }
            return TermReplacement.apply([.init(incorrect: phrase, correct: left + inserted + right)], to: text)
        }
        // A translated passage may keep a name in the original script but translate
        // all the words on one side of it. Require a unique, delimited name.
        if translated, !removed.isEmpty, !inserted.isEmpty {
            for radius in (2...8).reversed() {
                let left = String(prefix.suffix(radius))
                let right = String(suffix.reversed().prefix(radius))
                for (a, b) in [(left, ""), ("", right)] {
                    let name = a + removed + b
                    guard name.count >= 3, name.allSatisfy({ $0.isLetter || $0.isNumber }),
                          old.ranges(of: name).count == 1 else { continue }
                    let matches = text.ranges(of: name)
                    guard matches.count == 1, let match = matches.first,
                          text[..<match.lowerBound].last.map({ !$0.isLetter && !$0.isNumber }) ?? true,
                          text[match.upperBound...].first.map({ !$0.isLetter && !$0.isNumber }) ?? true else { continue }
                    return TermReplacement.apply([.init(incorrect: name, correct: a + inserted + b)], to: text)
                }
            }
        }
        return text
    }

    private func measurement(in translation: String) -> String? {
        let units = ["公里": "km", "公尺": "m", "公分": "cm", "公釐": "mm", "米": "m", "厘米": "cm",
                     "毫米": "mm", "微米": "μm", "奈米": "nm", "公斤": "kg", "公克": "g", "毫克": "mg"]
        let number = NumberFormatter()
        number.locale = Locale(identifier: "zh_Hant_TW")
        number.numberStyle = .spellOut
        func parse(_ value: String) -> (String, String)? {
            let matches = value.matches(of: /([0-9.零〇一二三四五六七八九十百千萬兩點]+)\s*(公里|公尺|公分|公釐|厘米|毫米|微米|奈米|公斤|公克|毫克|米)/)
            guard matches.count == 1, let match = matches.first, let unit = units[String(match.2)] else { return nil }
            let literal = String(match.1)
            guard let digits = Double(literal).map({ NSNumber(value: $0) }) ?? number.number(from: literal) else { return nil }
            return (digits.stringValue, unit)
        }
        guard let (a, from) = parse(old), let (b, to) = parse(new), from != to || a != b else { return nil }
        for space in [" ", ""] {
            let phrase = a + space + from
            guard translation.ranges(of: phrase).count == 1 else { continue }
            let updated = TermReplacement.apply([.init(incorrect: phrase, correct: b + space + to)], to: translation)
            if updated != translation { return updated }
        }
        return nil
    }
}
