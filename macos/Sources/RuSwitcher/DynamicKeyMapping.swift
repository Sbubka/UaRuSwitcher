import Carbon
import Foundation

/// Динамический маппинг keycode↔символ для любой пары раскладок через UCKeyTranslate
enum DynamicKeyMapping {
    /// Кэш маппинга: ключ = "layoutID1→layoutID2"
    nonisolated(unsafe) private static var mapCache: [String: [Character: Character]] = [:]
    /// 3.5.0b: кэш таблиц «клавиша → символ» по ID раскладки.
    nonisolated(unsafe) private static var tableCache: [String: [KeyStroke: Character]] = [:]

    /// Все keycodes для букв/знаков (0-50 покрывает основную клавиатуру)
    private static let allKeycodes: [UInt16] = Array(0...50)

    // MARK: - Public API

    /// Получить символ для keycode в конкретной раскладке
    static func characterForKeycode(_ keycode: UInt16, layout: TISInputSource) -> Character? {
        guard let layoutData = layoutDataForSource(layout) else { return nil }
        return translateKeycode(keycode, layoutData: layoutData, shift: false)
    }

    /// Проверяет, является ли keycode "буквой" в любой из раскладок круга
    static func isLetterKeycode(_ keycode: UInt16) -> Bool {
        let ring = LayoutSwitcher.ring()
        let layouts = LayoutSwitcher.installedLayouts()

        // Пробуем с настроенными раскладками
        for layout in layouts {
            let id = LayoutSwitcher.sourceID(layout)
            if ring.contains(id) {
                if characterForKeycode(keycode, layout: layout) != nil {
                    return true
                }
            }
        }

        // Fallback на статическую таблицу
        return KeyMapping.keycodeToEN[keycode] != nil
    }

    /// Построить маппинг между двумя раскладками
    static func buildMap(from source: TISInputSource, to target: TISInputSource) -> [Character: Character] {
        let sourceID = LayoutSwitcher.sourceID(source)
        let targetID = LayoutSwitcher.sourceID(target)
        let cacheKey = "\(sourceID)→\(targetID)"

        if let cached = mapCache[cacheKey] {
            return cached
        }

        guard let sourceData = layoutDataForSource(source),
              let targetData = layoutDataForSource(target) else {
            return [:]
        }

        var map: [Character: Character] = [:]

        for keycode in allKeycodes {
            // Без shift
            if let sourceChar = translateKeycode(keycode, layoutData: sourceData, shift: false),
               let targetChar = translateKeycode(keycode, layoutData: targetData, shift: false),
               sourceChar != targetChar {
                map[sourceChar] = targetChar
            }
            // С shift — но НЕ перезаписываем уже добавленный (без-shift) маппинг: у иврита нет
            // регистра, shift-символ той же клавиши == без-shift-символу, и без гварда заглавная
            // английская затирала строчную (фидбек kobygold: иврит→англ. давал «A/K/U»). Для
            // языков с регистром (ru/en) коллизии нет: без-shift и shift — РАЗНЫЕ исходные символы.
            if let sourceChar = translateKeycode(keycode, layoutData: sourceData, shift: true),
               let targetChar = translateKeycode(keycode, layoutData: targetData, shift: true),
               sourceChar != targetChar, map[sourceChar] == nil {
                map[sourceChar] = targetChar
            }
        }

        mapCache[cacheKey] = map
        return map
    }

    // MARK: - issue #33: пунктуация «сквозь раскладку» (Русская — ПК)

    private static func sources(_ pair: LayoutPair?) -> (source: TISInputSource, target: TISInputSource)? {
        guard let pair, let s = LayoutSwitcher.source(pair.sourceID),
              let t = LayoutSwitcher.source(pair.targetID) else { return nil }
        return (s, t)
    }

    /// 3.5.0b: таблицы «клавиша → символ» текущей раскладки и остальных раскладок круга
    /// (keyCode 0…50 без Enter/Tab/Space, без shift и с shift), вероятная цель первой. Для
    /// автозамены (клавиши сокращения) и правок (соседняя клавиша, разделитель в числе).
    static func ringKeyTables() -> (current: [KeyStroke: Character], others: [[KeyStroke: Character]])? {
        let id = LayoutSwitcher.currentLayoutID()
        guard let cur = LayoutSwitcher.source(id).flatMap(keyTable) else { return nil }
        let others = LayoutSwitcher.targets(from: id).compactMap { LayoutSwitcher.source($0).flatMap(keyTable) }
        return others.isEmpty ? nil : (cur, others)
    }

