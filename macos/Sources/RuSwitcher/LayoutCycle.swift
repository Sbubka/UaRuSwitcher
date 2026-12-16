import Foundation

/// Один шаг круга: что стоит в поле и какой раскладке это соответствует.
/// layoutID == nil — шаг раскладку не меняет (откат автозамены и правок текста).
struct CycleStep: Equatable, Sendable {
    let text: String
    let layoutID: String?
}

/// Варианты слова или выделения в раскладках круга. Повторные нажатия триггера идут по ним:
/// «ghbdsn» → «привіт» (uk) → «привыт» (ru) → «ghbdsn» (en). Первым стоит язык, в котором
/// получилось настоящее слово; словарь молчит — порядок LayoutSwitcher.targets.
@MainActor
enum LayoutCycle {
    // MARK: - Слово из буфера нажатий

    /// Раскладки для слова, лучшая первой. Вариант, совпавший с набранным, — в конце: нажатие
    /// без видимого результата выглядит поломкой.
    static func wordTargets(_ keys: [TypedKey], from current: String) -> [String] {
        let targets = LayoutSwitcher.targets(from: current)
        if keys.contains(where: { $0.char != nil }) { return targets }
        return ranked(targets) { id in
            guard let p = DynamicKeyMapping.convertKeys(keys, pair: LayoutPair(sourceID: current, targetID: id)) else { return nil }
            let core = LayoutDetector.trailingCoreLength(typed: p.original, converted: p.converted, suffixConvertible: true)
            let score = max(validWords(p.converted, layoutID: id), validWords(String(p.converted.prefix(core)), layoutID: id))
            return (p.converted != p.original, score)
        }
    }

    // MARK: - Текст (выделение, строка)

    enum TextMode {
        /// Тотальный флип (настройка «по тексту»).
        case byText
        /// По словам; forceSingle — одно верное слово человек выделил сам, переводим (#46).
        case smart(forceSingle: Bool)
        /// В одну сторону по текущей раскладке.
        case plain
    }

    /// Шаги круга для текста: [как было, лучший вариант, остальные]. Пусто — ни один вариант
    /// текст не меняет.
    static func textSteps(_ text: String, mode: TextMode, current: String) -> [CycleStep] {
        var source = current
        if case .plain = mode {} else { source = sourceLayout(of: text, current: current) }
        var converted: [String: String] = [:]
        for id in LayoutSwitcher.targets(from: source) {
            let pair = LayoutPair(sourceID: source, targetID: id)
            var out: String
            switch mode {
            case .byText:
                out = DynamicKeyMapping.convertBidirectional(text, pair: pair)
            case .plain:
                out = DynamicKeyMapping.convert(text, pair: pair)
            case .smart(let forceSingle):
                out = SmartConvert.selection(text, pair: pair)
                if out == text, forceSingle { out = DynamicKeyMapping.convertBidirectional(text, pair: pair) }
            }
            converted[id] = TextConverter.normalizedForInsert(out)
        }
        guard converted.values.contains(where: { $0 != text }) else { return [] }
        // «Умная» нашла слова только одного языка. Остальные нажатия круга всё равно должны
        // показать другие языки, а не тот же текст, — там переводим целиком.
        if case .smart = mode {
            for (id, out) in converted where out == text {
                let pair = LayoutPair(sourceID: source, targetID: id)
                converted[id] = TextConverter.normalizedForInsert(DynamicKeyMapping.convertBidirectional(text, pair: pair))
            }
        }
        let order = ranked(LayoutSwitcher.targets(from: source)) { id in
            converted[id].map { ($0 != text, validWords($0, layoutID: id)) }
        }
        return [CycleStep(text: text, layoutID: source)] + order.map { CycleStep(text: converted[$0]!, layoutID: $0) }
    }

    /// В какой раскладке набран текст: текущая, если она печатает его буквы, иначе другая
    /// раскладка круга той же письменности.
    static func sourceLayout(of text: String, current: String) -> String {
        guard let script = mainScript(text) else { return current }
        let same = ([current] + LayoutSwitcher.targets(from: current)).filter { LayoutSwitcher.script(of: $0) == script }
        let letters = String(text.filter { c in
            c.isLetter && c.unicodeScalars.allSatisfy { (0x0400...0x04FF).contains($0.value) } == (script == .cyrillic)
        })
        return same.first { DynamicKeyMapping.canType(letters, layoutID: $0) } ?? same.first ?? current
    }

