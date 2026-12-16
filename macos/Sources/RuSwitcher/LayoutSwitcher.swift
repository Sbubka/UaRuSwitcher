import Carbon
import Foundation

/// Направление конверсии: из какой раскладки в какую (ID источников ввода).
struct LayoutPair: Equatable, Sendable {
    let sourceID: String
    let targetID: String
}

/// Письменность раскладки — по языку, а не по символам.
enum LayoutScript: Equatable, Sendable { case latin, cyrillic, other }

/// Управление раскладками через TIS API
enum LayoutSwitcher {
    /// Кэш списка раскладок: авто-путь дёргает TISCreateInputSourceList по 3–4 раза на
    /// каждый пробел (круг раскладок, языки, переключение), а
    /// список меняется только при добавлении/удалении раскладки в системе. Инвалидация —
    /// по распределённому уведомлению TIS (см. installObserverIfNeeded).
    nonisolated(unsafe) private static var cachedLayouts: [TISInputSource]?
    /// Кэш языка по sourceID: для сторонних раскладок languageCode гоняет UCKeyTranslate-пробы.
    /// nil кодируем пустой строкой, чтобы не пере-пробовать безъязыкие раскладки.
    nonisolated(unsafe) private static var languageCache: [String: String] = [:]
    private static let cacheLock = NSLock()
    nonisolated(unsafe) private static var observerInstalled = false

    private static func installObserverIfNeeded() {
        // Вызывается только под cacheLock (из installedLayouts) — гонки на флаге нет.
        guard !observerInstalled else { return }
        observerInstalled = true
        let name = Notification.Name(kTISNotifyEnabledKeyboardInputSourcesChanged as String)
        _ = DistributedNotificationCenter.default().addObserver(forName: name, object: nil, queue: nil) { _ in
            cacheLock.lock()
            cachedLayouts = nil
            languageCache.removeAll()
            cacheLock.unlock()
            DynamicKeyMapping.clearCache()   // данные раскладки могли смениться вместе со списком
        }
    }

    /// Возвращает ID текущей раскладки
    static func currentLayoutID() -> String {
        guard let source = TISCopyCurrentKeyboardInputSource()?.takeRetainedValue() else {
            return ""
        }
        return sourceID(source)
    }

    /// Код языка ТЕКУЩЕЙ раскладки (BCP-47, например "ru"/"en"). nil если недоступен.
    /// Надёжнее парсинга ID: тот же признак, что использует сама ОС.
    static func currentLanguageCode() -> String? {
        guard let source = TISCopyCurrentKeyboardInputSource()?.takeRetainedValue() else {
            return nil
        }
        return languageCode(source)
    }

    // MARK: - Круг раскладок

    /// Значение layout3ID «третьей раскладки нет».
    static let noLayout = "none"

    /// Раскладки, с которыми работает программа, в порядке круга: 1 → 2 → 3. Только те, что
    /// включены в системе.
    static func ring() -> [String] {
        let settings = SettingsManager.shared
        let sources = installedLayouts()
        let id1 = settings.layout1ID.isEmpty ? autoDetectID1(from: sources) : settings.layout1ID
        let id2 = settings.layout2ID.isEmpty ? autoDetectID2(from: sources) : settings.layout2ID
        let id3 = settings.layout3ID.isEmpty ? autoDetectID3(from: sources, id1: id1, id2: id2) : settings.layout3ID
        let installed = Set(sources.map(sourceID))
        var out: [String] = []
        for id in [id1, id2, id3] where installed.contains(id) && !out.contains(id) { out.append(id) }
        return out
    }

    /// Языки круга (двухбуквенные коды).
    static func ringLanguages() -> [String] { ring().compactMap(language(of:)) }

    /// Двухбуквенный код языка раскладки по её ID.
    static func language(of id: String) -> String? {
        source(id).flatMap(languageCode).map { String($0.lowercased().prefix(2)) }
    }

    static func source(_ id: String) -> TISInputSource? {
        installedLayouts().first { sourceID($0) == id }
    }

