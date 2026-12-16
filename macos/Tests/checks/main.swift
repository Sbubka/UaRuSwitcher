import CoreGraphics
import Foundation

BundledDict.directory = URL(fileURLWithPath: CommandLine.arguments[1])
var failed = 0, passed = 0
@MainActor func check<T: Equatable>(_ name: String, _ got: T, _ want: T) {
    if got == want { passed += 1 } else { failed += 1; print("✗ \(name): получено \(got), ожидалось \(want)") }
}

@MainActor func layout(_ lang: String) -> String {
    for s in LayoutSwitcher.installedLayouts() where LayoutSwitcher.languageCode(s)?.prefix(2) == lang[...] {
        return LayoutSwitcher.sourceID(s)
    }
    print("нет раскладки \(lang) — включите её в системе"); exit(2)
}
let en = layout("en"), ru = layout("ru"), uk = layout("uk")
UserDefaults.standard.register(defaults: ["com.ruswitcher.layout1ID": ru, "com.ruswitcher.layout2ID": en])
let name = [en: "en", ru: "ru", uk: "uk"]
let enIsIntl = en.contains("USInternational")

/// Клавиши, которыми word набирается в раскладке id.
@MainActor func keys(_ word: String, _ id: String) -> [TypedKey] {
    word.map { ch in
        for shift in [false, true] {
            for code in UInt16(0)...50 {
                if let p = DynamicKeyMapping.convertKeys([TypedKey(keyCode: code, shift: shift, caps: false)],
                                                         pair: LayoutPair(sourceID: id, targetID: id)), p.original == String(ch) {
                    return TypedKey(keyCode: code, shift: shift, caps: false)
                }
            }
        }
        fatalError("«\(ch)» не набрать в \(name[id]!)")
    }
}
@MainActor func text(_ k: [TypedKey], _ id: String) -> String {
    DynamicKeyMapping.convertKeys(k, pair: LayoutPair(sourceID: id, targetID: id))!.original
}
/// Что сделает автоконверсия: слово want-языка intended, набранное в раскладке active.
@MainActor func auto(_ intended: String, _ lang: String, typedIn active: String) -> String {
    let k = keys(intended, lang)
    let targets = LayoutSwitcher.targets(from: active)
    let pairs = targets.map { DynamicKeyMapping.convertKeys(k, pair: LayoutPair(sourceID: active, targetID: $0))! }
    let plans = zip(targets, pairs).map { t, p in
        LayoutDetector.plan(typed: p.original, converted: p.converted, canSplit: true,
                            currentLang: name[active]!, otherLang: name[t]!, capsLock: false)
    }
    guard let (i, core) = LayoutDetector.pickTarget(plans) else { return "—" }
    let tail = DynamicKeyMapping.punct(String(pairs[i].original.dropFirst(core)), pair: LayoutPair(sourceID: active, targetID: targets[i]))
    return name[targets[i]]! + ":" + pairs[i].converted.prefix(core) + tail
}
@MainActor func cycle(_ typed: [TypedKey], _ active: String) -> String {
    LayoutCycle.wordTargets(typed, from: active).map { "\(name[$0]!):\(text(typed, $0))" }.joined(separator: " ")
}
@MainActor func steps(_ s: String, _ active: String, _ mode: LayoutCycle.TextMode = .smart(forceSingle: false)) -> String {
    LayoutCycle.textSteps(s, mode: mode, current: active).map { "\(name[$0.layoutID!]!):\($0.text)" }.joined(separator: " | ")
}

// Круг
check("круг", LayoutSwitcher.ring(), [ru, en, uk])
check("дальше по кругу", [ru, en, uk].map { LayoutSwitcher.nextInRing(after: $0)! }, [en, uk, ru])
LayoutSwitcher.noteUsed(ru)
check("из en — последняя кириллица (ru)", LayoutSwitcher.targets(from: en), [ru, uk])
LayoutSwitcher.noteUsed(uk)
check("из en — последняя кириллица (uk)", LayoutSwitcher.targets(from: en), [uk, ru])
check("из uk — сначала en", LayoutSwitcher.targets(from: uk), [en, ru])

// Словарь
let loadStart = Date(); _ = BundledDict.pack(for: "uk"); let loadMs = Int(Date().timeIntervalSince(loadStart) * 1000)
check("апостроф любой", ["п'ять", "пʼять", "п’ять"].map { Dict.isValidWord($0, lang: "uk") }, [true, true, true])
check("мусор не слово", Dict.isValidWord("уйцшгщ", lang: "uk"), false)
check("русское не украинское", Dict.isValidWord("привет", lang: "uk"), false)

