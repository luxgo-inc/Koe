import Foundation

/// 音声認識が崩した数字を算用数字へ戻す。
///
/// オンデバイスの日本語モデルは「百二十六」を「100二十6」「1002十 6」のように、
/// 算用数字と漢数字を混ぜて返すことがある（雑音のない音声でも起きる）。
/// 混ざり方が決まっているものだけを直し、漢数字だけの表記（「二十」「三百二十」）や
/// 算用数字だけの表記には触らない。
public enum SpokenNumberNormalizer {
    // 1: 百の位（100〜900）  2: 十の位の数字  3: 一の位（算用数字は前に空白が入ることがある）
    // 一の位は所有的（?+）にして、後ろが「万」などで弾かれたときに「6万円」の手前で
    // 切り直して数の前半だけを変換することがないようにする。
    private static let pattern = try! NSRegularExpression(
        pattern: "(?<![\\p{Nd}一二三四五六七八九十百千万])([1-9]00)?([二三四五六七八九2-9])?十( ?[1-9]|[一二三四五六七八九])?+(?![\\p{Nd}一二三四五六七八九十百千万億兆数])")

    /// 「十」で終わる数の直後に来てよい漢字（助数詞）。これ以外の漢字が続くときは
    /// 「十字軍」「十分」のような語の一部とみなして触らない。
    private static let counters: Set<Character> = [
        "代", "個", "人", "日", "分", "秒", "時", "件", "円", "回", "本", "年", "月", "歳", "才",
        "番", "位", "点", "枚", "台", "名", "社", "案", "度", "倍", "割", "歩", "階", "話", "章", "冊", "匹", "頭", "組",
    ]

    private static let kanjiDigits: [Character: Int] = [
        "一": 1, "二": 2, "三": 3, "四": 4, "五": 5, "六": 6, "七": 7, "八": 8, "九": 9,
    ]

    public static func normalize(_ text: String) -> String {
        let source = text as NSString
        var result = ""
        var cursor = 0
        for match in pattern.matches(in: text, range: NSRange(location: 0, length: source.length)) {
            func group(_ index: Int) -> String? {
                let range = match.range(at: index)
                return range.location == NSNotFound ? nil : source.substring(with: range)
            }
            let hundreds = group(1)
            let tens = group(2)
            let ones = group(3)
            if ones == nil, !canEndWithTens(source, at: match.range.location + match.range.length) { continue }
            guard let value = value(hundreds: hundreds, tens: tens, ones: ones) else { continue }
            result += source.substring(with: NSRange(location: cursor, length: match.range.location - cursor))
            result += String(value)
            cursor = match.range.location + match.range.length
        }
        result += source.substring(from: cursor)
        return result
    }

    /// 「十」で終わる一致の直後が、数の続きとして自然か（文末・かな・記号・助数詞）。
    private static func canEndWithTens(_ source: NSString, at index: Int) -> Bool {
        guard index < source.length else { return true }
        let range = source.rangeOfComposedCharacterSequence(at: index)
        guard let next = source.substring(with: range).first else { return true }
        let isKanji = next.unicodeScalars.contains { $0.properties.isIdeographic }
        return !isKanji || counters.contains(next)
    }

    /// 崩れた数字と判断できるときだけ値を返す。
    private static func value(hundreds: String?, tens: String?, ones: String?) -> Int? {
        let tensIsArabic = tens?.first?.isASCII ?? false
        let onesHasSpace = ones?.hasPrefix(" ") ?? false
        if hundreds == nil {
            // 「十6」のように十の位の数字が無いものは、別の語の一部かもしれないので触らない
            guard tens != nil else { return nil }
            if !tensIsArabic {
                // 「二十」「二十六」「二十 6個」は普通の表記。「二十6」だけを崩れとみなす
                guard let ones, !onesHasSpace, ones.first?.isASCII == true else { return nil }
            }
        }
        let tensDigit: Int
        if let character = tens?.first {
            guard let digit = kanjiDigits[character] ?? character.wholeNumberValue else { return nil }
            tensDigit = digit
        } else {
            tensDigit = 1
        }
        let onesDigit = ones?.last.flatMap { kanjiDigits[$0] ?? $0.wholeNumberValue } ?? 0
        return (hundreds.flatMap(Int.init) ?? 0) + tensDigit * 10 + onesDigit
    }
}