    /// Печатает ли раскладка все буквы текста: «привіт» русской не набрать.
    static func canType(_ text: String, layoutID: String) -> Bool {
        guard let table = LayoutSwitcher.source(layoutID).flatMap(keyTable) else { return false }
        let letters = Set(table.values)
        return text.allSatisfy { !$0.isLetter || letters.contains($0) }
    }

    private static func keyTable(_ source: TISInputSource) -> [KeyStroke: Character]? {
        let id = LayoutSwitcher.sourceID(source)
        if let cached = tableCache[id] { return cached }
        guard let data = layoutDataForSource(source) else { return nil }
        var t: [KeyStroke: Character] = [:]
        for code in allKeycodes where code != KC.enter && code != KC.tab && code != KC.space {
            for shift in [false, true] {
                if let ch = translateKeycode(code, layoutData: data, shift: shift) {
                    t[KeyStroke(code: code, shift: shift)] = ch
                }
            }
        }
        tableCache[id] = t
        return t
    }

    /// Пара, ориентированная НА язык towardLang: target — раскладка этого языка. Для
    /// SmartConvert, где направление флипа известно per-word и может быть обратным.
    private static func oriented(_ pair: LayoutPair, towardLang: String) -> LayoutPair? {
        let want = String(towardLang.lowercased().prefix(2))
        if LayoutSwitcher.language(of: pair.targetID) == want { return pair }
        if LayoutSwitcher.language(of: pair.sourceID) == want {
            return LayoutPair(sourceID: pair.targetID, targetID: pair.sourceID)
        }
        return nil
    }

    /// issue #33: конвертирует знаки через карту пары, только когда с ОБЕИХ сторон
    /// НЕ буква и НЕ цифра. На «Русская — ПК» клавиша /? даёт знак в обеих раскладках
    /// (? → , и / → .) — такие конвертируем; на стандартной Русской по ту сторону от
    /// «,» — буква «б», такие остаются литералом (issue #15, «привет,» не ломаем).
    /// Целевой символ дополнительно ограничен правдоподобной терминальной пунктуацией
    /// (скептик, MEDIUM): у стандартной Русской знаки живут и на ЦИФРОВОМ ряду
    /// (',' = Shift+6 ↔ '^', '.' = Shift+7 ↔ '&', ';' ↔ '*', ':' ↔ '%') — без белого
    /// списка обратное направление давало бы «hello&» вместо «hello.». Список пропускает
    /// оба направления #33 ('?'↔',', '/'↔'.') и блокирует утечку в ^&*%/@#.
    private static let plausibleTargetPunct = LayoutDetector.sentencePunctuation

    private static func punctApply(_ s: String, map: [Character: Character]) -> String {
        String(s.map { c in
            guard !c.isLetter, !c.isNumber,
                  let t = map[c], plausibleTargetPunct.contains(t) else { return c }
            return t
        })
    }

    /// Пунктуация «сквозь пару» в направлении source → target. Буферные пути зовут её ДО
    /// переключения раскладки.
    static func punct(_ s: String, pair: LayoutPair?) -> String {
        guard !s.isEmpty, s.contains(where: { !$0.isLetter && !$0.isNumber }) else { return s }
        guard let p = sources(pair) else { return s }
        return punctApply(s, map: buildMap(from: p.source, to: p.target))
    }

    /// Пунктуация «сквозь пару» в явном направлении (флип SmartConvert к языку towardLang).
    static func punct(_ s: String, pair: LayoutPair, towardLang: String) -> String {
        guard let p = oriented(pair, towardLang: towardLang) else { return s }
        return punct(s, pair: p)
    }