for last in [ru, uk] {   // результат не должен зависеть от последнего языка, если слово однозначно
    LayoutSwitcher.noteUsed(last)
    for w in ["привіт", "дякую", "їжа", "сьогодні", "працює", "має", "моє", "пʼять", "компʼютер", "що", "щоб", "це", "її", "Київ", "розкладку", "ґанок"] {
        check("en→uk", auto(w, uk, typedIn: en), "uk:" + w)
    }
    for w in ["привет", "это", "когда", "ещё", "работать", "сейчас", "объект", "быть", "здесь"] {
        check("en→ru", auto(w, ru, typedIn: en), "ru:" + w)
    }
    for w in ["hello", "what", "keyboard", "switch", "is", "don't"] {
        if w != "don't" { check("ru→en", auto(w, en, typedIn: ru), "en:" + w) }
        check("uk→en", auto(w, en, typedIn: uk), "en:" + w)
    }
    for w in ["привіт", "їжа", "сьогодні", "ці", "її"] { check("ru→uk", auto(w, uk, typedIn: ru), "uk:" + w) }
    for w in ["это", "мы", "вы", "объект", "привычка"] { check("uk→ru", auto(w, ru, typedIn: uk), "ru:" + w) }
    // Верно набранное не трогаем
    for w in ["hello", "don't", "keyboard", "it's", "of", "router", "github", "mikrotik", "nginx"] { check("en верно", auto(w, en, typedIn: en), "—") }
    for w in ["привет", "это", "сын", "дым", "быстро", "сыч", "мова", "выкл", "крыма", "спасибо,"] { check("ru верно", auto(w, ru, typedIn: ru), "—") }
    for w in ["привіт", "дім", "січ", "мова", "має", "пʼять", "її", "ті", "сіни", "дякую."] { check("uk верно", auto(w, uk, typedIn: uk), "—") }
}
// Слово есть в обоих языках — решает последний язык
LayoutSwitcher.noteUsed(ru); check("ты/ті после ru", auto("ты", ru, typedIn: en), "ru:ты"); check("де/lt", auto("де", uk, typedIn: en), "uk:де"); check("мова после ru", auto("мова", uk, typedIn: en), "ru:мова")
check("дым/дім после ru", auto("дым", ru, typedIn: en), "ru:дым")
LayoutSwitcher.noteUsed(uk); check("мова после uk", auto("мова", uk, typedIn: en), "uk:мова")
check("дым/дім после uk", auto("дым", ru, typedIn: en), "uk:дім")
check("запятая", auto("привіт,", uk, typedIn: en).hasPrefix("uk:привіт"), true)

// Круг по нажатиям: лучший вариант первым, все три языка
for last in [ru, uk] {
    LayoutSwitcher.noteUsed(last)
    check("круг ghbdsn", cycle(keys("привіт", uk), en), "uk:привіт ru:привыт")
    check("круг 'nj", cycle(keys("это", ru), en), "ru:это uk:єто")
    check("круг руддщ", cycle(keys("hello", en), ru), "en:hello uk:руддщ")
    check("круг привыт в ru", cycle(keys("привіт", uk), ru), "uk:привіт en:ghbdsn")
    check("круг верного мова", cycle(keys("мова", uk), ru), "en:vjdf uk:мова")
}

// Выделение
check("выделение uk", steps("ghbdsn lzre.", en), "en:ghbdsn lzre. | uk:привіт дякую | ru:привыт дякую")
check("выделение ru", steps("ghbdtn rfr ltkf", en), "en:ghbdtn rfr ltkf | ru:привет как дела | uk:привет как дела")
check("выделение привыт", steps("привыт друже", ru).hasPrefix("ru:привыт друже | uk:привіт друже"), true)
check("выделение кириллицы при en", steps("руддщ", en).hasPrefix("ru:руддщ | en:hello") || steps("руддщ", en).hasPrefix("uk:руддщ | en:hello"), true)
check("верный текст целиком", steps("привіт world", uk, .smart(forceSingle: false)), "")

// Что реально в поле: мёртвые клавиши U.S. International
if enIsIntl {
    check("має+пробел", DynamicKeyMapping.screenText(keys("має", uk), spaces: 1, layoutID: en), "vf'")
    check("має без пробела", DynamicKeyMapping.screenText(keys("має", uk), spaces: 0, layoutID: en), "vf'")
    check("має+2 пробела", DynamicKeyMapping.screenText(keys("має", uk), spaces: 2, layoutID: en), "vf' ")
    check("єдність", DynamicKeyMapping.screenText(keys("єдність", uk), spaces: 1, layoutID: en), "'lyscnm ")
    check("єу → é", DynamicKeyMapping.screenText(keys("єу", uk), spaces: 0, layoutID: en), "é")
}
check("привіт+пробел", DynamicKeyMapping.screenText(keys("привіт", uk), spaces: 1, layoutID: uk), "привіт ")

