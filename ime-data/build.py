#!/usr/bin/env python3
"""Builds the Zhuyin dictionary for the Sage keyboard from McBopomofo's data (MIT, src/LICENSE.txt).

out/zhuyin.dict  sorted (bytewise) lines  "<syllables joined by space>\t<word>:<count> <word>:<count> ..."
out/assoc.dict   sorted lines             "<first char>\t<phrase> <phrase> ..."  (most frequent first, ≤ 24)
The Sage binary-searches both files on disk, so nothing big is loaded into KOReader's memory."""
import collections
import math
import os
import re

HERE = os.path.dirname(os.path.abspath(__file__))
SRC = os.path.join(HERE, "src")
OUT = os.path.join(HERE, "out")
BOPO = re.compile(r"^[ㄅ-ㄩˊˇˋ˙]+$")


def occ():
    counts = {}
    with open(os.path.join(SRC, "phrase.occ"), encoding="utf-8") as f:
        for line in f:
            p = line.rstrip("\n").split(" ")
            if len(p) >= 2 and p[1].isdigit():
                counts[p[0]] = int(p[1])
    return counts


def excluded():
    ex = set()
    try:
        with open(os.path.join(SRC, "exclusion.txt"), encoding="utf-8") as f:
            for line in f:
                if line.startswith("#") or not line.strip():
                    continue
                p = line.split()
                if len(p) >= 2:
                    ex.add((p[0], " ".join(p[1:])))
    except OSError:
        pass
    return ex


def main():
    os.makedirs(OUT, exist_ok=True)
    try:
        import opencc
        s2t = opencc.OpenCC("s2t")
    except Exception:
        s2t = None
    counts = occ()
    ex = excluded()
    phrases = []  # (reading tuple, phrase)
    with open(os.path.join(SRC, "BPMFMappings.txt"), encoding="utf-8") as f:
        for line in f:
            p = line.split()
            if len(p) < 3:
                continue
            word, reading = p[0], tuple(p[1:])
            if len(reading) != len(word) or not all(BOPO.match(r) for r in reading):
                continue
            if (word, " ".join(reading)) in ex:
                continue
            phrases.append((reading, word))
    # how often each character is read each way inside phrases: decides the main reading of 行, 的, 了 ...
    mass = collections.defaultdict(float)
    for reading, word in phrases:
        c = counts.get(word, 0) + 1
        for ch, r in zip(word, reading):
            mass[(ch, r)] += c
    chars = collections.defaultdict(list)
    with open(os.path.join(SRC, "BPMFBase.txt"), encoding="utf-8") as f:
        for line in f:
            p = line.split()
            if len(p) < 2 or len(p[0]) != 1 or not BOPO.match(p[1]):
                continue
            klass = p[-1]
            if klass not in ("big5", "big5e", "big5-hkscs", "utf8"):
                continue
            # characters outside Big5 that are Simplified forms (这, 们) never belong in a Taiwan keyboard
            if klass == "utf8" and s2t and s2t.convert(p[0]) != p[0]:
                continue
            chars[p[0]].append((p[1], klass))
    entries = collections.defaultdict(dict)  # key -> {word: count}
    for ch, readings in chars.items():
        base = counts.get(ch, 0)
        if readings[0][1] == "utf8" and base == 0:
            continue  # rare characters outside Big5 nobody types
        total = sum(mass[(ch, r)] for r, _ in readings) + len(readings)
        for r, _ in readings:
            share = (mass[(ch, r)] + 1) / total if len(readings) > 1 else 1.0
            entries[r][ch] = max(entries[r].get(ch, 0), int(base * share) + 1)
    for reading, word in phrases:
        key = " ".join(reading)
        entries[key][word] = max(entries[key].get(word, 0), counts.get(word, 0) + 1)
    lines = []
    for key, words in entries.items():
        ranked = sorted(words.items(), key=lambda kv: -kv[1])[:60]
        lines.append((key.encode("utf-8"), key + "\t" + " ".join("%s:%d" % (w, c) for w, c in ranked)))
    lines.sort(key=lambda x: x[0])
    with open(os.path.join(OUT, "zhuyin.dict"), "w", encoding="utf-8") as f:
        for _, line in lines:
            f.write(line + "\n")
    assoc = collections.defaultdict(list)
    for reading, word in phrases:
        if len(word) >= 2:
            assoc[word[0]].append((counts.get(word, 0), word))
    alines = []
    for ch, ws in assoc.items():
        seen, top = set(), []
        for c, w in sorted(ws, key=lambda x: -x[0]):
            if w not in seen and c > 0:
                seen.add(w)
                top.append(w)
            if len(top) >= 24:
                break
        if top:
            alines.append((ch.encode("utf-8"), ch + "\t" + " ".join(top)))
    alines.sort(key=lambda x: x[0])
    with open(os.path.join(OUT, "assoc.dict"), "w", encoding="utf-8") as f:
        for _, line in alines:
            f.write(line + "\n")
    total = sum(counts.values())
    with open(os.path.join(OUT, "meta.txt"), "w") as f:
        f.write("total %d\nlog_total %.6f\nkeys %d\nassoc %d\n" % (total, math.log10(total), len(lines), len(alines)))
    print("keys", len(lines), "assoc", len(alines), "total", total)


if __name__ == "__main__":
    main()
