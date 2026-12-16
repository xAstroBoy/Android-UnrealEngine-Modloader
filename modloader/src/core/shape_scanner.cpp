// modloader/src/core/shape_scanner.cpp
// ARM64 relocation-tolerant ("shape") signature scanner. See shape_scanner.h.
// Reference implementation: tools/shapesig/shapesig.py — masks, similarity and
// acceptance rules MUST stay identical, so a signature generated and verified
// offline resolves the same way on the device.

#include "modloader/shape_scanner.h"
#include "modloader/game_profile.h"
#include "modloader/logger.h"
#include "modloader/paths.h"
#include "modloader/safe_call.h"

#include <algorithm>
#include <cctype>
#include <chrono>
#include <cinttypes>
#include <cstdio>
#include <cstring>
#include <fstream>
#include <mutex>
#include <unordered_map>
#include <dlfcn.h>
#include <elf.h>
#include <link.h>

namespace shape
{
    // ── instruction masks ───────────────────────────────────────────────────
    static inline uint32_t classify_mask(uint32_t w)
    {
        if ((w & 0x7C000000u) == 0x14000000u) return 0xFC000000u; // B / BL
        if ((w & 0xFF000010u) == 0x54000000u) return 0xFF00001Fu; // B.cond
        if ((w & 0x7E000000u) == 0x34000000u) return 0xFF00001Fu; // CBZ / CBNZ
        if ((w & 0x7E000000u) == 0x36000000u) return 0xFFF8001Fu; // TBZ / TBNZ
        if ((w & 0x1F000000u) == 0x10000000u) return 0x9F00001Fu; // ADR / ADRP
        if ((w & 0x3B000000u) == 0x18000000u) return 0xFF00001Fu; // LDR literal
        return 0xFFFFFFFFu;
    }
    static constexpr uint32_t kImm12Clear = ~0x003FFC00u;
    static inline bool is_imm12_user(uint32_t w)
    {
        return (w & 0x1F800000u) == 0x11000000u || (w & 0x3B000000u) == 0x39000000u;
    }
    static inline bool is_adrp(uint32_t w) { return (w & 0x9F000000u) == 0x90000000u; }

    // Context masks: low12 of an ADD/LDR/STR whose base came from an ADRP in
    // the previous 8 words is a global's page offset → masked as well.
    static void ctx_masks(const uint32_t *w, size_t n, uint32_t *out)
    {
        int live[32];
        for (int &x : live) x = -1000;
        for (size_t i = 0; i < n; i++)
        {
            uint32_t m = classify_mask(w[i]);
            if (is_imm12_user(w[i]))
            {
                int rn = (w[i] >> 5) & 31;
                if ((int)i - live[rn] <= 8) m &= kImm12Clear;
            }
            if (is_adrp(w[i])) live[w[i] & 31] = (int)i;
            out[i] = m;
        }
    }

    static inline double word_sim(uint32_t a, uint32_t b, uint32_t m)
    {
        if ((a & m) == (b & m)) return 1.0;
        if ((a & 0xFFC003FFu) == (b & 0xFFC003FFu)) return 0.85; // imm12 drift only
        if ((a & 0xFFC00000u) == (b & 0xFFC00000u)) return 0.5;  // same op, other regs
        return 0.0;
    }

    struct Prepared
    {
        const Spec *spec;
        std::vector<uint32_t> masks;
        std::vector<uint32_t> anchor_keys; // per anchor (parallel to spec->anchors)
        std::vector<int> anchors;
    };

    static double score_window(const Prepared &p, const uint32_t *cand, uint32_t *scratch)
    {
        const size_t n = p.spec->words.size();
        ctx_masks(cand, n, scratch);
        double total = 0.0;
        for (size_t i = 0; i < n; i++)
            total += word_sim(p.spec->words[i], cand[i], p.masks[i] & scratch[i]);
        return total / (double)n;
    }

