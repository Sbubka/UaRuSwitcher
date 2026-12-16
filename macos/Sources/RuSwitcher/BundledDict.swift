import Foundation

/// Украинский словарь из сборки приложения (Resources/uk.dict.deflate, собирает
/// scripts/build_uk_dict.py). Системный украинский NSSpellChecker принимает любой набор букв
/// («уйцшгщ»), поэтому для украинского решает только этот словарь. Нет файла — украинский
/// для автоконверсии считается языком без словаря, ручное переключение работает.
@MainActor
enum BundledDict {
    /// Редкие словоформы, чьи клавиши — частые английские слова: the, new, let. Считай мы их
    /// словами, английский текст в украинской раскладке спотыкался бы на каждом артикле.
    /// «рук», «руку», «Іру» (her, here, she) — обычные слова, их не трогаем.
    private static let shadowedByEnglish: Set<String> = ["еру", "туц", "дуе"]

    static let languages: Set<String> = ["uk"]

    /// Откуда брать файлы; стенд подставляет каталог репозитория.
    static var directory: URL? = Bundle.main.resourceURL

    private static var loaded: [String: WordPack] = [:]
    private static var absent: Set<String> = []

    /// Решает ли по этому языку встроенный словарь (а не системный).
    static func covers(_ lang: String) -> Bool { languages.contains(String(lang.prefix(2))) }

    static func pack(for lang: String) -> WordPack? { load("\(lang.prefix(2)).dict", lang) }

    /// Есть ли слово в словаре. Пунктуация по краям не мешает (как у NSSpellChecker),
    /// апостроф приводится к '.
    static func contains(_ word: String, lang: String) -> Bool {
        if lang.hasPrefix("uk"), shadowedByEnglish.contains(normalized(word)) { return false }
        return pack(for: lang)?.contains(normalized(word)) == true
    }

    /// Слово не просто есть в словаре, а часто встречается.
    static func isCommon(_ word: String, lang: String) -> Bool {
        load("\(lang.prefix(2)).common", lang)?.contains(normalized(word)) == true
    }

    private static func load(_ name: String, _ lang: String) -> WordPack? {
        guard covers(lang) else { return nil }
        if let p = loaded[name] { return p }
        if absent.contains(name) { return nil }
        guard let url = directory?.appendingPathComponent("\(name).deflate"),
              let blob = try? Data(contentsOf: url),
              let plain = FrequencyPacks.inflate(blob, limit: 16 << 20),
              let pack = WordPack(data: plain) else {
            rslog("bundled dict: \(name) not available")
            absent.insert(name)
            return nil
        }
        loaded[name] = pack
        return pack
    }

    private static func normalized(_ word: String) -> String {
        var chars = Array(word.lowercased())
        while let f = chars.first, !f.isLetter { chars.removeFirst() }
        while let l = chars.last, !l.isLetter { chars.removeLast() }
        return String(chars.map { $0 == "’" || $0 == "ʼ" ? "'" : $0 })
    }
}