    static func script(of id: String) -> LayoutScript {
        guard let lang = language(of: id) else { return .other }
        return SmartConvert.isCyrillicLang(lang) ? .cyrillic : (SmartConvert.isLatinLang(lang) ? .latin : .other)
    }

    /// Недавно использованные раскладки, свежие первыми: когда слово подходит и русскому, и
    /// украинскому, берём язык, на котором писали последним.
    nonisolated(unsafe) private static var recent: [String] = []

    static func noteUsed(_ id: String) {
        guard !id.isEmpty, recent.first != id else { return }
        recent.removeAll { $0 == id }
        recent.insert(id, at: 0)
    }

    /// Куда можно конвертировать из раскладки id, лучшие первыми: сначала другая
    /// письменность (en → ru/uk, а не ru → uk), внутри — недавние, потом порядок круга.
    static func targets(from id: String) -> [String] {
        orderTargets(from: id, ring: ring(), recent: recent, script: script(of:))
    }

    static func orderTargets(from id: String, ring: [String], recent: [String],
                             script: (String) -> LayoutScript) -> [String] {
        guard ring.contains(id) else { return ring }   // чужая раскладка — просто по кругу с первой
        let own = script(id)
        func rank(_ t: String) -> (Int, Int, Int) {
            (script(t) == own ? 1 : 0, recent.firstIndex(of: t) ?? Int.max, ring.firstIndex(of: t) ?? Int.max)
        }
        return ring.filter { $0 != id }.sorted { rank($0) < rank($1) }
    }

    /// Текущая раскладка → target; без target — самая подходящая (targets).
    static func currentPair(to target: String? = nil) -> LayoutPair? {
        let current = currentLayoutID()
        guard !current.isEmpty, let t = target ?? targets(from: current).first else { return nil }
        return LayoutPair(sourceID: current, targetID: t)
    }

    /// Следующая раскладка круга: 1 → 2 → 3 → 1.
    static func nextInRing(after id: String) -> String? {
        let r = ring()
        guard let i = r.firstIndex(of: id) else { return r.first }
        return r[(i + 1) % r.count]
    }

    /// Переключает на конкретную раскладку по точному ID
    static func switchTo(layoutID: String) {
        let sources = installedLayouts()
        if let target = sources.first(where: { sourceID($0) == layoutID }) {
            select(target)
        }
    }

    /// issue #19: выбирает источник, вызывая TISEnableInputSource ТОЛЬКО если он
    /// реально выключен. На сторонних раскладках (напр. «Ilya Birman Typography»)
    /// enable уже включённого источника даёт системный запрос безопасности на КАЖДОЕ
    /// переключение. Наш `installedLayouts()` через TISCreateInputSourceList(_, false)
    /// и так отдаёт только включённые источники, так что обычно enable не нужен вовсе.
    private static func select(_ source: TISInputSource) {
        if let ptr = TISGetInputSourceProperty(source, kTISPropertyInputSourceIsEnabled),
           Unmanaged<CFBoolean>.fromOpaque(ptr).takeUnretainedValue() != kCFBooleanTrue {
            TISEnableInputSource(source)
        }
        TISSelectInputSource(source)
    }

    /// Все установленные раскладки (кэш; инвалидация по уведомлению TIS)
    static func installedLayouts() -> [TISInputSource] {
        cacheLock.lock()
        defer { cacheLock.unlock() }
        installObserverIfNeeded()
        if let cached = cachedLayouts { return cached }

        let conditions: CFDictionary = [
            kTISPropertyInputSourceCategory as String: kTISCategoryKeyboardInputSource as Any,
            kTISPropertyInputSourceIsSelectCapable as String: true as Any,
        ] as CFDictionary

        guard let list = TISCreateInputSourceList(conditions, false)?.takeRetainedValue() as? [TISInputSource] else {
            return []   // сбой не кэшируем — следующий вызов попробует снова
        }
        cachedLayouts = list
        return list
    }