    // ── engine mapping ──────────────────────────────────────────────────────
    struct Region { uintptr_t start, end; };
    static std::vector<Region> exec_regions(uintptr_t &base)
    {
        std::vector<Region> out;
        base = 0;
        const std::string lib = game_profile::engine_lib_name();
        FILE *f = fopen("/proc/self/maps", "r");
        if (!f) return out;
        char line[512];
        while (fgets(line, sizeof(line), f))
        {
            if (!strstr(line, lib.c_str())) continue;
            uintptr_t s = 0, e = 0; char perms[5] = {0};
            if (sscanf(line, "%" SCNxPTR "-%" SCNxPTR " %4s", &s, &e, perms) != 3) continue;
            if (base == 0 || s < base) base = s;
            if (perms[0] == 'r' && perms[2] == 'x' && e > s) out.push_back({s, e});
        }
        fclose(f);
        return out;
    }

    static uintptr_t engine_base()
    {
        static uintptr_t cached = 0;
        if (!cached) { exec_regions(cached); }
        return cached;
    }

    // ── build key ───────────────────────────────────────────────────────────
    static std::string compute_build_key()
    {
        uintptr_t base = 0;
        auto regions = exec_regions(base);
        char buf[96];
        std::string id;
        safe_call::execute([&]() {
            auto *eh = reinterpret_cast<const ElfW(Ehdr) *>(base);
            if (!base || memcmp(eh->e_ident, ELFMAG, SELFMAG) != 0) return;
            auto *ph = reinterpret_cast<const ElfW(Phdr) *>(base + eh->e_phoff);
            for (int i = 0; i < eh->e_phnum && id.empty(); i++)
            {
                if (ph[i].p_type != PT_NOTE) continue;
                uintptr_t p = base + ph[i].p_vaddr, end = p + ph[i].p_memsz;
                while (p + sizeof(ElfW(Nhdr)) <= end)
                {
                    auto *nh = reinterpret_cast<const ElfW(Nhdr) *>(p);
                    uintptr_t name = p + sizeof(ElfW(Nhdr));
                    uintptr_t desc = name + ((nh->n_namesz + 3) & ~3u);
                    if (nh->n_type == NT_GNU_BUILD_ID && nh->n_namesz == 4 &&
                        memcmp(reinterpret_cast<const void *>(name), "GNU", 4) == 0)
                    {
                        static const char *hx = "0123456789abcdef";
                        auto *d = reinterpret_cast<const uint8_t *>(desc);
                        for (uint32_t k = 0; k < nh->n_descsz && k < 40; k++)
                        { id += hx[d[k] >> 4]; id += hx[d[k] & 15]; }
                        break;
                    }
                    p = desc + ((nh->n_descsz + 3) & ~3u);
                }
            }
        }, "shape_build_id");
        if (!id.empty()) return "bid-" + id;
        // No build-id: FNV-1a over the text size and a sparse sample of words.
        uint64_t h = 1469598103934665603ULL;
        auto mix = [&](uint64_t v) { for (int i = 0; i < 8; i++) { h ^= (v >> (i * 8)) & 0xFF; h *= 1099511628211ULL; } };
        safe_call::execute([&]() {
            for (const auto &r : regions)
            {
                mix(r.end - r.start);
                for (uintptr_t a = r.start; a + 4 <= r.end; a += 0x10000)
                    mix(*reinterpret_cast<const uint32_t *>(a));
            }
        }, "shape_build_hash");
        snprintf(buf, sizeof(buf), "fnv-%016llx", (unsigned long long)h);
        return buf;
    }

    const std::string &build_key()
    {
        static std::string key = compute_build_key();
        return key;
    }

    // ── cache ───────────────────────────────────────────────────────────────
    static std::mutex g_mu;
    static bool g_cache_loaded = false;
    static std::unordered_map<std::string, uintptr_t> g_cache; // "name#hash" -> rva (0 = known miss)

