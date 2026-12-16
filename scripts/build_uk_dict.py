#!/usr/bin/env python3
"""Сборка встроенного украинского словаря (macos/Resources/uk.dict.deflate).

  python3 scripts/build_uk_dict.py --src DIR

В DIR должны лежать три файла:
  uk_full.txt             github.com/hermitdave/FrequencyWords, content/2018/uk (CC BY-SA 4.0)
  uk_UA.dic, uk_UA.aff    github.com/LibreOffice/dictionaries, uk_UA

Зачем свой словарь: украинский NSSpellChecker в macOS принимает любой набор букв («уйцшгщ»),
решать по нему, в той ли раскладке набрано слово, нельзя. Русский и английский системные
словари рабочие, для них встроенного файла нет.

В словарь входят:
  - все словоформы тех слов LibreOffice, у которых хоть одна форма есть в частотном списке
    субтитров. Сам список не годится: в нём много русских слов («что», «это») и опечаток;
  - все словоформы слов с апострофом («комп'ютер»): субтитры его теряют;
  - остальные слова LibreOffice до LEMMA_MAX букв, только в начальной форме.
Рядом кладём uk.common.deflate — только слова, встретившиеся в субтитрах не реже COMMON_MIN
раз. По нему разбирается неоднозначный конец слова: «lzre.» — это «дякую», а не «дяку.».
Полный набор словоформ (3,7 млн) занял бы в памяти больше 60 МБ.

Формат тот же, что у скачиваемых паков: слова в нижнем регистре по одному на строку,
отсортированы по байтам UTF-8, raw DEFLATE. Апостроф всегда '. Короче трёх букв слов нет:
двухбуквенные решает ShortWords.
"""
import argparse
import os
import re
import zlib

ROOT = os.path.abspath(os.path.join(os.path.dirname(__file__), ".."))
LEMMA_MAX = 10
COMMON_MIN = 10
EXTRA = {"розкладка"}   # слов нет в субтитрах, а в программе для раскладок нужны все формы
WORD = re.compile(r"^[абвгґдеєжзиіїйклмнопрстуфхцчшщьюя]+(?:'[абвгґдеєжзиіїйклмнопрстуфхцчшщьюя]+)*$")


def normalize(w):
    return w.lower().replace("ʼ", "'").replace("’", "'").replace("`", "'")


def frequent_words(path):
    """Слово → сколько раз встретилось."""
    out = {}
    with open(path, encoding="utf-8") as f:
        for line in f:
            parts = line.split()
            if len(parts) != 2:
                continue
            w = normalize(parts[0])
            if len(w) >= 3 and WORD.match(w):
                out[w] = out.get(w, 0) + int(parts[1])
    return out


def suffix_rules(path):
    """Флаг → [(срезать, добавить, условие)]. В uk_UA.aff есть только суффиксы."""
    rules = {}
    with open(path, encoding="utf-8") as f:
        for line in f:
            p = line.split()
            if p[:1] == ["PFX"]:
                raise SystemExit("в uk_UA.aff появились префиксы, разбор нужно дополнить")
            if len(p) < 5 or p[0] != "SFX":
                continue
            strip = "" if p[2] == "0" else p[2]
            add = p[3].split("/")[0]
            add = "" if add == "0" else add
            cond = None if p[4] == "." else re.compile(p[4] + "$")
            rules.setdefault(p[1], []).append((strip, add, cond))
    return rules


def entries(dic_path, rules):
    """Для каждого слова словаря LibreOffice: (начальная форма, множество словоформ)."""
    with open(dic_path, encoding="utf-8") as f:
        next(f)
        for line in f:
            entry = line.split()
            if not entry or entry[0].startswith("+"):
                continue
            stem, _, flags = entry[0].partition("/")
            if len(stem) > 1 and stem.isupper():
                continue   # аббревиатуры
            forms = {normalize(stem)}
            for flag in flags:
                for strip, add, cond in rules.get(flag, ()):
                    if stem.endswith(strip) and not (cond and not cond.search(stem)):
                        forms.add(normalize(stem[:len(stem) - len(strip)] + add))
            yield normalize(stem), forms


def save(path, words):
    text = ("\n".join(sorted(words, key=lambda w: w.encode("utf-8"))) + "\n").encode("utf-8")
    comp = zlib.compressobj(9, zlib.DEFLATED, -15)
    blob = comp.compress(text) + comp.flush()
    with open(path, "wb") as f:
        f.write(blob)
    print(f"{os.path.basename(path)}: {len(words)} слов, {len(text) // 1024} КБ → {len(blob) // 1024} КБ")


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--src", required=True)
    ap.add_argument("--out", default=os.path.join(ROOT, "macos", "Resources"))
    args = ap.parse_args()

    wanted = frequent_words(os.path.join(args.src, "uk_full.txt"))
    rules = suffix_rules(os.path.join(args.src, "uk_UA.aff"))
    words = set()
    for lemma, forms in entries(os.path.join(args.src, "uk_UA.dic"), rules):
        if "'" in lemma or lemma in EXTRA or any(f in wanted for f in forms):
            words |= forms
        elif len(lemma) <= LEMMA_MAX:
            words.add(lemma)
    words = {w for w in words if len(w) >= 3 and WORD.match(w)}
    os.makedirs(args.out, exist_ok=True)
    save(os.path.join(args.out, "uk.dict.deflate"), words)
    save(os.path.join(args.out, "uk.common.deflate"), {w for w in words if wanted.get(w, 0) >= COMMON_MIN})


if __name__ == "__main__":
    main()
