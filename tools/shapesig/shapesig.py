#!/usr/bin/env python3
"""
shapesig — ARM64 relocation-tolerant ("shape") signature generator / matcher.

A byte AOB breaks on every game update: every BL/B/ADRP/LDR-literal immediate
changes as soon as code or data moves, and struct offsets drift. A *shape*
signature compares ARM64 instructions with their position-dependent fields
masked out and scores the window fuzzily, so a function is found again as long
as its instruction shape is mostly unchanged.

This module is the reference implementation of the algorithm used at runtime
by the modloader's native `ShapeScan` (modloader/src/core/shape_scanner.cpp).
Both MUST stay in lockstep: same masks, same similarity, same acceptance.

Usage:
  shapesig.py gen  OLD.so NEW.so name=RVA[:pre[:ref]] ...   (generate + verify)
  shapesig.py find NEW.so "<lua spec hex>" ...

Spec (what a mod embeds):
  bytes   : hex of the reference window from the build the mod was written for
  off     : byte offset of the wanted address inside the window
  anchors : word indexes used to seed candidates (rarest words of the window)
  ref     : optional word index of an ADRP whose (ADRP+ADD/LDR) target is the
            wanted address instead (for data globals / vtables)
"""
import sys
import struct

import numpy as np
from elftools.elf.elffile import ELFFile

# ── instruction masks (must match shape_scanner.cpp) ──────────────────────────
def classify_mask(w):
    """Context-free mask: bits that are stable across relinks."""
    if (w & 0x7C000000) == 0x14000000:   # B / BL imm26
        return 0xFC000000
    if (w & 0xFF000010) == 0x54000000:   # B.cond imm19
        return 0xFF00001F
    if (w & 0x7E000000) == 0x34000000:   # CBZ / CBNZ imm19
        return 0xFF00001F
    if (w & 0x7E000000) == 0x36000000:   # TBZ / TBNZ imm14
        return 0xFFF8001F
    if (w & 0x1F000000) == 0x10000000:   # ADR / ADRP immhi:immlo
        return 0x9F00001F
    if (w & 0x3B000000) == 0x18000000:   # LDR (literal) imm19
        return 0xFF00001F
    return 0xFFFFFFFF


IMM12_CLEAR = ~0x003FFC00 & 0xFFFFFFFF


def is_imm12_user(w):
    # ADD/SUB (immediate) or load/store (unsigned immediate)
    return (w & 0x1F800000) == 0x11000000 or (w & 0x3B000000) == 0x39000000


def is_adrp(w):
    return (w & 0x9F000000) == 0x90000000


def ctx_masks(words):
    """Per-word masks with ADRP-pairing: an ADD/LDR/STR imm12 whose base
    register was produced by an ADRP in the previous 8 words is a page offset
    of a global and is masked too."""
    masks = []
    live = {}  # reg -> index of the adrp that wrote it
    for i, w in enumerate(words):
        m = classify_mask(w)
        if is_imm12_user(w):
            rn = (w >> 5) & 31
            if rn in live and i - live[rn] <= 8:
                m &= IMM12_CLEAR
        if is_adrp(w):
            live[w & 31] = i
        masks.append(m)
    return masks


def word_sim(a, b, m):
    if (a & m) == (b & m):
        return 1.0
    # same operation and registers, only the imm12 field moved (struct growth)
    if (a & 0xFFC003FF) == (b & 0xFFC003FF):
        return 0.85
    # same operation/size class, different registers → weak
    if (a & 0xFFC00000) == (b & 0xFFC00000):
        return 0.5
    return 0.0


def score(ref_words, ref_masks, cand_words):
    cand_masks = ctx_masks(cand_words)
    total = 0.0
    for a, b, ma, mb in zip(ref_words, cand_words, ref_masks, cand_masks):
        total += word_sim(a, b, ma & mb)
    return total / len(ref_words)