    static uint64_t spec_hash(const Spec &s)
    {
        uint64_t h = 1469598103934665603ULL;
        auto mix = [&](uint64_t v) { for (int i = 0; i < 8; i++) { h ^= (v >> (i * 8)) & 0xFF; h *= 1099511628211ULL; } };
        for (uint32_t w : s.words) mix(w);
        for (int a : s.anchors) mix((uint64_t)a);
        mix(s.off); mix((uint64_t)(int64_t)s.ref);
        mix((uint64_t)(s.min_score * 1000)); mix((uint64_t)(s.margin * 1000));
        return h;
    }
    static std::string cache_key(const Spec &s)
    {
        char buf[40];
        snprintf(buf, sizeof(buf), "#%016llx", (unsigned long long)spec_hash(s));
        return s.name + buf;
    }
    static std::string cache_path() { return paths::data_dir() + "/shape_cache.txt"; }

    static void load_cache_locked()
    {
        if (g_cache_loaded) return;
        g_cache_loaded = true;
        std::ifstream in(cache_path());
        std::string bk, key; unsigned long long rva;
        while (in >> bk >> key >> std::hex >> rva >> std::dec)
            if (bk == build_key()) g_cache[key] = (uintptr_t)rva;
    }
    static void store_cache_locked(const std::string &key, uintptr_t rva)
    {
        g_cache[key] = rva;
        FILE *f = fopen(cache_path().c_str(), "a");
        if (!f) return;
        fprintf(f, "%s %s %llx\n", build_key().c_str(), key.c_str(), (unsigned long long)rva);
        fclose(f);
    }

    void clear_cache()
    {
        std::lock_guard<std::mutex> lock(g_mu);
        g_cache.clear();
        g_cache_loaded = true;
        // Keep other builds' lines; drop this build's.
        std::ifstream in(cache_path());
        std::vector<std::string> keep;
        std::string line;
        while (std::getline(in, line))
            if (line.rfind(build_key() + " ", 0) != 0) keep.push_back(line);
        in.close();
        FILE *f = fopen(cache_path().c_str(), "w");
        if (!f) return;
        for (auto &l : keep) fprintf(f, "%s\n", l.c_str());
        fclose(f);
    }

    // ── public helpers ──────────────────────────────────────────────────────
    bool parse_words(const std::string &hex, std::vector<uint32_t> &out)
    {
        out.clear();
        size_t i = 0, n = hex.size();
        while (i < n)
        {
            while (i < n && !std::isxdigit((unsigned char)hex[i])) i++;
            size_t j = i;
            while (j < n && std::isxdigit((unsigned char)hex[j])) j++;
            if (j == i) break;
            if (j - i != 8) return false;
            out.push_back((uint32_t)strtoul(hex.substr(i, 8).c_str(), nullptr, 16));
            i = j;
        }
        return !out.empty();
    }

    uintptr_t decode_adrp_target(uintptr_t pc)
    {
        uintptr_t result = 0;
        safe_call::execute([&]() {
            const uint32_t *w = reinterpret_cast<const uint32_t *>(pc);
            uint32_t a = w[0];
            if (!is_adrp(a)) return;
            int64_t imm = ((a >> 29) & 3) | ((int64_t)((a >> 5) & 0x7FFFF) << 2);
            if (imm & (1LL << 20)) imm -= (1LL << 21);
            uintptr_t page = (pc & ~(uintptr_t)0xFFF) + (uintptr_t)(imm * 4096);
            uint32_t rd = a & 31;
            result = page;
            for (int j = 1; j <= 8; j++)
            {
                uint32_t x = w[j];
                if (!is_imm12_user(x) || ((x >> 5) & 31) != rd) continue;
                uint32_t imm12 = (x >> 10) & 0xFFF;
                if ((x & 0x1F800000u) == 0x11000000u)
                {
                    if ((x >> 22) & 1) imm12 <<= 12;
                    result = page + imm12;
                }
                else
                {
                    uint32_t size = (x >> 30) & 3;
                    if (((x >> 26) & 1) && ((x >> 23) & 1)) size = 4; // 128-bit SIMD
                    result = page + ((uintptr_t)imm12 << size);
                }
                return;
            }
        }, "shape_decode_adrp");
        return result;
    }