    static func mainScript(_ text: String) -> LayoutScript? {
        var cyr = 0, lat = 0
        for u in text.unicodeScalars {
            switch u.value {
            case 0x0400...0x04FF: cyr += 1
            case 0x41...0x5A, 0x61...0x7A: lat += 1
            default: break
            }
        }
        return cyr == 0 && lat == 0 ? nil : (cyr > lat ? .cyrillic : .latin)
    }

    // MARK: - Общее

    /// Порядок вариантов: меняющие текст, потом по числу настоящих слов; при равенстве — как в ids.
    private static func ranked(_ ids: [String], _ rate: (String) -> (changes: Bool, score: Int)?) -> [String] {
        let rated = ids.enumerated().compactMap { i, id in rate(id).map { (i, id, $0) } }
        return rated.sorted { a, b in
            if a.2.changes != b.2.changes { return a.2.changes }
            if a.2.score != b.2.score { return a.2.score > b.2.score }
            return a.0 < b.0
        }.map { $0.1 }
    }

    /// Сколько слов текста — слова языка раскладки (первые 40: на длинном выделении хватает).
    static func validWords(_ text: String, layoutID: String) -> Int {
        guard let lang = LayoutSwitcher.language(of: layoutID) else { return 0 }
        return text.split(whereSeparator: { $0.isWhitespace }).prefix(40).filter { raw in
            var w = raw
            while let f = w.first, !f.isLetter { w = w.dropFirst() }
            while let l = w.last, !l.isLetter { w = w.dropLast() }
            let word = w.lowercased()
            // Письменность проверяем сами: русский словарь системы считает латиницу верной.
            guard word.count >= 2, DynamicKeyMapping.canType(word, layoutID: layoutID) else { return false }
            if word.count == 2 { return ShortWords.isTarget(word, lang: lang) }
            return LayoutDetector.isWordShape(word) && !LayoutDetector.isHebrew(lang)
                && Dict.isAvailable(lang) && Dict.isValidTarget(word, lang: lang)
        }.count
    }
}

/// Раскладку сменил сам человек — автоконверсия его выбор не оспаривает, пока он остаётся в этой
/// раскладке и в этом приложении. Ручные: системное сочетание, меню, хоткеи и триггер программы.
/// Не ручные: автоконверсия, раскладка приложения, подстановка системы при смене окна и в
/// полях пароля.
struct ManualLayoutLock {
    private(set) var lockedLayout: String?
    private var known = ""
    /// Сразу после своей смены: система ещё может показать прежнюю раскладку — не смотрим.
    private var ignoreUntil = Date.distantPast
    /// Сразу после смены приложения: раскладку подставляет система, это не выбор человека.
    private var adoptUntil = Date.distantPast

    /// Раскладку сменила сама программа (автоконверсия, раскладка приложения).
    mutating func programSwitched(to id: String, now: Date = Date()) {
        known = id
        lockedLayout = nil
        ignoreUntil = now.addingTimeInterval(0.5)
    }

    mutating func userSwitched(to id: String, now: Date = Date()) {
        known = id
        lockedLayout = id
        ignoreUntil = now.addingTimeInterval(0.5)
    }

    mutating func appActivated(now: Date = Date()) {
        lockedLayout = nil
        adoptUntil = now.addingTimeInterval(0.7)
    }

    /// Увидели текущую раскладку (уведомление системы, опрос, конец слова).
    mutating func observe(_ id: String, secureInput: Bool, now: Date = Date()) {
        guard !id.isEmpty, id != known else { return }
        if now < ignoreUntil { return }   // настоящую смену увидим следующим опросом
        let automatic = known.isEmpty || secureInput || now < adoptUntil
        known = id
        lockedLayout = automatic ? nil : id
    }

    func blocksAuto(in id: String) -> Bool { lockedLayout == id }
}