    /// ID раскладки (например "com.apple.keylayout.Russian")
    static func sourceID(_ source: TISInputSource) -> String {
        guard let ptr = TISGetInputSourceProperty(source, kTISPropertyInputSourceID) else {
            return ""
        }
        return Unmanaged<CFString>.fromOpaque(ptr).takeUnretainedValue() as String
    }

    /// Локализованное имя раскладки (например "Русская")
    static func sourceName(_ source: TISInputSource) -> String {
        guard let ptr = TISGetInputSourceProperty(source, kTISPropertyLocalizedName) else {
            return sourceID(source)
        }
        return Unmanaged<CFString>.fromOpaque(ptr).takeUnretainedValue() as String
    }

    /// Код языка раскладки (BCP-47, например "ru", "en").
    /// Стандартные раскладки Apple отдают конкретный код первым в kTISPropertyInputSourceLanguages
    /// ("ru"/"uk"/"en"…). Сторонние `.keylayout` (Ilya Birman и др.) НЕ декларируют язык — macOS
    /// отдаёт пустую строку первой и мусорный список дальше (проверено: ["", "af", …]), из-за чего
    /// флаг/авто/каретка ломались (#18). Поэтому при пустых метаданных определяем язык по РЕАЛЬНОМУ
    /// выводу раскладки (UCKeyTranslate → скрипт → язык).
    static func languageCode(_ source: TISInputSource) -> String? {
        let id = sourceID(source)
        cacheLock.lock()
        if let cached = languageCache[id] {
            cacheLock.unlock()
            return cached.isEmpty ? nil : cached
        }
        cacheLock.unlock()

        let result: String?
        if let ptr = TISGetInputSourceProperty(source, kTISPropertyInputSourceLanguages),
           let langs = Unmanaged<CFArray>.fromOpaque(ptr).takeUnretainedValue() as? [String],
           let first = langs.first, !first.isEmpty {
            result = first                     // стандартная раскладка: конкретный язык из метаданных
        } else {
            result = scriptLanguage(source)    // сторонняя: определяем по выводу
        }

        cacheLock.lock()
        languageCache[id] = result ?? ""
        cacheLock.unlock()
        return result
    }