    static bool prepare(const Spec &s, Prepared &p)
    {
        p.spec = &s;
        const size_t n = s.words.size();
        if (n < 4) return false;
        p.masks.resize(n);
        ctx_masks(s.words.data(), n, p.masks.data());
        auto usable = [&](int a) {
            return a >= 0 && (size_t)a < n && p.masks[a] == classify_mask(s.words[a]);
        };
        for (int a : s.anchors)
            if (usable(a)) p.anchors.push_back(a);
        if (p.anchors.empty())
            for (size_t i = 0; i < n && p.anchors.size() < 3; i++)
            {
                uint32_t w = s.words[i];
                if (p.masks[i] != 0xFFFFFFFFu || w == 0xD503201Fu || w == 0xD65F03C0u || w == 0) continue;
                p.anchors.push_back((int)i);
            }
        if (p.anchors.empty()) return false;
        // Dedupe relies on anchors ordered by word index.
        std::sort(p.anchors.begin(), p.anchors.end());
        p.anchors.erase(std::unique(p.anchors.begin(), p.anchors.end()), p.anchors.end());
        for (int a : p.anchors) p.anchor_keys.push_back(s.words[a] & classify_mask(s.words[a]));
        return true;
    }

    double score_at(const Spec &spec, uintptr_t addr)
    {
        Prepared p;
        if (!prepare(spec, p)) return 0.0;
        std::vector<uint32_t> scratch(spec.words.size());
        double sc = 0.0;
        safe_call::execute([&]() {
            sc = score_window(p, reinterpret_cast<const uint32_t *>(addr), scratch.data());
        }, "shape_score_at");
        return sc;
    }

    static uintptr_t finish(const Spec &s, uintptr_t window)
    {
        if (s.ref >= 0) return decode_adrp_target(window + 4 * (uintptr_t)s.ref);
        return window + s.off;
    }