    /// Конвертирует текст из раскладки source в target
    static func convert(_ inputText: String, pair: LayoutPair?) -> String {
        // LTR-текст в NFD (декомпозированные ё/й/умляуты — типично из Finder/PDF)
        // сначала прекомпозируем: иначе bail по комбинирующим знакам ниже отказал бы
        // там, где 2.7.0 конвертировал. RTL не нормализуем (никуд, см. normalizedForInsert).
        let text = TextConverter.containsRTL(inputText)
            ? inputText : inputText.precomposedStringWithCanonicalMapping
        // Комбинирующие знаки (никуд/харакат): char-мап работает по графемным кластерам,
        // «буква+знак» в карте не находится и прошла бы насквозь при конверсии соседних
        // букв → полу-конвертированная смесь. Точность важнее полноты — не трогаем.
        if text.unicodeScalars.contains(where: { $0.properties.generalCategory == .nonspacingMark }) {
            rslog("DynamicKeyMapping: combining marks in text — bail")
            return inputText
        }
        guard let (source, target) = sources(pair) else {
            // Статический EN↔RU фолбэк — только когда языки круга ПОЛОЖИТЕЛЬНО en и ru.
            // Настроенный, но удалённый из системы источник — это НЕ «пара без иврита»: фолбэк
            // подменил бы целевой язык (ревью-находка, раунд 2). Честный отказ.
            guard ringIsStaticSafe() else {
                rslog("DynamicKeyMapping: pair unresolved and not en/ru — no static fallback")
                return inputText
            }
            rslog("DynamicKeyMapping: fallback to static mapping")
            return KeyMapping.convert(text)
        }

        let map = buildMap(from: source, to: target)

        if map.isEmpty {
            guard ringIsStaticSafe() else {
                rslog("DynamicKeyMapping: empty map, pair not en/ru — no static fallback")
                return inputText
            }
            rslog("DynamicKeyMapping: empty map, fallback to static")
            return KeyMapping.convert(text)
        }

        return String(text.map { map[$0] ?? $0 })
    }

    /// Двунаправленная карта пары: source→target И target→source слиты в одну. Латиница и
    /// кириллица — непересекающиеся ключи; на ОБЩИХ клавишах-знаках (напр. «.» = «ю» в одну
    /// сторону и «/» в другую) предпочитаем БУКВУ — флип в письменность важнее знака.
    private static func bidirectionalMap(_ pair: LayoutPair?) -> [Character: Character]? {
        guard let (source, target) = sources(pair) else { return nil }
        let forward = buildMap(from: source, to: target)
        let backward = buildMap(from: target, to: source)
        if forward.isEmpty && backward.isEmpty { return nil }
        var map = forward
        for (k, v) in backward {
            if let existing = map[k] {
                if !existing.isLetter && v.isLetter { map[k] = v }   // коллизия → буква побеждает
            } else {
                map[k] = v
            }
        }
        return map
    }

    /// issue #22 (A): «конвертировать по тексту» — переворачивает КАЖДЫЙ символ в его
    /// эквивалент другой раскладки, независимо от активной раскладки. Латиница→кириллица И
    /// кириллица→латиница за один проход (лечит mixed «ghtlkj d ьшчув»→«продолжение в …»).
    /// Комбинирующие знаки не трогаем (как в convert). Фолбэк — статическая пара en/ru.
    static func convertBidirectional(_ inputText: String, pair: LayoutPair?) -> String {
        let text = TextConverter.containsRTL(inputText)
            ? inputText : inputText.precomposedStringWithCanonicalMapping
        if text.unicodeScalars.contains(where: { $0.properties.generalCategory == .nonspacingMark }) {
            return inputText
        }
        if let map = bidirectionalMap(pair), !map.isEmpty {
            return String(text.map { map[$0] ?? $0 })
        }
        // Фолбэк: пара en/ru статической таблицей (обе стороны, буква уже побеждает — старт с enToRu).
        guard ringIsStaticSafe() else { return inputText }
        var map = KeyMapping.enToRu
        for (k, v) in KeyMapping.ruToEn where map[k] == nil { map[k] = v }
        return String(text.map { map[$0] ?? $0 })
    }

    /// Очистить кэш (при смене раскладок в настройках)
    static func clearCache() {
        tableCache.removeAll()
        mapCache.removeAll()
    }