# ── ELF helpers ───────────────────────────────────────────────────────────────
class Image:
    def __init__(self, path):
        self.path = path
        self.f = open(path, "rb")
        self.elf = ELFFile(self.f)
        t = self.elf.get_section_by_name(".text")
        self.text_addr = t["sh_addr"]
        self.text_off = t["sh_offset"]
        self.text_size = t["sh_size"]
        self.f.seek(self.text_off)
        self.text = np.frombuffer(self.f.read(self.text_size), dtype="<u4")
        self._norm = None
        self.segs = [s for s in self.elf.iter_segments() if s["p_type"] == "PT_LOAD"]

    def rva_to_off(self, rva):
        for s in self.segs:
            if s["p_vaddr"] <= rva < s["p_vaddr"] + s["p_filesz"]:
                return rva - s["p_vaddr"] + s["p_offset"]
        return None

    def read(self, rva, n):
        off = self.rva_to_off(rva)
        if off is None:
            return None
        self.f.seek(off)
        return self.f.read(n)

    def words_at(self, rva, count):
        i = (rva - self.text_addr) // 4
        if i < 0 or i + count > len(self.text):
            return None
        return [int(x) for x in self.text[i:i + count]]

    def norm(self):
        """Vectorised context-free normalisation of the whole .text."""
        if self._norm is None:
            w = self.text.astype(np.uint32)
            m = np.full(w.shape, 0xFFFFFFFF, dtype=np.uint32)
            m[(w & 0x7C000000) == 0x14000000] = 0xFC000000
            m[(w & 0xFF000010) == 0x54000000] = 0xFF00001F
            m[(w & 0x7E000000) == 0x34000000] = 0xFF00001F
            m[(w & 0x7E000000) == 0x36000000] = 0xFFF8001F
            m[(w & 0x1F000000) == 0x10000000] = 0x9F00001F
            m[(w & 0x3B000000) == 0x18000000] = 0xFF00001F
            self._norm = w & m
        return self._norm


# ── matching ──────────────────────────────────────────────────────────────────
MIN_SCORE = 0.80
MARGIN = 0.08


def pick_anchors(img, words, masks, k=3):
    """Rarest context-free-stable words (never ADRP-paired / branch)."""
    norm = img.norm()
    cands = []
    for i, (w, m) in enumerate(zip(words, masks)):
        if m != 0xFFFFFFFF:
            continue                    # position dependent
        if w in (0xD503201F, 0xD65F03C0, 0x00000000):
            continue                    # nop / ret / padding
        cnt = int(np.count_nonzero(norm == np.uint32(w)))
        if cnt == 0:
            continue
        cands.append((cnt, i))
    cands.sort()
    picked = []
    for cnt, i in cands:
        if all(abs(i - j) >= 2 for j in picked):
            picked.append(i)
        if len(picked) == k:
            break
    return picked


def find(img, words, anchors, min_score=MIN_SCORE):
    masks = ctx_masks(words)
    norm = img.norm()
    starts = set()
    for a in anchors:
        hits = np.nonzero(norm == np.uint32(words[a] & masks[a]))[0]
        if len(hits) > 200000:
            continue
        for h in hits:
            s = int(h) - a
            if 0 <= s and s + len(words) <= len(img.text):
                starts.add(s)
    scored = []
    for s in starts:
        cand = [int(x) for x in img.text[s:s + len(words)]]
        sc = score(words, masks, cand)
        if sc >= min_score * 0.75:
            scored.append((sc, s))
    scored.sort(reverse=True)
    return scored


def accept(scored, min_score=MIN_SCORE):
    if not scored or scored[0][0] < min_score:
        return None
    if len(scored) > 1 and scored[0][0] - scored[1][0] < MARGIN:
        return None
    return scored[0][1]


def decode_ref(img_words_fn, rva_of_word, words, k):
    """ADRP at words[k] + first ADD/LDR/STR using its Rd → target RVA."""
    w = words[k]
    if not is_adrp(w):
        return None
    immlo = (w >> 29) & 3
    immhi = (w >> 5) & 0x7FFFF
    imm = (immhi << 2) | immlo
    if imm & (1 << 20):
        imm -= 1 << 21
    page = (rva_of_word(k) & ~0xFFF) + (imm << 12)
    rd = w & 31
    for j in range(k + 1, min(k + 9, len(words))):
        x = words[j]
        if is_imm12_user(x) and ((x >> 5) & 31) == rd:
            imm12 = (x >> 10) & 0xFFF
            if (x & 0x1F800000) == 0x11000000:          # add/sub imm
                if (x >> 22) & 1:
                    imm12 <<= 12
                return page + imm12
            size = (x >> 30) & 3                          # ldr/str scaled
            if (x >> 26) & 1 and ((x >> 23) & 1):         # SIMD 128-bit
                size = 4
            return page + (imm12 << size)
    return page


def spec_hex(words):
    return " ".join("%08X" % w for w in words)


def gen(old, new, name, rva, pre=0, ref=None):
    """Grow a window (forwards, then backwards into the preceding code) until
    it is unique in OLD and resolves uniquely in NEW."""
    last = None
    for extra_pre in (0, 16, 32, 64):
        r = gen_window(old, new, name, rva, pre + extra_pre, ref)
        if r and r.get("new_rva"):
            return r
        last = r or last
    return last