// Ручная смена раскладки
let t0 = Date(timeIntervalSince1970: 1000)
@MainActor func at(_ s: Double) -> Date { t0.addingTimeInterval(s) }
var lock = ManualLayoutLock()
lock.observe(en, secureInput: false, now: at(0)); check("старт — не ручная", lock.blocksAuto(in: en), false)
lock.observe(uk, secureInput: false, now: at(5)); check("системное сочетание — ручная", lock.blocksAuto(in: uk), true)
lock.observe(uk, secureInput: false, now: at(60)); check("держится", lock.blocksAuto(in: uk), true)
lock.appActivated(now: at(70)); check("другое приложение снимает", lock.blocksAuto(in: uk), false)
lock.observe(en, secureInput: false, now: at(70.2)); check("подстановка при смене окна — не ручная", lock.blocksAuto(in: en), false)
lock.observe(en, secureInput: false, now: at(75)); check("и позже тоже", lock.blocksAuto(in: en), false)
lock.programSwitched(to: uk, now: at(80)); lock.observe(en, secureInput: false, now: at(80.1)); lock.observe(uk, secureInput: false, now: at(80.3))
check("автоконверсия — не ручная", lock.blocksAuto(in: uk), false)
lock.observe(ru, secureInput: false, now: at(82)); check("после неё вручную", lock.blocksAuto(in: ru), true)
lock.programSwitched(to: en, now: at(90)); lock.userSwitched(to: ru, now: at(91)); check("триггер — ручная", lock.blocksAuto(in: ru), true)
lock.observe(en, secureInput: true, now: at(95)); check("поле пароля — не ручная", lock.blocksAuto(in: en), false)

// Триггер Home
let fn: CGEventFlags = .maskSecondaryFn   // у Home этот бит стоит всегда
let monitor = KeyboardMonitor()
monitor.triggerConfig = .parse(key: "option", rightOnly: false, doubleTap: false)
func typeWord() { for k in [5, 4, 11] as [UInt16] { monitor.handleKeyDown(keyCode: k, flags: []) } }
typeWord()
check("триггер Option — Home обычная", monitor.holdConvertKey(keyCode: KC.home, flags: fn, autorepeat: false), false)
monitor.triggerConfig = .parse(key: "home", rightOnly: false, doubleTap: false)
check("триггер Home — Option не срабатывает", monitor.triggerConfig.isHome, true)
check("Home съедена", monitor.holdConvertKey(keyCode: KC.home, flags: fn, autorepeat: false), true)
check("слово в буфере цело", monitor.currentWordKeys.count, 3)
check("повтор Home съеден", monitor.holdConvertKey(keyCode: KC.home, flags: fn, autorepeat: true), true)
check("отпускание съедено", monitor.swallowHeldKeyUp(KC.home), true)
check("чужой повтор не наш", monitor.holdConvertKey(keyCode: KC.home, flags: fn, autorepeat: true), false)
for (n, m) in [("⇧", CGEventFlags.maskShift), ("⌘", .maskCommand), ("⌥", .maskAlternate), ("⌃", .maskControl)] {
    check("\(n)+Home обычная", monitor.holdConvertKey(keyCode: KC.home, flags: [fn, m], autorepeat: false), false)
}
check("End не трогаем", monitor.holdConvertKey(keyCode: 119, flags: fn, autorepeat: false), false)
check("и отпускание тоже", monitor.swallowHeldKeyUp(KC.home), false)

// Включение автоконверсии без единой клавиши включает пробел
let sm = SettingsManager.shared
let autoKeys = ["com.ruswitcher.autoConvert", "com.ruswitcher.wordEnd.space"]
sm.wordEndOnSpace = false; sm.autoConvert = true; check("пробел включился", sm.wordEndOnSpace, true)
sm.wordEndOnSpace = false; check("снять можно", sm.wordEndOnSpace, false)
autoKeys.forEach { UserDefaults.standard.removeObject(forKey: $0) }

// Пример из жалобы: английский текст в русской раскладке
for w in ["on", "the", "english"] { check("\(w) в ru", auto(w, en, typedIn: ru), "en:\(w)") }
for w in ["on", "the", "new", "let", "english"] { check("\(w) в uk", auto(w, en, typedIn: uk), "en:\(w)") }

print("словарь загружен за \(loadMs) мс")
print("\(passed) прошло, \(failed) нет")
exit(failed == 0 ? 0 : 1)