    /// Статический EN↔RU фолбэк уместен, только когда круг — это ровно en и ru.
    /// Из неудачи резолва ID «безопасность» не выводится.
    private static func ringIsStaticSafe() -> Bool {
        LayoutSwitcher.ringLanguages().sorted() == ["en", "ru"]
    }

    /// Конвертирует набранные keycodes в строки исходной и целевой раскладок —
    /// для движка перепечатки (не читаем поле, не трогаем буфер обмена).
    /// nil — если раскладки не определились (тогда вызывающий падает на clipboard).
    static func convertKeys(_ keys: [TypedKey], pair: LayoutPair?) -> (original: String, converted: String)? {
        guard !keys.isEmpty else { return nil }
        // Удалёнка: символы проброшены через Screen Sharing (keyCode 0 + char). Конвертируем
        // по самому символу — направление RU↔EN определяет KeyMapping.convert по скрипту
        // (Cyrillic↔Latin), а не по раскладке локальной машины. Так офисный инстанс правильно
        // конвертит «руддщ»→«hello» независимо от того, какая раскладка активна на нём.
        if keys.allSatisfy({ $0.char != nil }) {
            let original = String(keys.compactMap { $0.char })
            return (original, KeyMapping.convert(original))
        }
        guard let (source, target) = sources(pair),
              let sourceData = layoutDataForSource(source),
              let targetData = layoutDataForSource(target) else {
            return nil
        }

        var original = "", converted = ""
        for k in keys {
            guard let sc = translateKeycode(k.keyCode, layoutData: sourceData, shift: k.shift, caps: k.caps),
                  let tc = translateKeycode(k.keyCode, layoutData: targetData, shift: k.shift, caps: k.caps) else {
                return nil
            }
            original.append(sc)
            converted.append(tc)
        }
        return (original, converted)
    }

    /// Что на самом деле стоит в поле после клавиш keys и spaces пробелов. Отличается от
    /// «клавиша = символ» на раскладках с мёртвыми клавишами (U.S. International: ' " ` ~ ^):
    /// «'» + пробел даёт один «'», «'» + «e» — «é». Украинские «є» и «'» стоят ровно там
    /// («має» = vf'), и стирание по числу клавиш съедало бы символ перед словом. Мёртвая
    /// клавиша в конце ещё не дописана, но в поле уже видна и стирается одним Backspace.
    /// nil — раскладка не определилась или текст проброшен удалёнкой.
    static func screenText(_ keys: [TypedKey], spaces: Int, layoutID: String) -> String? {
        guard !keys.contains(where: { $0.char != nil }),
              let data = LayoutSwitcher.source(layoutID).flatMap(layoutDataForSource) else { return nil }
        let space = TypedKey(keyCode: KC.space, shift: false, caps: false)
        var out = "", dead: UInt32 = 0, pending = false
        for k in keys + Array(repeating: space, count: spaces) {
            var mods: UInt32 = k.shift ? (UInt32(shiftKey >> 8) & 0xFF) : 0
            if k.caps { mods |= UInt32(alphaLock >> 8) & 0xFF }
            var chars = [UniChar](repeating: 0, count: 8)
            var length = 0
            let r = data.withUnsafeBytes { raw -> OSStatus in
                guard let ptr = raw.baseAddress?.assumingMemoryBound(to: UCKeyboardLayout.self) else { return -1 }
                return UCKeyTranslate(ptr, k.keyCode, UInt16(kUCKeyActionDown), mods, UInt32(LMGetKbdType()),
                                      0, &dead, chars.count, &length, &chars)
            }
            guard r == noErr else { return nil }
            out += String(utf16CodeUnits: chars, count: length)
            pending = length == 0 && dead != 0   // после вывода символа dead не обнуляется
        }
        if pending, let last = keys.last, let ch = translateKeycode(last.keyCode, layoutData: data, shift: last.shift, caps: last.caps) {
            out.append(ch)
        }
        return out
    }

