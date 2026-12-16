#pragma once
// modloader/shape_scanner.h
// ARM64 relocation-tolerant ("shape") signature scanner.
//
// A byte AOB dies on every game update: each BL/B/ADRP/LDR-literal immediate
// changes when code or data moves, and struct offsets drift. A shape signature
// is a window of instruction words taken from a reference build. Matching masks
// the position-dependent fields (branch/ADR/ADRP/literal immediates and the
// low12 of ADRP-paired ADD/LDR/STR), scores every candidate window fuzzily and
// accepts only a unique, high-scoring match. Results are cached per engine
// build (ELF build-id) so only the first launch of a new build pays for a scan.
//
// Reference implementation (must stay in lockstep): tools/shapesig/shapesig.py

#include <cstdint>
#include <string>
#include <vector>

namespace shape
{
    struct Spec
    {
        std::string name;
        std::vector<uint32_t> words; // reference window
        std::vector<int> anchors;    // word indexes that seed candidates
        uint32_t off = 0;            // byte offset of the wanted address in the window
        int ref = -1;                // >=0: ADRP word whose target is the result
        uintptr_t hint_rva = 0;      // window RVA in the reference build (0 = none)
        double min_score = 0.80;
        double margin = 0.08;
    };

    struct Result
    {
        uintptr_t addr = 0;          // resolved absolute address (0 = unresolved)
        double best = 0.0;
        double second = 0.0;
        uintptr_t best_window = 0;   // absolute address of the best window
        int candidates = 0;
        const char *source = "";     // "cache", "hint", "scan" or a failure reason
    };

    // Parse "D10683FF A9147BFD ..." (8-hex-digit words, any whitespace).
    bool parse_words(const std::string &hex, std::vector<uint32_t> &out);

    // Resolve a batch in ONE pass over the engine .text. Results are index
    // aligned with specs. Thread-safe with respect to other shape calls.
    std::vector<Result> resolve(const std::vector<Spec> &specs);

    // Similarity of the window at `addr` against `spec` (0..1), no uniqueness.
    double score_at(const Spec &spec, uintptr_t addr);

    // Decode an ADRP(+ADD/LDR/STR) pair starting at absolute `pc`.
    uintptr_t decode_adrp_target(uintptr_t pc);

    // Identifies the loaded engine build (ELF build-id, else a content hash).
    const std::string &build_key();

    // Drop the in-memory and on-disk cache for this build.
    void clear_cache();
}
