import Testing
@testable import KoeCore

@Suite struct SpokenNumberNormalizerTests {
    @Test(arguments: [
        ("100二十6", "126"),
        ("1002十 6", "126"),
        ("100二十 7", "127"),
        ("1002十7", "127"),
        ("300五十", "350"),
        ("100十5", "115"),
        ("2十6", "26"),
        ("2十代", "20代"),
        ("二十6", "26"),
        ("100二十六", "126"),
        ("2十三個", "23個"),
        ("2十です", "20です"),
        ("本を2十冊買う", "本を20冊買う"),
        ("300五十円", "350円"),
    ])
    func 算用数字と漢数字が混ざった数を戻す(input: String, expected: String) {
        #expect(SpokenNumberNormalizer.normalize(input) == expected)
    }

    @Test func 文中の複数の数をそれぞれ戻す() {
        #expect(SpokenNumberNormalizer.normalize("100二十6 100二十 7 130はすべて小さい")
            == "126 127 130はすべて小さい")
        #expect(SpokenNumberNormalizer.normalize("1002十 6、 10027、 130は")
            == "126、 10027、 130は")
    }

    @Test(arguments: [
        "二十",
        "二十六",
        "三百二十六",
        "二十 6個",
        "三百二十6",
        "十6",
        "十分です",
        "10027",
        "130",
        "51002十",
        "100十数個",
        "2十万円",
        "100二十 6万円",
        "100二十 6億円",
        "１００二十6",
        "第2十字軍",
        "数字のない文章です。",
    ])
    func 崩れと言い切れない表記は変えない(input: String) {
        #expect(SpokenNumberNormalizer.normalize(input) == input)
    }
}