def gen_window(old, new, name, rva, pre=0, ref=None):
    # For data references the CLI RVA is the ADRP itself: its window index is
    # pre/4. The spec's `ref` is always relative to the window start.
    if ref is not None:
        ref = pre // 4
    last = None
    for nwords in (12, 16, 24, 32, 48, 64):
        start = rva - pre
        words = old.words_at(start, nwords)
        if words is None:
            return last
        masks = ctx_masks(words)
        anchors = pick_anchors(old, words, masks)
        if not anchors:
            continue
        old_sc = find(old, words, anchors)
        ohit = accept(old_sc)
        if ohit is None or old.text_addr + 4 * ohit != start:
            continue                    # not unique in its own build
        new_sc = find(new, words, anchors)
        hit = accept(new_sc)
        out = {
            "name": name, "old_rva": rva, "pre": pre, "nwords": nwords,
            "anchors": anchors, "words": words, "ref": ref, "new_rva": None,
            "best": new_sc[0] if new_sc else None,
            "second": new_sc[1] if len(new_sc) > 1 else None,
        }
        if hit is None:
            last = out
            continue
        nstart = new.text_addr + 4 * hit
        out["new_rva"] = nstart + pre
        if ref is not None:
            nwordsn = [int(x) for x in new.text[hit:hit + nwords]]
            out["old_ref"] = decode_ref(None, lambda k: start + 4 * k, words, ref)
            out["new_ref"] = decode_ref(None, lambda k: nstart + 4 * k, nwordsn, ref)
        return out
    return last


def lua_spec(r):
    s = '{ rva = 0x%X, off = %d, anchors = {%s}, words = "%s"' % (
        r["old_rva"] - r["pre"], r["pre"], ",".join(str(a) for a in r["anchors"]),
        spec_hex(r["words"]))
    if r.get("ref") is not None:
        s += ", ref = %d" % r["ref"]
    return s + " }"


def xrefs(img, target, limit=12):
    """ADRP(+ADD/LDR) code sites whose resolved address == target."""
    w = img.text.astype(np.int64)
    adrp = np.nonzero((w & 0x9F000000) == 0x90000000)[0]
    pcs = img.text_addr + 4 * adrp
    ww = w[adrp]
    imm = ((ww >> 29) & 3) | (((ww >> 5) & 0x7FFFF) << 2)
    imm = np.where(imm & (1 << 20), imm - (1 << 21), imm)
    page = (pcs & ~0xFFF) + (imm << 12)
    sel = adrp[page == (target & ~0xFFF)]
    out = []
    for i in sel:
        words = [int(x) for x in img.text[i:i + 9]]
        rva = img.text_addr + 4 * int(i)
        if decode_ref(None, lambda k: rva + 4 * k, words, 0) == target:
            out.append(rva)
            if len(out) >= limit:
                break
    return out


def main():
    if len(sys.argv) >= 4 and sys.argv[1] == "xref":
        img = Image(sys.argv[2])
        for a in sys.argv[3:]:
            t = int(a, 16)
            print("0x%X: %s" % (t, " ".join("0x%X" % r for r in xrefs(img, t))))
        return 0
    if len(sys.argv) < 4 or sys.argv[1] != "gen":
        print(__doc__)
        return 1
    old = Image(sys.argv[2])
    new = Image(sys.argv[3])
    for arg in sys.argv[4:]:
        name, rest = arg.split("=", 1)
        parts = rest.split(":")
        rva = int(parts[0], 16)
        pre = int(parts[1], 0) if len(parts) > 1 and parts[1] else 0
        ref = int(parts[2], 0) if len(parts) > 2 and parts[2] else None
        r = gen(old, new, name, rva, pre, ref)
        if not r:
            print("%-28s old=0x%X  NO UNIQUE WINDOW IN OLD BUILD" % (name, rva))
            continue
        b = r["best"]; s = r["second"]
        line = "%-28s old=0x%-8X new=%s best=%s second=%s words=%d" % (
            name, rva,
            ("0x%X" % r["new_rva"]) if r["new_rva"] else "NONE",
            ("%.3f@0x%X" % (b[0], new.text_addr + 4 * b[1])) if b else "-",
            ("%.3f@0x%X" % (s[0], new.text_addr + 4 * s[1])) if s else "-",
            r["nwords"])
        if r.get("new_ref") is not None:
            line += "  ref old=0x%X new=0x%X" % (r["old_ref"], r["new_ref"])
        print(line)
        print("    " + lua_spec(r))
    return 0


if __name__ == "__main__":
    sys.exit(main())
