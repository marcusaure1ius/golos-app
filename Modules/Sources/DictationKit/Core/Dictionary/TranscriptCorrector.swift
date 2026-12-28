import Foundation

/// Детерминированная постобработка распознанного текста по пользовательскому словарю.
///
/// Fuzzy-матч: текст режется на слова, окно n-грамм 1..3 (greedy longest-first)
/// нормализуется в match-key (только буквы/цифры, lowercase) и сравнивается с ключами
/// паттернов по нормализованному Левенштейну. Лучшее правило ниже порога заменяет окно
/// на `replacement`, сохраняя регистр (заглавная в начале) и пунктуацию вокруг окна.
/// Точный матч (дистанция 0) всегда побеждает. One-pass: правила не цепляются.
enum TranscriptCorrector {

    /// Макс. score (нормализованный Левенштейн) для принятия. Env-override для свипа
    /// на бенче; в проде переменная не задана → дефолт.
    /// 0.22 подобран свипом на корпусе (bench/results/README.md): ловит вариативные
    /// искажения (term-hit read 59%→73%) без регрессии spontaneous; на 0.30 начинается
    /// поглощение соседних слов n-граммой.
    static let threshold: Double = {
        if let s = ProcessInfo.processInfo.environment["GOLOS_FUZZY_THRESHOLD"],
           let v = Double(s) { return v }
        return 0.22
    }()
    /// Паттерны короче — только точный матч (иначе одна правка на 3-символьном слове = 0.33).
    static let minFuzzyLen = 5
    /// Макс. длина n-граммы (слов).
    static let maxNgram = 3

    private struct FuzzyRule { let key: [Character]; let replacement: String }

    static func apply(_ text: String, rules: [DictionaryRule]) -> String {
        let fuzzyRules: [FuzzyRule] = rules
            .filter { $0.enabled && !$0.pattern.isEmpty }
            .map { FuzzyRule(key: matchKey($0.pattern), replacement: $0.replacement) }
            .filter { !$0.key.isEmpty }

        let words = text.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        if fuzzyRules.isEmpty { return words.joined(separator: " ") }

        var out: [String] = []
        var i = 0
        while i < words.count {
            var matched = false
            var n = min(maxNgram, words.count - i)
            while n >= 1 {
                let window = Array(words[i..<i + n])
                let key = window.flatMap { matchKey($0) }
                if let replacement = bestReplacement(for: key, rules: fuzzyRules) {
                    let (prefix, _) = punctuation(window.first!)
                    let (_, suffix) = punctuation(window.last!)
                    out.append(prefix + cased(replacement, likeFirstOf: window.first!) + suffix)
                    i += n
                    matched = true
                    break
                }
                n -= 1
            }
            if !matched {
                out.append(words[i])
                i += 1
            }
        }
        return out.joined(separator: " ")
    }

    // MARK: - Внутреннее

    private static func isWordChar(_ c: Character) -> Bool { c.isLetter || c.isNumber }

    /// Нормализация в match-key: только буквы/цифры, lowercase.
    private static func matchKey(_ s: String) -> [Character] {
        Array(s.lowercased().filter { $0.isLetter || $0.isNumber })
    }

    /// Короче ли один ключ и является ли он префиксом ИЛИ суффиксом другого — т.е.
    /// отличаются только «довеском» с одного края (морфологическое окончание вроде
    /// «спринт»→«спринты», либо поглощённое соседнее слово вроде «в»+«ньюйорк»).
    /// Равные длины → false (это разбирает точный матч).
    private static func isEdgeExtension(_ a: [Character], _ b: [Character]) -> Bool {
        let (short, long) = a.count <= b.count ? (a, b) : (b, a)
        if short.count == long.count { return false }
        return Array(long[0..<short.count]) == short
            || Array(long[(long.count - short.count)...]) == short
    }

    /// Лучшая замена для ключа кандидата среди правил, либо nil.
    private static func bestReplacement(for cand: [Character], rules: [FuzzyRule]) -> String? {
        if cand.isEmpty || cand.count > 50 { return nil }
        var best: String?
        var bestScore = Double.greatestFiniteMagnitude
        for r in rules {
            // Точный матч — побеждает всегда (score 0).
            if r.key == cand {
                if bestScore > 0 { best = r.replacement; bestScore = 0 }
                continue
            }
            // Affix-гард: ключи различаются лишь довеском с края (морфология или
            // поглощённое соседнее слово) → скип.
            if isEdgeExtension(r.key, cand) { continue }
            // Короткий паттерн — только точный (уже обработан выше).
            if r.key.count < minFuzzyLen { continue }
            // Прунинг длины.
            let maxLen = Double(max(cand.count, r.key.count))
            let lenDiff = Double(abs(cand.count - r.key.count))
            if lenDiff > max(maxLen * 0.25, 2.0) { continue }
            // Нормализованный Левенштейн.
            let score = Double(Levenshtein.distance(cand, r.key)) / maxLen
            if score < threshold && score < bestScore {
                best = r.replacement
                bestScore = score
            }
        }
        return best
    }

    /// Ведущая и замыкающая пунктуация слова (не-word символы по краям).
    private static func punctuation(_ word: String) -> (String, String) {
        let chars = Array(word)
        var p = 0
        while p < chars.count && !isWordChar(chars[p]) { p += 1 }
        var s = chars.count
        while s > p && !isWordChar(chars[s - 1]) { s -= 1 }
        return (String(chars[0..<p]), String(chars[s..<chars.count]))
    }

    /// Если первое слово окна начиналось с заглавной, а замена — со строчной, поднять
    /// первую букву замены. Иначе — дословно.
    private static func cased(_ replacement: String, likeFirstOf word: String) -> String {
        guard let firstAlnum = word.first(where: { $0.isLetter || $0.isNumber }) else { return replacement }
        var rep = Array(replacement)
        if firstAlnum.isUppercase, let first = rep.first, first.isLowercase {
            rep[0] = Character(String(first).uppercased())
        }
        return String(rep)
    }
}