    /// issue #24: восстанавливает как-НАБРАННУЮ строку из буфера строки (буквы → символ ТЕКУЩЕЙ
    /// раскладки, пробел-сентинел char==" " → пробел). Для перепечатки строки в терминале.
    /// nil — если раскладка/ключ не разрешились (тогда whole-line не делаем).
    static func lineString(from keys: [TypedKey]) -> String? {
        guard !keys.isEmpty else { return nil }
        // Удалёнка: все символы уже проброшены — берём их напрямую.
        if keys.allSatisfy({ $0.char != nil }) {
            return String(keys.compactMap { $0.char })
        }
        let layouts = LayoutSwitcher.installedLayouts()
        let currentID = LayoutSwitcher.currentLayoutID()
        guard let source = layouts.first(where: { LayoutSwitcher.sourceID($0) == currentID }),
              let sourceData = layoutDataForSource(source) else { return nil }
        var result = ""
        for k in keys {
            if let ch = k.char { result.append(ch); continue }   // пробел-сентинел / проброшенный
            // Скептик 3.2.0: dead-key раскладки (U.S. International): dead-key + база = 2 записи
            // буфера, но 1 символ на экране → backspace по числу символов переберёт. Такой буфер
            // ненадёжен для перепечатки — отказываемся (вызывающий падает на последнее слово).
            if isDeadKey(k.keyCode, layoutData: sourceData, shift: k.shift, caps: k.caps) { return nil }
            guard let sc = translateKeycode(k.keyCode, layoutData: sourceData, shift: k.shift, caps: k.caps) else {
                return nil
            }
            result.append(sc)
        }
        return result
    }

    /// true — клавиша является dead key в этой раскладке (композиция «мёртвая клавиша + база»),
    /// т.е. сама по себе символа не даёт, а копит состояние. UCKeyTranslate БЕЗ NoDeadKeys-маски:
    /// dead key возвращает length 0 и ненулевой deadKeyState.
    private static func isDeadKey(_ keycode: UInt16, layoutData: Data, shift: Bool, caps: Bool) -> Bool {
        var deadKeyState: UInt32 = 0
        var chars = [UniChar](repeating: 0, count: 4)
        var length = 0
        var mods: UInt32 = shift ? (UInt32(shiftKey >> 8) & 0xFF) : 0
        if caps { mods |= UInt32(alphaLock >> 8) & 0xFF }
        let r = layoutData.withUnsafeBytes { raw -> OSStatus in
            guard let ptr = raw.baseAddress?.assumingMemoryBound(to: UCKeyboardLayout.self) else { return -1 }
            return UCKeyTranslate(ptr, keycode, UInt16(kUCKeyActionDown), mods, UInt32(LMGetKbdType()),
                                  0 /* dead keys ВКЛючены */, &deadKeyState, chars.count, &length, &chars)
        }
        return r == noErr && length == 0 && deadKeyState != 0
    }

    // Авто-детект раскладок живёт в LayoutSwitcher (autoDetectID1/ID2).

    // MARK: - Private

    private static func layoutDataForSource(_ source: TISInputSource) -> Data? {
        guard let ptr = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData) else {
            return nil
        }
        let data = Unmanaged<CFData>.fromOpaque(ptr).takeUnretainedValue() as Data
        return data
    }

    private static func translateKeycode(_ keycode: UInt16, layoutData: Data, shift: Bool, caps: Bool = false) -> Character? {
        var deadKeyState: UInt32 = 0
        var chars = [UniChar](repeating: 0, count: 4)
        var length: Int = 0

        var modifierKeyState: UInt32 = shift ? (UInt32(shiftKey >> 8) & 0xFF) : 0
        if caps { modifierKeyState |= UInt32(alphaLock >> 8) & 0xFF }

        let result = layoutData.withUnsafeBytes { rawBuffer -> OSStatus in
            guard let ptr = rawBuffer.baseAddress?.assumingMemoryBound(to: UCKeyboardLayout.self) else {
                return -1
            }
            return UCKeyTranslate(
                ptr,
                keycode,
                UInt16(kUCKeyActionDown),
                modifierKeyState,
                UInt32(LMGetKbdType()),
                UInt32(kUCKeyTranslateNoDeadKeysMask),
                &deadKeyState,
                chars.count,
                &length,
                &chars
            )
        }

        guard result == noErr, length > 0 else { return nil }

        guard let scalar = UnicodeScalar(chars[0]) else { return nil }
        let char = Character(scalar)

        // Фильтруем контрольные символы
        if char.isNewline || char.asciiValue == 0 || chars[0] < 32 {
            return nil
        }

        return char
    }
}