    // ── batch resolve ───────────────────────────────────────────────────────
    std::vector<Result> resolve(const std::vector<Spec> &specs)
    {
        std::lock_guard<std::mutex> lock(g_mu);
        load_cache_locked();
        std::vector<Result> res(specs.size());
        const uintptr_t base = engine_base();

        std::vector<Prepared> prep;
        std::vector<size_t> owner; // prep index -> spec index
        size_t max_len = 0;
        for (size_t i = 0; i < specs.size(); i++)
        {
            const Spec &s = specs[i];
            auto it = g_cache.find(cache_key(s));
            if (it != g_cache.end())
            {
                res[i].addr = it->second ? base + it->second : 0;
                res[i].source = it->second ? "cache" : "cache-miss";
                continue;
            }
            Prepared p;
            if (!prepare(s, p)) { res[i].source = "bad-spec"; continue; }
            // The reference build itself: an exact shape at the hint RVA.
            if (s.hint_rva && base)
            {
                std::vector<uint32_t> scratch(s.words.size());
                double sc = 0.0;
                safe_call::execute([&]() {
                    sc = score_window(p, reinterpret_cast<const uint32_t *>(base + s.hint_rva), scratch.data());
                }, "shape_hint");
                if (sc >= 0.9999)
                {
                    res[i].addr = finish(s, base + s.hint_rva);
                    res[i].best = sc; res[i].best_window = base + s.hint_rva;
                    res[i].source = "hint";
                    if (res[i].addr) store_cache_locked(cache_key(s), res[i].addr - base);
                    continue;
                }
            }
            max_len = std::max(max_len, s.words.size());
            prep.push_back(std::move(p));
            owner.push_back(i);
        }
        if (prep.empty()) return res;

        // Anchor index: ctx-free normalised word -> (prep, anchor position).
        struct Ref { uint32_t prep; uint32_t apos; };
        std::unordered_map<uint32_t, std::vector<Ref>> index;
        std::vector<uint64_t> filter(1u << 10, 0); // 65536-bit prefilter
        auto fbit = [](uint32_t k) { return (uint32_t)((k * 2654435761u) >> 16); };
        for (uint32_t pi = 0; pi < prep.size(); pi++)
            for (uint32_t ap = 0; ap < prep[pi].anchors.size(); ap++)
            {
                uint32_t k = prep[pi].anchor_keys[ap];
                index[k].push_back({pi, ap});
                uint32_t b = fbit(k);
                filter[b >> 6] |= (1ULL << (b & 63));
            }

        struct Best { double best = 0, second = 0; uintptr_t win = 0; int cands = 0; };
        std::vector<Best> best(prep.size());
        std::vector<uint32_t> scratch(max_len);

        uintptr_t lib_base = 0;
        auto regions = exec_regions(lib_base);
        auto t0 = std::chrono::steady_clock::now();
        for (const auto &r : regions)
        {
            const uint32_t *text = reinterpret_cast<const uint32_t *>(r.start);
            const size_t nw = (r.end - r.start) / 4;
            auto sr = safe_call::execute([&]() {
                for (size_t i = 0; i < nw; i++)
                {
                    const uint32_t w = text[i];
                    const uint32_t k = w & classify_mask(w);
                    const uint32_t b = fbit(k);
                    if (!(filter[b >> 6] & (1ULL << (b & 63)))) continue;
                    auto it = index.find(k);
                    if (it == index.end()) continue;
                    for (const Ref &ref : it->second)
                    {
                        const Prepared &p = prep[ref.prep];
                        const int apos = p.anchors[ref.apos];
                        if ((size_t)apos > i) continue;
                        const size_t start = i - (size_t)apos;
                        const size_t len = p.spec->words.size();
                        if (start + len > nw) continue;
                        // Scored already via an earlier anchor of this spec?
                        bool seen = false;
                        for (uint32_t e = 0; e < ref.apos; e++)
                        {
                            uint32_t x = text[start + p.anchors[e]];
                            if ((x & classify_mask(x)) == p.anchor_keys[e]) { seen = true; break; }
                        }
                        if (seen) continue;
                        double sc = score_window(p, text + start, scratch.data());
                        Best &bb = best[ref.prep];
                        if (sc < p.spec->min_score * 0.75) continue;
                        bb.cands++;
                        if (sc > bb.best) { bb.second = bb.best; bb.best = sc; bb.win = r.start + start * 4; }
                        else if (sc > bb.second) bb.second = sc;
                    }
                }
            }, "shape_scan");
            if (!sr.ok)
                logger::log_warn("SHAPE", "scan of 0x%lX-0x%lX faulted: %s", r.start, r.end, sr.error_msg.c_str());
        }
        auto ms = std::chrono::duration_cast<std::chrono::milliseconds>(std::chrono::steady_clock::now() - t0).count();

        for (size_t pi = 0; pi < prep.size(); pi++)
        {
            const Spec &s = *prep[pi].spec;
            Result &out = res[owner[pi]];
            const Best &bb = best[pi];
            out.best = bb.best; out.second = bb.second; out.best_window = bb.win; out.candidates = bb.cands;
            if (bb.best >= s.min_score && (bb.best - bb.second) >= s.margin)
            {
                out.addr = finish(s, bb.win);
                out.source = out.addr ? "scan" : "ref-decode-failed";
            }
            else
                out.source = bb.best < s.min_score ? "no-match" : "ambiguous";
            logger::log_info("SHAPE", "%s: %s best=%.3f second=%.3f cands=%d -> 0x%lX (rva 0x%lX)",
                             s.name.c_str(), out.source, bb.best, bb.second, bb.cands,
                             out.addr, out.addr ? out.addr - base : 0);
            store_cache_locked(cache_key(s), out.addr ? out.addr - base : 0);
        }
        logger::log_info("SHAPE", "batch of %zu signature(s) scanned in %lld ms (build %s)",
                         prep.size(), (long long)ms, build_key().c_str());
        return res;
    }
}