    /// Язык по СКРИПТУ реального вывода раскладки (для сторонних раскладок без метаданных).
    /// Пробуем несколько буквенных клавиш домашнего ряда, берём скрипт первого буквенного глифа.
    static func scriptLanguage(_ source: TISInputSource) -> String? {
        guard let dp = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData) else {
            return nil
        }
        let data = Unmanaged<CFData>.fromOpaque(dp).takeUnretainedValue() as Data
        // keycodes домашнего ряда QWERTY: a s d f j k l — буквы почти в любой раскладке
        for keyCode: UInt16 in [0, 1, 2, 3, 38, 40, 37] {
            guard let ch = translate(data, keyCode: keyCode)?.unicodeScalars.first, ch.properties.isAlphabetic else { continue }
            switch ch.value {
            case 0x0400...0x04FF: return "ru"   // кириллица (конкретика ru/uk/be недоступна без метаданных — берём ru как самый частый)
            case 0x0041...0x005A, 0x0061...0x007A: return "en"  // латиница
            case 0x0590...0x05FF: return "he"   // иврит
            case 0x0370...0x03FF: return "el"   // греческий
            case 0x0530...0x058F: return "hy"   // армянский
            case 0x10A0...0x10FF: return "ka"   // грузинский
            case 0x0600...0x06FF: return "ar"   // арабский
            default: continue
            }
        }
        return nil
    }

    /// Один символ, который печатает раскладка для keyCode (без мёртвых клавиш, без модификаторов).
    private static func translate(_ layoutData: Data, keyCode: UInt16) -> String? {
        var deadState: UInt32 = 0
        var len = 0
        var chars = [UniChar](repeating: 0, count: 4)
        let status = layoutData.withUnsafeBytes { raw -> OSStatus in
            guard let kl = raw.bindMemory(to: UCKeyboardLayout.self).baseAddress else { return -1 }
            return UCKeyTranslate(kl, keyCode, UInt16(kUCKeyActionDown), 0, UInt32(LMGetKbdType()),
                                  OptionBits(kUCKeyTranslateNoDeadKeysBit), &deadState, chars.count, &len, &chars)
        }
        guard status == noErr, len > 0 else { return nil }
        return String(utf16CodeUnits: chars, count: len)
    }

    /// Коды языков раскладок пары (для авто-детекта раскладки).
    static func languages(of pair: LayoutPair) -> (current: String, opposite: String)? {
        guard let s = source(pair.sourceID), let t = source(pair.targetID),
              let a = languageCode(s), let b = languageCode(t) else { return nil }
        return (a, b)
    }

    /// Есть ли в круге иврит: стрелочная селекция и правки текста с ним не работают.
    static func ringHasHebrew() -> Bool { ringLanguages().contains { LayoutDetector.isHebrew($0) } }

    /// Имя раскладки 1 или 2 из пары (как в системе: «ABC», «Русская»), nil если не найдена.
    static func pairLayoutName(_ n: Int) -> String? {
        let settings = SettingsManager.shared
        let sources = installedLayouts()
        let id = n == 1
            ? (settings.layout1ID.isEmpty ? autoDetectID1(from: sources) : settings.layout1ID)
            : (settings.layout2ID.isEmpty ? autoDetectID2(from: sources) : settings.layout2ID)
        return sources.first(where: { sourceID($0) == id }).map(sourceName)
    }

    /// Языки пары раскладок, между которыми конвертируем (двухбуквенные коды).
    static func pairLanguages() -> [String] {
        let settings = SettingsManager.shared
        let sources = installedLayouts()
        let id1 = settings.layout1ID.isEmpty ? autoDetectID1(from: sources) : settings.layout1ID
        let id2 = settings.layout2ID.isEmpty ? autoDetectID2(from: sources) : settings.layout2ID
        return [id1, id2].compactMap { id in
            sources.first(where: { sourceID($0) == id }).flatMap { languageCode($0) }.map { String($0.lowercased().prefix(2)) }
        }
    }

    // MARK: - Auto-detect

    /// Авто-определение «английской» (латинской) раскладки (используется и из DynamicKeyMapping).
    static func autoDetectID1(from sources: [TISInputSource]) -> String {
        // По ЯЗЫКУ (теперь надёжно и для сторонних раскладок — см. languageCode/scriptLanguage).
        if let en = sources.first(where: { languageCode($0) == "en" }) {
            return sourceID(en)
        }
        // Фолбэк на подстроку ID (вдруг язык не определился вовсе).
        for source in sources {
            let id = sourceID(source)
            if id.contains("ABC") || id.contains("US") || id.contains("British") {
                return id
            }
        }
        return sources.first.map { sourceID($0) } ?? ""
    }

    /// Авто-определение второй (не-английской) раскладки.
    static func autoDetectID2(from sources: [TISInputSource]) -> String {
        let id1 = autoDetectID1(from: sources)
        // Ищем вторую (не английскую)
        for source in sources {
            let id = sourceID(source)
            if id != id1 {
                return id
            }
        }
        return ""
    }

    /// Авто-определение третьей раскладки: первая, чей язык не занят раскладками 1 и 2.
    /// Методы ввода без таблицы клавиш (пиньинь) не берём: конвертировать по ним нечего.
    static func autoDetectID3(from sources: [TISInputSource], id1: String, id2: String) -> String {
        func lang(_ s: TISInputSource) -> String? { languageCode(s).map { String($0.lowercased().prefix(2)) } }
        let taken = Set(sources.filter { [id1, id2].contains(sourceID($0)) }.compactMap(lang))
        return sources.first { s in
            guard let l = lang(s), !taken.contains(l) else { return false }
            return TISGetInputSourceProperty(s, kTISPropertyUnicodeKeyLayoutData) != nil
        }.map(sourceID) ?? ""
    }
}
