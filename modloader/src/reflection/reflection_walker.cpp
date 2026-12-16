// modloader/src/reflection/reflection_walker.cpp
// Walks the live UE4 reflection graph — GUObjectArray + GNames
// Extracts all UClass, UStruct, UEnum, UFunction, FProperty
// Ported from UE4Dumper resolution logic with RE4 VR ARM64 offsets

#include "modloader/reflection_walker.h"
#include "modloader/symbols.h"
#include "modloader/logger.h"
#include "modloader/types.h"
#include <cstring>
#include <algorithm>
#include <mutex>
#include <cstdio>
#include <cctype>
#include <atomic>
#include <chrono>
#include <ctime>

namespace reflection
{
    static bool is_all_digits(const std::string &s)
    {
        if (s.empty())
            return false;
        for (unsigned char ch : s)
        {
            if (!std::isdigit(ch))
                return false;
        }
        return true;
    }

    static std::string normalize_type_name_token(std::string n)
    {
        if (n.empty())
            return n;

        // Path-form to short token: /Script/Game.BP_X_C -> BP_X_C
        if (n[0] == '/')
        {
            size_t dot = n.rfind('.');
            if (dot != std::string::npos)
                n = n.substr(dot + 1);
            else
            {
                size_t slash = n.rfind('/');
                if (slash != std::string::npos)
                    n = n.substr(slash + 1);
            }
        }

        // Common blueprint/compiler prefixes that can appear transiently.
        if (n.rfind("REINST_", 0) == 0)
            n = n.substr(7);
        if (n.rfind("SKEL_", 0) == 0)
            n = n.substr(5);

        // Runtime class token variants can include numeric suffixes
        // e.g. BP_X_C_123 -> normalize to BP_X_C
        size_t us = n.rfind('_');
        if (us != std::string::npos && us + 1 < n.size())
        {
            std::string tail = n.substr(us + 1);
            if (is_all_digits(tail))
            {
                std::string base = n.substr(0, us);
                // Keep canonical _C marker if present before numeric suffix.
                n = base;
            }
        }

        return n;
    }

    static bool type_name_matches(const std::string &requested_raw, const std::string &candidate_raw)
    {
        std::string r = normalize_type_name_token(requested_raw);
        std::string c = normalize_type_name_token(candidate_raw);

        if (r.empty() || c.empty())
            return false;
        if (r == c)
            return true;

        // Accept BP_Class and BP_Class_C interchangeably.
        if (r.size() > 2 && r.substr(r.size() - 2) == "_C")
        {
            if (r.substr(0, r.size() - 2) == c)
                return true;
        }
        if (c.size() > 2 && c.substr(c.size() - 2) == "_C")
        {
            if (c.substr(0, c.size() - 2) == r)
                return true;
        }

        return false;
    }

    // ═══ Internal state ═════════════════════════════════════════════════════
    // Reflection data is published as an immutable snapshot (RCU-style).
    // walk_all() used to clear() + rebuild the live vectors in place — any reader
    // on another thread (game-thread hook dispatch doing find_class_ptr, the
    // multi-second SDK dump iterating get_classes()) during a bridge-triggered
    // re-walk read freed vector memory: garbage string sizes → absurd-length
    // allocations → bad_alloc/SIGSEGV. Now a re-walk builds a FRESH snapshot and
    // atomically swaps the pointer; old snapshots are retired but never freed, so
    // every pointer/reference a reader ever obtained stays valid for the process
    // lifetime. Re-walks are rare (boot + explicit bridge refresh), so retained
    // memory is bounded by a handful of snapshots.
    struct Snapshot
    {
        std::vector<ClassInfo> classes;
        std::vector<StructInfo> structs;
        std::vector<EnumInfo> enums;

        std::unordered_map<std::string, size_t> class_map; // name → index in classes
        std::unordered_map<std::string, size_t> struct_map;
        std::unordered_map<std::string, size_t> enum_map;
    };
    static std::atomic<Snapshot *> s_snap{new Snapshot()}; // never null
    static std::vector<Snapshot *> s_retired;              // retired snapshots, kept alive forever
    static std::mutex s_walk_mutex;                        // serializes walk_all() + retire list

    static inline Snapshot *snap() { return s_snap.load(std::memory_order_acquire); }

    static int32_t s_object_count = 0;

    // FNamePool pointer (GNames + 0x30 → FNamePool base)
    static uintptr_t s_fname_pool = 0;

    // GUObjectArray resolved pointer
    static uintptr_t s_guobject_array = 0;

    // ═══ Memory map snapshot for safe pointer validation ════════════════════
    // Snapshots /proc/self/maps once at the start of walk_all() to determine
    // which memory ranges are actually readable. This prevents SIGSEGV from
    // dereferencing pointers that pass is_valid_ptr() but point to unmapped pages.
    struct MemRange
    {
        uintptr_t start;
        uintptr_t end;
    };
    static std::vector<MemRange> s_readable_ranges;
    // Guards s_readable_ranges. Recursive so is_readable_ptr can hold it while it
    // triggers a rebuild. get_short_name now consults is_readable_ptr on EVERY
    // reflection access (potentially from whatever thread a mod's hook runs on),
    // so the snapshot must be both mutated and searched under this lock.
    static std::recursive_mutex s_ranges_mutex;

    static void build_memory_map()
    {
        std::lock_guard<std::recursive_mutex> lock(s_ranges_mutex);
        s_readable_ranges.clear();
        FILE *f = fopen("/proc/self/maps", "r");
        if (!f)
        {
            logger::log_warn("REFLECT", "Cannot open /proc/self/maps — falling back to is_valid_ptr()");
            return;
        }
        char line[512];
        while (fgets(line, sizeof(line), f))
        {
            uintptr_t start = 0, end = 0;
            char perms[5] = {};
            if (sscanf(line, "%lx-%lx %4s", &start, &end, perms) == 3)
            {
                if (perms[0] == 'r')
                { // readable
                    s_readable_ranges.push_back({start, end});
                }
            }
        }
        fclose(f);
        // Sort for binary search
        std::sort(s_readable_ranges.begin(), s_readable_ranges.end(),
                  [](const MemRange &a, const MemRange &b)
                  { return a.start < b.start; });
        logger::log_info("REFLECT", "Memory map snapshot: %zu readable ranges", s_readable_ranges.size());
    }

    // Public API: refresh /proc/self/maps snapshot so that on-demand rebuilds
    // can validate pointers in memory regions allocated after boot.
    void refresh_memory_map()
    {
        // THROTTLE — this is the level-load "lagging like holy fuck" fix.
        // build_memory_map() reads ALL of /proc/self/maps (~6000 lines: fopen +
        // fgets + sscanf each + sort). Cheap once, but refresh_memory_map() is
        // called on EVERY class rebuild AND on EVERY cloth-sanitize (per enemy
        // model spawn). During a Randomizer enemy-spawn storm that fires hundreds
        // of times a second → the maps parse thrashes the game thread. The map
        // only changes when the game mmaps a new region (rare), so refreshing at
        // most once per second keeps pointer-validation fresh without startup thrash;
        // staleness. Callers that truly need an immediate rebuild use
        // build_memory_map() directly (walk_all()).
        static std::atomic<long long> s_last_ms{0};
        struct timespec ts;
        clock_gettime(CLOCK_MONOTONIC, &ts);
        long long now_ms = (long long)ts.tv_sec * 1000 + ts.tv_nsec / 1000000;
        long long last = s_last_ms.load(std::memory_order_relaxed);
        if (last != 0 && now_ms - last < 1000)
            return;
        s_last_ms.store(now_ms, std::memory_order_relaxed);
        build_memory_map();
    }

    // Check if a pointer is in a readable memory range (from /proc/self/maps snapshot).
    // This is the ONLY validation that rejects a pointer which passes ue::is_valid_ptr()
    // (any in-range 48-bit address) but points to an UNMAPPED page — e.g. a stale/garbage
    // UObject such as 0x3c00_0000_0000. get_short_name() consults this before dereferencing.
    // Exposed via reflection_walker.h so callers with uncertain-liveness pointers (e.g. the
    // rebuilder's tracked instance list) can reject freed objects before dereferencing them.
    bool is_readable_ptr(const void *p)
    {
        if (!p)
            return false;
        // ARM64 TBI: strip the tag byte before comparing against the (untagged) ranges.
        uintptr_t addr = reinterpret_cast<uintptr_t>(p) & 0x00FFFFFFFFFFFFFFULL;
        if (addr < 0x10000 || addr >= 0x0001000000000000ULL)
            return false;

        std::lock_guard<std::recursive_mutex> lock(s_ranges_mutex);

        // Lazily build the snapshot the first time we're consulted at runtime — walk_all()
        // is no longer the only caller now that get_short_name() validates every access.
        if (s_readable_ranges.empty())
            build_memory_map();
        if (s_readable_ranges.empty())
            return ue::is_valid_ptr(p); // /proc/self/maps unavailable — degrade gracefully

        auto in_ranges = [&addr]() -> bool
        {
            auto it = std::upper_bound(s_readable_ranges.begin(), s_readable_ranges.end(), addr,
                                       [](uintptr_t val, const MemRange &r)
                                       { return val < r.start; });
            if (it != s_readable_ranges.begin())
            {
                --it;
                return addr >= it->start && addr < it->end;
            }
            return false;
        };

        if (in_ranges())
            return true;

        // Miss. Could be a genuinely-bad pointer, OR a valid pointer in a region mapped
        // AFTER our last snapshot (level stream / new UObject chunk). Rebuild at most once
        // per few consultations and recheck, so we (a) don't blind ourselves to late
        // allocations and (b) don't hammer /proc/self/maps on every bad pointer.
        // A bad pointer may miss on every lookup during world loading. The old
        // every-eight-misses policy reparsed thousands of mappings hundreds of
        // times per second and stalled the game thread. Share the time throttle
        // with explicit class rebuilds. A fresh mapping becomes visible within
        // 200 ms while repeated invalid pointers stay cheap.
        refresh_memory_map();
        return in_ranges();
    }

    // ═══ FName resolution ═══════════════════════════════════════════════════
    // RE4 VR FNamePool layout:
    //   FNamePool + 0x08 = CurrentBlock (int32)
    //   FNamePool + 0x0C = CurrentByte  (int32)
    //   FNamePool + 0x10 = Blocks[8192] (void* array)
    // Each block is a contiguous allocation of FNameEntry records.
    // FNameEntry: +0x00 = uint16 header, +0x02 = chars
    //   header bit 0 = bIsWide, bits 6..15 = length
    // Stride = 2 (entries aligned to 2 bytes)

    std::string fname_to_string(int32_t index)
    {
        if (index < 0 || s_fname_pool == 0)
            return "";

        // Split index into block index and offset within block
        // FName ComparisonIndex encoding: upper bits = block, lower 16 bits = offset/stride
        int32_t block_idx = index >> ue::FNAME_BLOCK_BITS;
        int32_t offset_in_block = index & ((1 << ue::FNAME_BLOCK_BITS) - 1);

        if (block_idx < 0 || block_idx >= static_cast<int32_t>(ue::FNAME_MAX_BLOCKS))
            return "";

        // Read block pointer from FNamePool.Blocks[block_idx]
        uintptr_t blocks_base = s_fname_pool + ue::FNAMEPOOL_TO_BLOCKS;
        uintptr_t block_ptr = ue::read_field<uintptr_t>(
            reinterpret_cast<const void *>(blocks_base), block_idx * 8);

        if (!ue::is_valid_ptr(reinterpret_cast<const void *>(block_ptr)))
            return "";

        // Compute entry address within block. A garbage index's offset can point
        // past the end of the block's mapping (offset spans up to 128KB; blocks can
        // be 64KB), so require the header bytes to be actually mapped, not merely
        // range-plausible.
        uintptr_t entry_addr = block_ptr + static_cast<uintptr_t>(offset_in_block) * ue::FNAME_STRIDE;
        if (!is_readable_ptr(reinterpret_cast<const void *>(entry_addr)))
            return "";

        // Read header
        uint16_t header = *reinterpret_cast<const uint16_t *>(entry_addr + ue::FNAMENTRY_HEADER_OFFSET);
        bool is_wide = (header & 1) != 0;
        int length = (header >> ue::FNAMENTRY_LEN_SHIFT);

        if (length <= 0 || length > 1024)
            return "";

        // The chars run up to 2*length bytes past the header — a garbage index can
        // land on an entry whose tail crosses into an unmapped page even though the
        // header itself read fine (walk_all_fnames checks this; this path must too).
        int char_size = is_wide ? 2 : 1;
        uintptr_t last_byte = entry_addr + ue::FNAMENTRY_HEADER_SIZE + static_cast<uintptr_t>(length) * char_size - 1;
        if (!is_readable_ptr(reinterpret_cast<const void *>(last_byte)))
            return "";

        const char *chars = reinterpret_cast<const char *>(entry_addr + ue::FNAMENTRY_HEADER_SIZE);

        if (is_wide)
        {
            // Wide chars — convert to narrow (ASCII only in game names)
            std::string result;
            result.reserve(length);
            const uint16_t *wchars = reinterpret_cast<const uint16_t *>(chars);
            for (int i = 0; i < length; i++)
            {
                result.push_back(static_cast<char>(wchars[i] & 0xFF));
            }
            return result;
        }

        return std::string(chars, length);
    }

    // A full FName is {ComparisonIndex, Number}. The pool stores only the base
    // text; Number > 0 means the name ends in "_<Number-1>". UE splits only a
    // suffix without a leading zero, so "MATCH_01" is pooled whole while
    // "MATCH_10" is pooled as "MATCH" with Number 11. Dropping Number makes
    // distinct names (gameplay tags, map keys) compare equal.
    std::string fname_to_string(int32_t index, int32_t number)
    {
        std::string base = fname_to_string(index);
        if (number <= 0 || base.empty())
            return base;
        return base + "_" + std::to_string(number - 1);
    }

    std::string fname_to_string(const void *fname)
    {
        if (!fname || !is_readable_ptr(fname))
            return "";
        const int32_t *raw = reinterpret_cast<const int32_t *>(fname);
        return fname_to_string(raw[0], raw[1]);
    }

    // ═══ Walk ALL FNamePool entries by traversing blocks sequentially ════════
    // This is the CORRECT way to enumerate all FNames.
    // Sequential index iteration (0,1,2,3...) is WRONG because FName
    // ComparisonIndex = (block_idx << BLOCK_BITS) | (byte_offset / STRIDE).
    // Index 1 would point 2 bytes into block 0 = middle of first entry = garbage.
    //
    // Instead, we walk each block from byte 0, reading entry headers to determine
    // actual entry size, and compute the correct FName index for each entry.
    void walk_all_fnames(const std::function<void(int32_t index, const std::string &name)> &callback)
    {
        if (s_fname_pool == 0)
            return;

        int32_t current_block = ue::read_field<int32_t>(
            reinterpret_cast<const void *>(s_fname_pool), ue::FNAMEPOOL_CURRENT_BLOCK);
        int32_t current_byte = ue::read_field<int32_t>(
            reinterpret_cast<const void *>(s_fname_pool), ue::FNAMEPOOL_CURRENT_BYTE);

        if (current_block < 0 || current_block >= static_cast<int32_t>(ue::FNAME_MAX_BLOCKS))
        {
            logger::log_error("REFLECT", "walk_all_fnames: invalid CurrentBlock=%d", current_block);
            return;
        }

        uintptr_t blocks_base = s_fname_pool + ue::FNAMEPOOL_TO_BLOCKS;

        for (int32_t blk = 0; blk <= current_block; blk++)
        {
            // Read block pointer
            uintptr_t block_ptr = ue::read_field<uintptr_t>(
                reinterpret_cast<const void *>(blocks_base), blk * 8);

            if (!ue::is_valid_ptr(reinterpret_cast<const void *>(block_ptr)))
                continue;

            // Determine the byte limit for this block
            // For the last (current) block, use CurrentByte
            // FName entry indices reserve FNAME_BLOCK_BITS bits for offsets
            // measured in FNAME_STRIDE units. The physical block is therefore
            // exactly 2^bits * stride bytes. A 256 KiB cap walked past the
            // 128 KiB PFX block and crashed on the first FName reverse lookup.
            const int32_t block_bytes = (1 << ue::FNAME_BLOCK_BITS) * ue::FNAME_STRIDE;
            int32_t byte_limit;
            if (blk == current_block)
            {
                byte_limit = std::clamp(current_byte, 0, block_bytes);
            }
            else
            {
                byte_limit = block_bytes;
            }

            int32_t byte_pos = 0;
            int consecutive_empty = 0;
            const int MAX_CONSECUTIVE_EMPTY = 4; // 4 consecutive zero-length entries = end of block

            while (byte_pos + static_cast<int32_t>(ue::FNAMENTRY_HEADER_SIZE) <= byte_limit)
            {
                uintptr_t entry_addr = block_ptr + byte_pos;
                if (!is_readable_ptr(reinterpret_cast<const void *>(entry_addr)))
                    break;

                // Read header
                uint16_t header = *reinterpret_cast<const uint16_t *>(entry_addr + ue::FNAMENTRY_HEADER_OFFSET);
                bool is_wide = (header & 1) != 0;
                int length = (header >> ue::FNAMENTRY_LEN_SHIFT);

                if (length <= 0 || length > 1024)
                {
                    // Zero or invalid length — could be padding or end of block
                    // Advance by minimum stride and track empties
                    byte_pos += ue::FNAME_STRIDE;
                    consecutive_empty++;
                    if (consecutive_empty >= MAX_CONSECUTIVE_EMPTY && blk < current_block)
                        break; // End of this non-current block
                    continue;
                }
                consecutive_empty = 0;

                // Compute the FName ComparisonIndex for this entry
                int32_t fname_index = (blk << ue::FNAME_BLOCK_BITS) | (byte_pos / ue::FNAME_STRIDE);

                // Read the string — check full range is readable first
                int char_size = is_wide ? 2 : 1;
                int raw_size = ue::FNAMENTRY_HEADER_SIZE + length * char_size;
                if (raw_size > byte_limit - byte_pos)
                    break;
                if (!is_readable_ptr(reinterpret_cast<const void *>(entry_addr + raw_size - 1)))
                    break; // End of readable memory in this block

                const char *chars = reinterpret_cast<const char *>(entry_addr + ue::FNAMENTRY_HEADER_SIZE);
                std::string name;

                if (is_wide)
                {
                    const uint16_t *wchars = reinterpret_cast<const uint16_t *>(chars);
                    name.reserve(length);
                    for (int i = 0; i < length; i++)
                    {
                        name.push_back(static_cast<char>(wchars[i] & 0xFF));
                    }
                }
                else
                {
                    name = std::string(chars, length);
                }

                if (!name.empty())
                {
                    callback(fname_index, name);
                }

                // Compute entry size: header + string data, aligned up to stride
                // Align up to FNAME_STRIDE
                int entry_size = ((raw_size + ue::FNAME_STRIDE - 1) / ue::FNAME_STRIDE) * ue::FNAME_STRIDE;
                if (entry_size < static_cast<int>(ue::FNAME_STRIDE))
                    entry_size = ue::FNAME_STRIDE;

                byte_pos += entry_size;
            }
        }
    }

    // ═══ FName reverse lookup (string → comparison index) ═══════════════════
    // Keep only a fixed-size hash and index for each pool entry. Retaining a
    // std::string key in an unordered_map duplicates the whole FNamePool and
    // adds a node allocation per name, which can cost many MB in large games.
    // The final fname_to_string check keeps collisions exact.
    struct FNameReverseEntry { uint64_t hash; int32_t index; };
    static std::vector<FNameReverseEntry> s_fname_reverse_cache;
    static std::mutex s_fname_reverse_mutex;
    static bool s_fname_reverse_built = false;

    static uint64_t fname_reverse_hash(const std::string &name)
    {
        uint64_t h = 14695981039346656037ULL;
        for (unsigned char c : name) { h ^= c; h *= 1099511628211ULL; }
        return h;
    }

    // Build the full reverse cache by walking all FNamePool entries
    static void build_fname_reverse_cache()
    {
        if (s_fname_reverse_built)
            return;

        logger::log_info("REFLECT", "Building FName reverse cache...");
        int count = 0;
        walk_all_fnames([&](int32_t index, const std::string &name) {
            s_fname_reverse_cache.push_back({fname_reverse_hash(name), index});
            count++;
        });
        std::sort(s_fname_reverse_cache.begin(), s_fname_reverse_cache.end(),
                  [](const FNameReverseEntry &a, const FNameReverseEntry &b) {
                      return a.hash < b.hash || (a.hash == b.hash && a.index > b.index);
                  });
        s_fname_reverse_cache.shrink_to_fit();
        s_fname_reverse_built = true;
        logger::log_info("REFLECT", "FName reverse cache built: %d entries, %zu KiB compact index",
                         count, s_fname_reverse_cache.capacity() * sizeof(FNameReverseEntry) / 1024);
    }

    int32_t fname_string_to_index(const std::string &name)
    {
        std::lock_guard<std::mutex> lock(s_fname_reverse_mutex);

        // Build the compact index on first lookup.
        if (!s_fname_reverse_built)
            build_fname_reverse_cache();

        const uint64_t hash = fname_reverse_hash(name);
        auto it = std::lower_bound(s_fname_reverse_cache.begin(), s_fname_reverse_cache.end(), hash,
            [](const FNameReverseEntry &entry, uint64_t key) { return entry.hash < key; });
        for (; it != s_fname_reverse_cache.end() && it->hash == hash; ++it)
            if (fname_to_string(it->index) == name)
                return it->index;

        return 0; // Not found
    }

    // ═══ Object name helpers ════════════════════════════════════════════════
    std::string get_short_name(const ue::UObject *obj)
    {
        // Reject stale/garbage pointers BEFORE dereferencing. uobj_get_name_index()
        // reads obj+NAME_OFF, which SIGSEGVs on an unmapped pointer (e.g. a freed/stale
        // LuaUObject a mod still holds). ue::is_valid_ptr() alone is NOT enough — an
        // address like 0x3c00_0000_0000 is in-range yet unmapped; is_readable_ptr()
        // confirms the page is actually mapped. This was the tombstone crash
        // (reflection::get_short_name via a ProcessEvent hook during thumbstick input).
        if (!obj || !is_readable_ptr(obj))
            return "";
        int32_t name_idx = ue::uobj_get_name_index(obj);
        std::string name = fname_to_string(name_idx);
        int32_t number = ue::uobj_get_name_number(obj);
        if (number > 0)
        {
            name += "_" + std::to_string(number - 1);
        }
        return name;
    }

    std::string get_full_name(const ue::UObject *obj)
    {
        // uobj_get_outer(obj) below dereferences obj, so the same unmapped-pointer
        // guard as get_short_name applies here (and to every outer we walk).
        if (!obj || !is_readable_ptr(obj))
            return "";

        std::string result = get_short_name(obj);
        ue::UObject *outer = ue::uobj_get_outer(obj);

        // A corrupt/stale outer chain can cycle (A→B→A). Without a cap this loop
        // concatenates forever — unbounded allocation until bad_alloc/OOM. Real
        // chains are a handful deep and full paths are a few hundred chars; 32
        // levels / 4KB is far beyond anything legitimate.
        int depth = 0;
        while (outer && is_readable_ptr(outer) && ++depth <= 32 && result.size() < 4096)
        {
            std::string outer_name = get_short_name(outer);
            if (outer_name.empty())
                break;
            result = outer_name + "." + result;
            outer = ue::uobj_get_outer(outer);
        }

        return result;
    }

    std::string get_package_name(const ue::UObject *obj)
    {
        if (!obj || !is_readable_ptr(obj))
            return "UnknownPackage";
        // Walk the outer chain to the top-level UPackage. Same cycle hazard as
        // get_full_name: a corrupt chain that loops would spin this thread forever
        // (no allocation to fail us out) — cap the depth.
        const ue::UObject *current = obj;
        const ue::UObject *top = obj;
        int depth = 0;
        while (current && is_readable_ptr(current) && ++depth <= 32)
        {
            top = current;
            ue::UObject *outer = ue::uobj_get_outer(current);
            if (!outer || !is_readable_ptr(outer))
                break;
            current = outer;
        }
        std::string name = get_short_name(top);
        return name.empty() ? "UnknownPackage" : name;
    }

    // ═══ Get FFieldClass name (for property type classification) ════════════
    static std::string get_ffield_class_name(const ue::FField *field)
    {
        if (!field || !is_readable_ptr(field))
            return "";
        ue::FFieldClass *fc = ue::ffield_get_class(field);
        if (!is_readable_ptr(fc))
            return "";
        // FFieldClass has Name (FName) at offset 0x00
        int32_t name_idx = ue::read_field<int32_t>(fc, 0x00);
        return fname_to_string(name_idx);
    }

    // ═══ Property type classification ═══════════════════════════════════════
    PropType classify_property(const ue::FField *field)
    {
        std::string cn = get_ffield_class_name(field);
        if (cn.empty())
            return PropType::Unknown;

        if (cn == "BoolProperty")
            return PropType::BoolProperty;
        if (cn == "ByteProperty")
            return PropType::ByteProperty;
        if (cn == "Int8Property")
            return PropType::Int8Property;
        if (cn == "Int16Property")
            return PropType::Int16Property;
        if (cn == "IntProperty")
            return PropType::IntProperty;
        if (cn == "Int64Property")
            return PropType::Int64Property;
        if (cn == "UInt16Property")
            return PropType::UInt16Property;
        if (cn == "UInt32Property")
            return PropType::UInt32Property;
        if (cn == "UInt64Property")
            return PropType::UInt64Property;
        if (cn == "FloatProperty")
            return PropType::FloatProperty;
        if (cn == "DoubleProperty")
            return PropType::DoubleProperty;
        if (cn == "NameProperty")
            return PropType::NameProperty;
        if (cn == "StrProperty")
            return PropType::StrProperty;
        if (cn == "TextProperty")
            return PropType::TextProperty;
        if (cn == "ObjectProperty")
            return PropType::ObjectProperty;
        if (cn == "WeakObjectProperty")
            return PropType::WeakObjectProperty;
        if (cn == "LazyObjectProperty")
            return PropType::LazyObjectProperty;
        if (cn == "SoftObjectProperty")
            return PropType::SoftObjectProperty;
        if (cn == "ClassProperty")
            return PropType::ClassProperty;
        if (cn == "SoftClassProperty")
            return PropType::SoftClassProperty;
        if (cn == "InterfaceProperty")
            return PropType::InterfaceProperty;
        if (cn == "StructProperty")
            return PropType::StructProperty;
        if (cn == "ArrayProperty")
            return PropType::ArrayProperty;
        if (cn == "MapProperty")
            return PropType::MapProperty;
        if (cn == "SetProperty")
            return PropType::SetProperty;
        if (cn == "EnumProperty")
            return PropType::EnumProperty;
        if (cn == "DelegateProperty")
            return PropType::DelegateProperty;
        if (cn == "MulticastDelegateProperty")
            return PropType::MulticastDelegateProperty;
        if (cn == "MulticastInlineDelegateProperty")
            return PropType::MulticastInlineDelegateProperty;
        if (cn == "MulticastSparseDelegateProperty")
            return PropType::MulticastSparseDelegateProperty;
        if (cn == "FieldPathProperty")
            return PropType::FieldPathProperty;

        return PropType::Unknown;
    }

    static std::string prop_type_to_string(PropType pt)
    {
        switch (pt)
        {
        case PropType::BoolProperty:
            return "bool";
        case PropType::ByteProperty:
            return "uint8";
        case PropType::Int8Property:
            return "int8";
        case PropType::Int16Property:
            return "int16";
        case PropType::IntProperty:
            return "int32";
        case PropType::Int64Property:
            return "int64";
        case PropType::UInt16Property:
            return "uint16";
        case PropType::UInt32Property:
            return "uint32";
        case PropType::UInt64Property:
            return "uint64";
        case PropType::FloatProperty:
            return "float";
        case PropType::DoubleProperty:
            return "double";
        case PropType::NameProperty:
            return "FName";
        case PropType::StrProperty:
            return "FString";
        case PropType::TextProperty:
            return "FText";
        case PropType::ObjectProperty:
            return "UObject*";
        case PropType::WeakObjectProperty:
            return "TWeakObjectPtr";
        case PropType::LazyObjectProperty:
            return "TLazyObjectPtr";
        case PropType::SoftObjectProperty:
            return "TSoftObjectPtr";
        case PropType::ClassProperty:
            return "UClass*";
        case PropType::SoftClassProperty:
            return "TSoftClassPtr";
        case PropType::InterfaceProperty:
            return "FScriptInterface";
        case PropType::StructProperty:
            return "struct";
        case PropType::ArrayProperty:
            return "TArray";
        case PropType::MapProperty:
            return "TMap";
        case PropType::SetProperty:
            return "TSet";
        case PropType::EnumProperty:
            return "enum";
        case PropType::DelegateProperty:
            return "FDelegate";
        case PropType::MulticastDelegateProperty:
            return "FMulticastDelegate";
        case PropType::MulticastInlineDelegateProperty:
            return "FMulticastInlineDelegate";
        case PropType::MulticastSparseDelegateProperty:
            return "FMulticastSparseDelegate";
        case PropType::FieldPathProperty:
            return "FFieldPath";
        default:
            return "unknown";
        }
    }

    // ═══ Get inner type name for typed properties ═══════════════════════════
    static std::string get_inner_type_name(const ue::FProperty *prop, PropType pt)
    {
        switch (pt)
        {
        case PropType::ObjectProperty:
        case PropType::WeakObjectProperty:
        case PropType::LazyObjectProperty:
        case PropType::SoftObjectProperty:
        {
            ue::UClass *inner = ue::read_field<ue::UClass *>(prop, ue::fprop::OBJ_PROPERTY_CLASS_OFF());
            if (is_readable_ptr(inner))
            {
                return get_short_name(reinterpret_cast<const ue::UObject *>(inner));
            }
            return "";
        }
        case PropType::ClassProperty:
        {
            ue::UClass *meta = ue::read_field<ue::UClass *>(prop, ue::fprop::CLASS_META_CLASS_OFF());
            if (is_readable_ptr(meta))
            {
                return get_short_name(reinterpret_cast<const ue::UObject *>(meta));
            }
            return "";
        }
        case PropType::StructProperty:
        {
            ue::UStruct *inner = ue::read_field<ue::UStruct *>(prop, ue::fprop::STRUCT_INNER_STRUCT_OFF());
            if (is_readable_ptr(inner))
            {
                return get_short_name(reinterpret_cast<const ue::UObject *>(inner));
            }
            return "";
        }
        case PropType::EnumProperty:
        {
            // Some UE builds put the enum pointer at the adjacent layout
            // offset. A readable pointer alone can point to a different field
            // whose FName resolves to "None"; validate the UObject class.
            const uint32_t configured = ue::fprop::ENUM_PROP_ENUM_OFF();
            for (uint32_t off : {configured, uint32_t(0x78), uint32_t(0x80)}) {
                ue::UEnum *inner = ue::read_field<ue::UEnum *>(prop, off);
                if (!is_readable_ptr(inner)) continue;
                ue::UClass *inner_class = ue::uobj_get_class(reinterpret_cast<ue::UObject *>(inner));
                if (!is_readable_ptr(inner_class)) continue;
                const std::string class_name = get_short_name(reinterpret_cast<ue::UObject *>(inner_class));
                if (class_name != "Enum" && class_name != "UserDefinedEnum") continue;
                std::string name = get_short_name(reinterpret_cast<const ue::UObject *>(inner));
                if (!name.empty() && name != "None") return name;
            }
            return "";
        }
        case PropType::ArrayProperty:
        {
            ue::FProperty *inner = ue::read_field<ue::FProperty *>(prop, ue::fprop::ARRAY_INNER_OFF());
            if (is_readable_ptr(inner))
            {
                PropType inner_pt = classify_property(reinterpret_cast<const ue::FField *>(inner));
                return prop_type_to_string(inner_pt);
            }
            return "";
        }
        default:
            return "";
        }
    }

    // ═══ FBoolProperty extras layout (FieldSize/ByteOffset/ByteMask/FieldMask) ═══
    // The four uint8 extras pack directly after the FProperty base, whose size
    // differs between builds (stock UE5 0x70, PFX VR 1.13 0x74, UE4 0x78).
    // Pick the base where every sampled bool is a valid encoding:
    //   FieldSize in {1,2,4,8}, ByteOffset < FieldSize,
    //   ByteMask a single bit (bitfield) with FieldMask == ByteMask,
    //   or a native bool with ByteMask == FieldMask == 0xFF.
    static void detect_bool_layout(const ue::FField *first)
    {
        static bool locked = false;
        if (locked || !first)
            return;
        const uint32_t bases[] = {0x70, 0x74, 0x78, 0x7C};
        int best = -1, best_score = 0, runner_up = 0;
        for (int c = 0; c < 4; ++c)
        {
            int valid = 0, invalid = 0, bitfields = 0;
            for (const ue::FField *f = first; f && is_readable_ptr(f) && valid + invalid < 24; f = ue::ffield_get_next(f))
            {
                if (classify_property(f) != PropType::BoolProperty)
                    continue;
                uint8_t fs = ue::read_field<uint8_t>(f, bases[c]);
                uint8_t bo = ue::read_field<uint8_t>(f, bases[c] + 1);
                uint8_t bm = ue::read_field<uint8_t>(f, bases[c] + 2);
                uint8_t fm = ue::read_field<uint8_t>(f, bases[c] + 3);
                bool size_ok = fs == 1 || fs == 2 || fs == 4 || fs == 8;
                bool single_bit = bm != 0 && (bm & (bm - 1)) == 0;
                bool ok = size_ok && bo < fs &&
                          ((single_bit && fm == bm) || (bm == 0xFF && fm == 0xFF));
                if (ok) { ++valid; if (single_bit) ++bitfields; }
                else ++invalid;
            }
            if (valid < 2 || invalid > 0)
                continue;
            int score = valid * 4 + bitfields;
            if (score > best_score) { runner_up = best_score; best_score = score; best = c; }
            else if (score > runner_up) runner_up = score;
        }
        if (best < 0 || best_score == runner_up)
            return; // not enough bools here, or ambiguous: try the next struct
        uint32_t b = bases[best];
        if (ue::fprop::BOOL_FIELD_SIZE_OFF() != b)
            logger::log_info("REFLECT", "FBoolProperty extras auto-selected at +0x%X (was +0x%X) score=%d",
                             b, ue::fprop::BOOL_FIELD_SIZE_OFF(), best_score);
        ue::fprop::BOOL_FIELD_SIZE_OFF() = b;
        ue::fprop::BOOL_BYTE_OFFSET_OFF() = b + 1;
        ue::fprop::BOOL_BYTE_MASK_OFF() = b + 2;
        ue::fprop::BOOL_FIELD_MASK_OFF() = b + 3;
        locked = true;
    }

    // ═══ Walk properties of a UStruct ═══════════════════════════════════════
    std::vector<PropertyInfo> walk_properties(const ue::UStruct *ustruct, bool include_inherited)
    {
        std::vector<PropertyInfo> result;
        if (!ustruct)
            return result;

        const ue::UStruct *current = ustruct;
        while (current)
        {
            if (!is_readable_ptr(current))
            {
                logger::log_warn("REFLECT", "  walk_properties: UStruct 0x%lX is not readable — skipping",
                                 (unsigned long)current);
                break;
            }
            ue::FField *field = ue::ustruct_get_child_properties(current);
            // Safety: log and skip if ChildProperties points to unmapped memory
            if (field && !is_readable_ptr(field))
            {
                logger::log_warn("REFLECT", "  walk_properties: UStruct 0x%lX has unmapped ChildProperties 0x%lX — skipping",
                                 (unsigned long)current, (unsigned long)field);
                break;
            }
            // Select the scalar FProperty layout from live fields, independently
            // of the game name or the FName encoding. UE builds may change the
            // padding between ArrayDim and ElementSize without moving flags.
            static bool scalar_layout_locked = false;
            if (!scalar_layout_locked && field)
            {
                struct Layout { uint32_t dim, size, flags, offset; };
                const Layout candidates[] = {
                    {0x2C, 0x30, 0x38, 0x44}, // stock UE5
                    {0x30, 0x34, 0x38, 0x44}, // padded FField header
                    {0x34, 0x38, 0x40, 0x4C}, // stock UE4
                    {0x38, 0x3C, 0x40, 0x4C}, // padded UE4 header
                };
                auto expected_size = [](PropType type) -> int {
                    switch (type)
                    {
                    case PropType::BoolProperty: case PropType::ByteProperty: case PropType::Int8Property: return 1;
                    case PropType::Int16Property: case PropType::UInt16Property: return 2;
                    case PropType::IntProperty: case PropType::UInt32Property: case PropType::FloatProperty: return 4;
                    case PropType::Int64Property: case PropType::UInt64Property: case PropType::DoubleProperty:
                    case PropType::ObjectProperty: case PropType::ClassProperty: return 8;
                    case PropType::ArrayProperty: case PropType::StrProperty: return 16;
                    default: return 0;
                    }
                };
                int best = -1, best_score = -1000, runner_up = -1000;
                int32_t struct_size = ue::ustruct_get_properties_size(current);
                for (int c = 0; c < 4; ++c)
                {
                    int score = 0, samples = 0;
                    for (ue::FField *f = field; f && samples < 8 && is_readable_ptr(f); f = ue::ffield_get_next(f))
                    {
                        PropType type = classify_property(f);
                        if (type == PropType::Unknown) continue;
                        ++samples;
                        auto *p = reinterpret_cast<ue::FProperty *>(f);
                        int32_t dim = ue::read_field<int32_t>(p, candidates[c].dim);
                        int32_t size = ue::read_field<int32_t>(p, candidates[c].size);
                        int32_t offset = ue::read_field<int32_t>(p, candidates[c].offset);
                        if (dim == 1) score += 5;
                        else if (dim > 1 && dim <= 32) score += 1;
                        else { score -= 12; continue; }
                        if (size <= 0 || size > 65536) { score -= 12; continue; }
                        score += 2;
                        int expect = expected_size(type);
                        if (expect) score += size == expect ? 5 : -4;
                        if (offset >= 0 && struct_size > 0 && offset < struct_size &&
                            static_cast<int64_t>(offset) + size * dim <= struct_size + 64)
                            score += 3;
                        else score -= 4;
                    }
                    if (samples < 2) continue;
                    if (score > best_score) { runner_up = best_score; best_score = score; best = c; }
                    else if (score > runner_up) runner_up = score;
                }
                if (best >= 0 && best_score >= 12 && best_score - runner_up >= 4)
                {
                    const auto &l = candidates[best];
                    ue::fprop::ARRAY_DIM_OFF() = l.dim;
                    ue::fprop::ELEMENT_SIZE_OFF() = l.size;
                    ue::fprop::PROPERTY_FLAGS_OFF() = l.flags;
                    ue::fprop::OFFSET_INTERNAL_OFF() = l.offset;
                    scalar_layout_locked = true;
                    logger::log_info("REFLECT", "FProperty scalar layout auto-selected dim=0x%X size=0x%X flags=0x%X offset=0x%X score=%d margin=%d",
                                     l.dim, l.size, l.flags, l.offset, best_score, best_score-runner_up);
                }
            }
            detect_bool_layout(field);
            while (field && is_readable_ptr(field))
            {
                PropType pt = classify_property(field);
                if (pt != PropType::Unknown)
                {
                    PropertyInfo pi;
                    int32_t name_idx = ue::ffield_get_name_index(field);
                    pi.name = fname_to_string(name_idx);
                    pi.type = pt;
                    pi.raw = reinterpret_cast<ue::FProperty *>(const_cast<ue::FField *>(field));
                    pi.array_dim = ue::fprop_get_array_dim(pi.raw);
                    pi.offset = ue::fprop_get_offset(pi.raw);
                    pi.element_size = ue::fprop_get_element_size(pi.raw);
                    pi.flags = ue::fprop_get_flags(pi.raw);
                    if (pi.name == "m_profile" || pi.name == "MasteryProgress" || pi.name == "m_Tables" || pi.name == "TrophySlots")
                    {
                        const auto *b = reinterpret_cast<const uint8_t *>(field);
                        logger::log_info("FPROPDIAG", "%s field=%p arr/elem/off=%u/%u/%u values=%d/%d/%d words="
                                         "%08X %08X %08X %08X %08X %08X %08X %08X %08X %08X %08X %08X",
                                         pi.name.c_str(), field,
                                         ue::fprop::ARRAY_DIM_OFF(), ue::fprop::ELEMENT_SIZE_OFF(), ue::fprop::OFFSET_INTERNAL_OFF(),
                                         pi.array_dim, pi.element_size, pi.offset,
                                         *reinterpret_cast<const uint32_t *>(b+0x28), *reinterpret_cast<const uint32_t *>(b+0x2C),
                                         *reinterpret_cast<const uint32_t *>(b+0x30), *reinterpret_cast<const uint32_t *>(b+0x34),
                                         *reinterpret_cast<const uint32_t *>(b+0x38), *reinterpret_cast<const uint32_t *>(b+0x3C),
                                         *reinterpret_cast<const uint32_t *>(b+0x40), *reinterpret_cast<const uint32_t *>(b+0x44),
                                         *reinterpret_cast<const uint32_t *>(b+0x48), *reinterpret_cast<const uint32_t *>(b+0x4C),
                                         *reinterpret_cast<const uint32_t *>(b+0x50), *reinterpret_cast<const uint32_t *>(b+0x54));
                        if (pi.name == "TrophySlots")
                            logger::log_info("FPROPDIAG", "TrophySlots ext %p: %016llX %016llX %016llX %016llX %016llX %016llX",
                                field,
                                (unsigned long long)*reinterpret_cast<const uint64_t *>(b+0x60),
                                (unsigned long long)*reinterpret_cast<const uint64_t *>(b+0x68),
                                (unsigned long long)*reinterpret_cast<const uint64_t *>(b+0x70),
                                (unsigned long long)*reinterpret_cast<const uint64_t *>(b+0x78),
                                (unsigned long long)*reinterpret_cast<const uint64_t *>(b+0x80),
                                (unsigned long long)*reinterpret_cast<const uint64_t *>(b+0x88));
                    }

                    // Bool specifics
                    if (pt == PropType::BoolProperty)
                    {
                        pi.bool_field_size = ue::read_field<uint8_t>(field, ue::fprop::BOOL_FIELD_SIZE_OFF());
                        pi.bool_byte_offset = ue::read_field<uint8_t>(field, ue::fprop::BOOL_BYTE_OFFSET_OFF());
                        pi.bool_byte_mask = ue::read_field<uint8_t>(field, ue::fprop::BOOL_BYTE_MASK_OFF());
                        pi.bool_field_mask = ue::read_field<uint8_t>(field, ue::fprop::BOOL_FIELD_MASK_OFF());
                    }
                    else
                    {
                        pi.bool_field_size = 0;
                        pi.bool_byte_offset = 0;
                        pi.bool_byte_mask = 0;
                        pi.bool_field_mask = 0;
                    }

                    // Inner type name
                    pi.inner_type_name = get_inner_type_name(pi.raw, pt);
                    pi.inner_type_name2 = "";

                    if (pt == PropType::MapProperty)
                    {
                        ue::FProperty *val_prop = ue::read_field<ue::FProperty *>(field, ue::fprop::MAP_VALUE_PROP_OFF());
                        if (is_readable_ptr(val_prop))
                        {
                            PropType val_pt = classify_property(reinterpret_cast<const ue::FField *>(val_prop));
                            pi.inner_type_name2 = prop_type_to_string(val_pt);
                        }
                    }

                    result.push_back(pi);
                }

                field = ue::ffield_get_next(field);
            }

            if (include_inherited)
            {
                ue::UStruct *sup = ue::ustruct_get_super(current);
                current = (sup && is_readable_ptr(sup)) ? sup : nullptr;
            }
            else
            {
                break;
            }
        }

        return result;
    }

    // ═══ Walk functions of a UStruct ════════════════════════════════════════
    std::vector<FunctionInfo> walk_functions(const ue::UStruct *ustruct, bool include_inherited)
    {
        std::vector<FunctionInfo> result;
        if (!ustruct)
            return result;

        const ue::UStruct *current = ustruct;
        while (current)
        {
            // The struct pointer itself comes from Lua/C# callers and may be stale or
            // not a UStruct at all (seen: non-canonical 0xa632e6c969a3b652 -> SIGSEGV
            // reading Children). Validate before the first field read.
            if (!is_readable_ptr(current))
            {
                logger::log_warn("REFLECT", "  walk_functions: UStruct 0x%lX is not readable — skipping",
                                 (unsigned long)current);
                break;
            }
            ue::UField *child = ue::ustruct_get_children(current);
            // Safety: log and skip if Children points to unmapped memory
            if (child && !is_readable_ptr(child))
            {
                logger::log_warn("REFLECT", "  walk_functions: UStruct 0x%lX has unmapped Children 0x%lX — skipping",
                                 (unsigned long)current, (unsigned long)child);
                break;
            }
            while (child && is_readable_ptr(child))
            {
                // Check if this UField is a UFunction by examining its class
                ue::UClass *field_class = ue::uobj_get_class(reinterpret_cast<const ue::UObject *>(child));
                if (field_class && is_readable_ptr(field_class))
                {
                    std::string class_name = get_short_name(reinterpret_cast<const ue::UObject *>(field_class));
                    if (class_name == "Function" || class_name == "DelegateFunction")
                    {
                        ue::UFunction *func = reinterpret_cast<ue::UFunction *>(child);
                        FunctionInfo fi;
                        fi.name = get_short_name(reinterpret_cast<const ue::UObject *>(func));
                        fi.flags = ue::ufunc_get_flags(func);
                        fi.parms_size = ue::ufunc_get_parms_size(func);
                        fi.num_parms = ue::ufunc_get_num_parms(func);
                        fi.return_value_offset = ue::ufunc_get_return_value_offset(func);
                        fi.raw = func;
                        fi.return_prop = nullptr;
                        // Trace the native C++ implementation thunk (Func pointer).
                        // For FUNC_Native functions this is the engine's real
                        // native function — surfaced in the SDK dump + C# proxies
                        // so mods can call/hook it directly, not only via PE.
                        fi.native_func = ue::ufunc_get_func_ptr(func);

                        // Walk function parameters (properties of the UFunction itself)
                        fi.params = walk_properties(reinterpret_cast<const ue::UStruct *>(func), false);

                        // Diagnostic: if UFunction has params but walk_properties found none,
                        // ChildProperties is likely NULL — try scanning nearby offsets
                        if (fi.params.empty() && fi.num_parms > 0 && fi.parms_size > 0)
                        {
                            // ChildProperties might be at the wrong offset for this UE build.
                            // Try scanning offsets near the configured one.
                            uint32_t configured_off = ue::ustruct::CHILD_PROPERTIES_OFF();
                            for (uint32_t scan_off = 0x38; scan_off <= 0x70; scan_off += 8)
                            {
                                if (scan_off == configured_off)
                                    continue;
                                ue::FField *candidate = ue::read_field<ue::FField *>(func, scan_off);
                                if (candidate && is_readable_ptr(candidate))
                                {
                                    // Check if this looks like an FField by trying to classify it
                                    std::string cname = get_ffield_class_name(candidate);
                                    if (!cname.empty() && cname != "Unknown")
                                    {
                                        logger::log_warn("REFLECT",
                                                         "UFunction '%s' has %d params but ChildProperties@0x%X is NULL. "
                                                         "Found FField '%s' at offset 0x%X — CHILD_PROPERTIES_OFF may be wrong!",
                                                         fi.name.c_str(), fi.num_parms, configured_off,
                                                         cname.c_str(), scan_off);
                                        // Try walking from this offset
                                        uint32_t saved = ue::ustruct::CHILD_PROPERTIES_OFF();
                                        ue::ustruct::CHILD_PROPERTIES_OFF() = scan_off;
                                        fi.params = walk_properties(reinterpret_cast<const ue::UStruct *>(func), false);
                                        ue::ustruct::CHILD_PROPERTIES_OFF() = saved;
                                        if (!fi.params.empty())
                                        {
                                            logger::log_warn("REFLECT",
                                                             "  Auto-corrected: found %zu params at offset 0x%X for '%s'",
                                                             fi.params.size(), scan_off, fi.name.c_str());
                                        }
                                        break;
                                    }
                                }
                            }
                        }

                        // Find return property
                        for (auto &p : fi.params)
                        {
                            if (p.flags & ue::CPF_ReturnParm)
                            {
                                fi.return_prop = &p;
                                break;
                            }
                        }

                        result.push_back(fi);
                    }
                }

                child = ue::ufield_get_next(child);
            }

            if (include_inherited)
            {
                ue::UStruct *sup = ue::ustruct_get_super(current);
                current = (sup && is_readable_ptr(sup)) ? sup : nullptr;
            }
            else
            {
                break;
            }
        }

        return result;
    }

    // ═══ UObject iteration via GUObjectArray ════════════════════════════════
    static ue::UObject *get_object_at_index(int32_t index)
    {
        if (s_guobject_array == 0)
            return nullptr;

        // FChunkedFixedUObjectArray is EMBEDDED at GUObjectArray + 0x10
        // First field (offset 0x00 within embedded struct) = Objects** (pointer to chunk array)
        uintptr_t embedded_start = s_guobject_array + ue::GUOBJECTARRAY_TO_OBJECTS;
        uintptr_t obj_objects = ue::read_field<uintptr_t>(
            reinterpret_cast<const void *>(embedded_start), 0);

        if (!ue::is_valid_ptr(reinterpret_cast<const void *>(obj_objects)))
            return nullptr;

        // Chunked array: each chunk holds FUOBJECTITEM_CHUNK_SIZE items
        int32_t chunk_idx = index / static_cast<int32_t>(ue::FUOBJECTITEM_CHUNK_SIZE);
        int32_t within_chunk = index % static_cast<int32_t>(ue::FUOBJECTITEM_CHUNK_SIZE);

        // Read chunk pointer: ObjObjects.Objects + chunk_idx * 8
        uintptr_t chunk_ptr = ue::read_field<uintptr_t>(
            reinterpret_cast<const void *>(obj_objects), chunk_idx * 8);

        if (!ue::is_valid_ptr(reinterpret_cast<const void *>(chunk_ptr)))
            return nullptr;

        // Read UObject* from within chunk: chunk_ptr + within_chunk * FUOBJECTITEM_SIZE
        uintptr_t item_addr = chunk_ptr + static_cast<uintptr_t>(within_chunk) * FUOBJECTITEM_SIZE;
        ue::UObject *obj = ue::read_field<ue::UObject *>(
            reinterpret_cast<const void *>(item_addr), 0);

        return obj;
    }

    static int32_t get_num_elements()
    {
        if (s_guobject_array == 0)
            return 0;
        // FChunkedFixedUObjectArray is EMBEDDED at GUObjectArray + 0x10
        // NumElements is at offset 0x14 within the embedded struct
        uintptr_t embedded_start = s_guobject_array + ue::GUOBJECTARRAY_TO_OBJECTS;
        return ue::read_field<int32_t>(
            reinterpret_cast<const void *>(embedded_start), ue::TUOBJECTARRAY_NUM_ELEMENTS);
    }

    // ═══ Check if a UObject is a UClass ═════════════════════════════════════
    static bool is_uclass(const ue::UObject *obj)
    {
        if (!obj || !ue::is_valid_ptr(obj))
            return false;
        ue::UClass *cls = ue::uobj_get_class(obj);
        if (!cls || !ue::is_valid_ptr(cls))
            return false;
        std::string class_name = get_short_name(reinterpret_cast<const ue::UObject *>(cls));
        return (class_name == "Class" || class_name == "BlueprintGeneratedClass" || class_name == "WidgetBlueprintGeneratedClass" || class_name == "AnimBlueprintGeneratedClass");
    }

    static bool is_ustruct(const ue::UObject *obj)
    {
        if (!obj || !ue::is_valid_ptr(obj))
            return false;
        ue::UClass *cls = ue::uobj_get_class(obj);
        if (!cls || !ue::is_valid_ptr(cls))
            return false;
        std::string class_name = get_short_name(reinterpret_cast<const ue::UObject *>(cls));
        return (class_name == "ScriptStruct");
    }

    static bool is_uenum(const ue::UObject *obj)
    {
        if (!obj || !ue::is_valid_ptr(obj))
            return false;
        ue::UClass *cls = ue::uobj_get_class(obj);
        if (!cls || !ue::is_valid_ptr(cls))
            return false;
        std::string class_name = get_short_name(reinterpret_cast<const ue::UObject *>(cls));
        return (class_name == "Enum" || class_name == "UserDefinedEnum");
    }

    // ═══ Init ═══════════════════════════════════════════════════════════════
    void init()
    {
        // Resolve GUObjectArray pointer
        if (symbols::GUObjectArray)
        {
            s_guobject_array = reinterpret_cast<uintptr_t>(symbols::GUObjectArray);
            logger::log_info("REFLECT", "GUObjectArray at 0x%lX", (unsigned long)s_guobject_array);

            // Diagnostic: read and log the embedded FChunkedFixedUObjectArray fields
            uintptr_t embedded = s_guobject_array + ue::GUOBJECTARRAY_TO_OBJECTS;
            uintptr_t obj_ptrs = ue::read_field<uintptr_t>(reinterpret_cast<const void *>(embedded), 0);
            int32_t num_elements = ue::read_field<int32_t>(
                reinterpret_cast<const void *>(embedded), ue::TUOBJECTARRAY_NUM_ELEMENTS);
            int32_t max_elements = ue::read_field<int32_t>(
                reinterpret_cast<const void *>(embedded), ue::TUOBJECTARRAY_NUM_ELEMENTS + 4);

            logger::log_info("REFLECT", "  Embedded FChunkedFixedUObjectArray at 0x%lX", (unsigned long)embedded);
            // Check if Objects** looks like a real heap pointer (arm64 Android: 0x7a+ range)
            bool obj_ptrs_valid = obj_ptrs > 0x700000000ULL && obj_ptrs < 0x800000000000ULL;
            logger::log_info("REFLECT", "  Objects**: 0x%lX (%s)",
                             (unsigned long)obj_ptrs,
                             obj_ptrs_valid ? "valid" : "INVALID/uninitialized");
            logger::log_info("REFLECT", "  NumElements: %d", num_elements);
            logger::log_info("REFLECT", "  MaxElements(+4): %d", max_elements);

            // Only probe further if Objects** is a real heap pointer
            // GUObjectArray may not be populated yet — deferred thread handles the wait
            if (obj_ptrs_valid)
            {
                uintptr_t chunk0 = ue::read_field<uintptr_t>(reinterpret_cast<const void *>(obj_ptrs), 0);
                logger::log_info("REFLECT", "  Chunk[0]: 0x%lX (%s)",
                                 (unsigned long)chunk0,
                                 ue::is_valid_ptr(reinterpret_cast<const void *>(chunk0)) ? "valid" : "INVALID");

                if (ue::is_valid_ptr(reinterpret_cast<const void *>(chunk0)))
                {
                    ue::UObject *first_obj = ue::read_field<ue::UObject *>(
                        reinterpret_cast<const void *>(chunk0), 0);
                    logger::log_info("REFLECT", "  Object[0]: 0x%lX (%s)",
                                     (unsigned long)first_obj,
                                     (first_obj && ue::is_valid_ptr(first_obj)) ? "valid" : "INVALID/null");
                }
            }
            else
            {
                logger::log_warn("REFLECT", "  Objects** not populated yet — deferred thread will wait for engine init");
            }
        }
        else
        {
            logger::log_error("REFLECT", "GUObjectArray is null — cannot walk objects");
            return;
        }

        // Resolve GNames → FNamePool
        if (symbols::GNames)
        {
            uintptr_t gnames_addr = reinterpret_cast<uintptr_t>(symbols::GNames);

            // Resolve GNames → FNamePool base. Depending on how GNames was discovered it
            // may BE the FNamePool object (the structural .bss finder returns the pool base
            // directly) or a wrapper whose FNamePool sits at a fixed offset
            // (GNNAMES_TO_FNAMEPOOL, e.g. 0x30 on some profiles). Rather than trust one
            // convention, try the configured offset first then a small set of known
            // candidates, and LOCK onto whichever makes FName[0] resolve to "None" (index 0
            // is always NAME_None). This self-corrects across GNames-discovery methods.
            const int32_t cand_offsets[] = {
                static_cast<int32_t>(ue::GNNAMES_TO_FNAMEPOOL), 0x0, 0x30, 0x10, 0x8};
            bool name_ok = false;
            static bool s_case_layout_applied = false;
            for (int32_t off : cand_offsets)
            {
                s_fname_pool = gnames_addr + off;
                // Probe both entry encodings against NAME_None before walking
                // any game names. Keep the selected format for every later read.
                for (int format = 0; format < 2 && !name_ok; ++format)
                {
                    ue::FNAMENTRY_HEADER_OFFSET = format ? 4 : 0;
                    ue::FNAMENTRY_HEADER_SIZE = format ? 6 : 2;
                    ue::FNAMENTRY_LEN_SHIFT = format ? 1 : 6;
                    ue::FNAME_STRIDE = format ? 4 : 2;
                    std::string test = fname_to_string(0);
                    if (test == "None" || test == "none")
                    {
                        if (format && !s_case_layout_applied)
                        {
                            // WITH_CASE_PRESERVING_NAME adds a display index to
                            // UObject::NamePrivate. Alignment grows UObject by
                            // 8 bytes, shifting all derived UField/UStruct data.
                            ue::uobj::OUTER_PRIVATE = 0x28;
                            ue::ufield::NEXT = 0x30;
                            ue::ustruct::SUPER_STRUCT_OFF() += 8;
                            ue::ustruct::CHILDREN_OFF() += 8;
                            ue::ustruct::CHILD_PROPERTIES_OFF() += 8;
                            ue::ustruct::PROPERTIES_SIZE_OFF() += 8;
                            ue::ustruct::SCRIPT_OFF() += 8;
                            ue::ustruct::DESTRUCTOR_LINK_OFF() += 8;
                            ue::ufunc::FUNCTION_FLAGS_OFF() += 8;
                            ue::ufunc::NUM_PARMS_OFF() += 8;
                            ue::ufunc::PARMS_SIZE_OFF() += 8;
                            ue::ufunc::RETURN_VALUE_OFFSET_OFF() += 8;
                            ue::ufunc::FUNC_PTR_OFF() += 8;
                            s_case_layout_applied = true;
                        }
                        logger::log_info("REFLECT",
                                         "FNamePool at 0x%lX (GNames + 0x%X), format=%s — FName[0]=\"None\" OK",
                                         (unsigned long)s_fname_pool, off,
                                         format ? "prefixed" : "classic");
                        name_ok = true;
                    }
                }
                if (name_ok) break;
            }
            if (!name_ok)
            {
                s_fname_pool = gnames_addr + ue::GNNAMES_TO_FNAMEPOOL;
                logger::log_warn("REFLECT",
                                 "FName[0] != \"None\" at any candidate offset — name resolution may be "
                                 "misconfigured (GNames=0x%lX, using +0x%X)",
                                 (unsigned long)gnames_addr, ue::GNNAMES_TO_FNAMEPOOL);
            }

            // Walk the first few REAL FNamePool entries (matching UE4Dumper's DumpBlocks423 logic)
            // FName indices are NOT sequential — they encode byte position in block.
            // Must iterate packed entries by reading each header to compute the next valid index.
            {
                uintptr_t blocks_base = s_fname_pool + ue::FNAMEPOOL_TO_BLOCKS;
                uintptr_t block0_ptr = ue::read_field<uintptr_t>(
                    reinterpret_cast<const void *>(blocks_base), 0);

                if (block0_ptr && ue::is_valid_ptr(reinterpret_cast<const void *>(block0_ptr)))
                {
                    // Read CurrentByteCursor to know block 0 size
                    uint32_t current_block = ue::read_field<uint32_t>(
                        reinterpret_cast<const void *>(s_fname_pool), ue::FNAMEPOOL_CURRENT_BLOCK);
                    uint32_t current_byte = ue::read_field<uint32_t>(
                        reinterpret_cast<const void *>(s_fname_pool), ue::FNAMEPOOL_CURRENT_BYTE);
                    uint32_t block0_size = (current_block == 0) ? current_byte : (ue::FNAME_STRIDE * 65536);

                    logger::log_info("REFLECT", "FNamePool: CurrentBlock=%u CurrentByteCursor=%u Block0Size=%u",
                                     current_block, current_byte, block0_size);

                    uintptr_t it = block0_ptr;
                    uintptr_t end = block0_ptr + block0_size - ue::FNAMENTRY_HEADER_SIZE;
                    int entry_count = 0;
                    int max_test = 8; // show first 8 real entries

                    while (it < end && entry_count < max_test)
                    {
                        uint16_t header = *reinterpret_cast<const uint16_t *>(it + ue::FNAMENTRY_HEADER_OFFSET);
                        int str_len = header >> ue::FNAMENTRY_LEN_SHIFT;
                        if (str_len <= 0)
                            break; // null terminator entry
                        if (str_len >= 250)
                            break; // sanity

                        bool wide = (header & 1) != 0;

                        // Compute the FName ComparisonIndex for this entry
                        uint32_t byte_offset = static_cast<uint32_t>(it - block0_ptr);
                        uint32_t fname_index = byte_offset / ue::FNAME_STRIDE;

                        std::string name = fname_to_string(static_cast<int32_t>(fname_index));
                        logger::log_info("REFLECT", "FName[0x%X] = \"%s\" (len=%d%s)",
                                         fname_index, name.c_str(), str_len, wide ? " wide" : "");
                        entry_count++;

                        // Advance to next entry: header_size + string_bytes, aligned to stride
                        uint16_t total_bytes = ue::FNAMENTRY_HEADER_SIZE +
                                               str_len * (wide ? sizeof(uint16_t) : sizeof(char));
                        it += (total_bytes + ue::FNAME_STRIDE - 1u) & ~(ue::FNAME_STRIDE - 1u);
                    }

                    logger::log_info("REFLECT", "FNamePool walk: %d entries verified OK", entry_count);
                }
                else
                {
                    logger::log_error("REFLECT", "FNamePool Blocks[0] is null/invalid — name resolution broken");
                }
            }
        }
        else
        {
            logger::log_error("REFLECT", "GNames is null — cannot resolve FNames");

            // UE4 stripped fallback: some builds export GNameBlocksDebug but not GNames.
            // GNameBlocksDebug typically points to FNamePool::Entries.Blocks (pool + 0x10).
            // Try both interpretations:
            //   1) symbol is a pointer variable -> dereference to Blocks base
            //   2) symbol address itself is Blocks base
            logger::log_info("REFLECT", "Attempting GNameBlocksDebug fallback...");
            void *gname_blocks_sym = symbols::resolve("GNameBlocksDebug");
            if (!gname_blocks_sym)
                gname_blocks_sym = symbols::resolve("_ZL16GNameBlocksDebug");
            if (!gname_blocks_sym)
                gname_blocks_sym = symbols::resolve("_ZN12GNameBlocksDebugE");
            if (gname_blocks_sym)
            {
                uintptr_t sym_addr = reinterpret_cast<uintptr_t>(gname_blocks_sym);
                uintptr_t blocks_candidates[2] = {0, sym_addr};

                if (ue::is_valid_ptr(reinterpret_cast<const void *>(sym_addr)))
                {
                    blocks_candidates[0] = ue::read_field<uintptr_t>(
                        reinterpret_cast<const void *>(sym_addr), 0);
                }

                bool recovered = false;
                for (uintptr_t blocks_base : blocks_candidates)
                {
                    if (!blocks_base || !ue::is_valid_ptr(reinterpret_cast<const void *>(blocks_base)))
                        continue;

                    uintptr_t block0_ptr = ue::read_field<uintptr_t>(
                        reinterpret_cast<const void *>(blocks_base), 0);
                    if (!block0_ptr || !ue::is_valid_ptr(reinterpret_cast<const void *>(block0_ptr)))
                        continue;

                    uintptr_t candidate_pool = blocks_base - ue::FNAMEPOOL_TO_BLOCKS;
                    s_fname_pool = candidate_pool;

                    std::string probe = fname_to_string(0);
                    if (probe == "None" || probe == "none")
                    {
                        logger::log_info("REFLECT", "Recovered FNamePool via GNameBlocksDebug: pool=0x%lX blocks=0x%lX",
                                         (unsigned long)s_fname_pool,
                                         (unsigned long)blocks_base);
                        recovered = true;
                        break;
                    }
                }

                if (!recovered)
                {
                    s_fname_pool = 0;
                    logger::log_error("REFLECT", "GNameBlocksDebug fallback failed — name resolution still unavailable");
                }
            }
            else
            {
                logger::log_error("REFLECT", "GNameBlocksDebug symbol not resolved — no FName fallback available");
            }
        }
    }

    // ═══ Walk all objects ═══════════════════════════════════════════════════
    void walk_all()
    {
        // Serialize concurrent walkers (boot defer thread vs bridge refresh).
        std::lock_guard<std::mutex> walk_lock(s_walk_mutex);

        // Snapshot process memory map for safe pointer validation
        build_memory_map();

        // Build into a fresh snapshot; readers keep using the published one
        // untouched until the atomic swap at the end.
        Snapshot *fresh = new Snapshot();

        // Publish only when the reflected type graph changed. A repeated bridge
        // refresh used to retire a full copy of the same graph forever, which
        // accumulated native heap even though no reader needed the duplicate.
        // Changed snapshots still remain retired because readers can hold raw
        // references into them.
        auto publish = [&]()
        {
            Snapshot *old = s_snap.load(std::memory_order_relaxed);
            bool same = old && old->classes.size() == fresh->classes.size()
                && old->structs.size() == fresh->structs.size()
                && old->enums.size() == fresh->enums.size();
            if (same)
            {
                for (size_t i = 0; i < fresh->classes.size() && same; ++i)
                {
                    same = old->classes[i].raw == fresh->classes[i].raw
                        && old->classes[i].name == fresh->classes[i].name
                        && old->classes[i].properties_size == fresh->classes[i].properties_size
                        && old->classes[i].properties.size() == fresh->classes[i].properties.size()
                        && old->classes[i].functions.size() == fresh->classes[i].functions.size();
                    for (size_t j = 0; j < fresh->classes[i].properties.size() && same; ++j)
                        same = old->classes[i].properties[j].raw == fresh->classes[i].properties[j].raw
                            && old->classes[i].properties[j].offset == fresh->classes[i].properties[j].offset;
                    for (size_t j = 0; j < fresh->classes[i].functions.size() && same; ++j)
                        same = old->classes[i].functions[j].raw == fresh->classes[i].functions[j].raw;
                }
                for (size_t i = 0; i < fresh->structs.size() && same; ++i)
                {
                    same = old->structs[i].raw == fresh->structs[i].raw
                        && old->structs[i].name == fresh->structs[i].name
                        && old->structs[i].properties_size == fresh->structs[i].properties_size
                        && old->structs[i].properties.size() == fresh->structs[i].properties.size();
                    for (size_t j = 0; j < fresh->structs[i].properties.size() && same; ++j)
                        same = old->structs[i].properties[j].raw == fresh->structs[i].properties[j].raw
                            && old->structs[i].properties[j].offset == fresh->structs[i].properties[j].offset;
                }
                for (size_t i = 0; i < fresh->enums.size() && same; ++i)
                    same = old->enums[i].raw == fresh->enums[i].raw
                        && old->enums[i].name == fresh->enums[i].name
                        && old->enums[i].values.size() == fresh->enums[i].values.size();
            }
            if (same)
            {
                delete fresh;
                return;
            }
            s_retired.push_back(old);
            s_snap.store(fresh, std::memory_order_release);
        };

        s_object_count = get_num_elements();
        logger::log_info("REFLECT", "Walking GUObjectArray — %d objects found", s_object_count);

        if (s_object_count <= 0)
        {
            // Extra diagnostics: try reading memory at a few different offsets
            uintptr_t guoa = s_guobject_array;
            logger::log_error("REFLECT", "NumElements is %d — dumping GUObjectArray memory for diagnostics", s_object_count);
            for (int off = 0; off < 0x40; off += 4)
            {
                int32_t val = ue::read_field<int32_t>(reinterpret_cast<const void *>(guoa), off);
                uintptr_t val64 = ue::read_field<uintptr_t>(reinterpret_cast<const void *>(guoa), off);
                logger::log_info("REFLECT", "  GUObjectArray+0x%02X: int32=%d (0x%08X) / ptr=0x%lX",
                                 off, val, (unsigned)val, (unsigned long)val64);
            }
            publish();
            return;
        }

        int class_count = 0;
        int struct_count = 0;
        int enum_count = 0;
        int null_count = 0;
        int invalid_count = 0;
        (void)0; // unmapped_count removed — was unused

        for (int32_t i = 0; i < s_object_count; i++)
        {
            ue::UObject *obj = get_object_at_index(i);
            if (!obj)
            {
                null_count++;
                continue;
            }
            if (!is_readable_ptr(obj))
            {
                invalid_count++;
                continue;
            }

            // Log first 10 objects for diagnostics
            if (i < 10)
            {
                std::string dbg_name = get_short_name(obj);
                ue::UClass *dbg_cls = ue::uobj_get_class(obj);
                std::string dbg_cls_name = dbg_cls ? get_short_name(reinterpret_cast<const ue::UObject *>(dbg_cls)) : "???";
                logger::log_info("REFLECT", "  Object[%d]: 0x%lX name=\"%s\" class=\"%s\"",
                                 i, (unsigned long)obj, dbg_name.c_str(), dbg_cls_name.c_str());
            }

            // Progress logging every 50000 objects
            if (i > 0 && (i % 50000) == 0)
            {
                logger::log_info("REFLECT", "  ... processed %d/%d objects (%d classes, %d structs, %d enums, %d null, %d invalid)",
                                 i, s_object_count, class_count, struct_count, enum_count, null_count, invalid_count);
            }

            // Skip Default__ objects
            std::string name = get_short_name(obj);
            if (name.empty())
                continue;
            if (ue::is_default_object(name.c_str()))
                continue;

            if (is_uclass(obj))
            {
                // This is a UClass — extract class info
                ue::UClass *cls = reinterpret_cast<ue::UClass *>(obj);
                ClassInfo ci;
                ci.name = name;
                ci.full_name = get_full_name(obj);
                ci.package_name = get_package_name(obj);
                ci.raw = cls;
                ci.properties_size = ue::ustruct_get_properties_size(reinterpret_cast<const ue::UStruct *>(cls));

                // Parent class
                ue::UStruct *super = ue::ustruct_get_super(reinterpret_cast<const ue::UStruct *>(cls));
                if (super && is_readable_ptr(super))
                {
                    ci.parent_name = get_short_name(reinterpret_cast<const ue::UObject *>(super));
                }

                // Check if blueprint
                ue::UClass *meta_class = ue::uobj_get_class(obj);
                std::string meta_name = get_short_name(reinterpret_cast<const ue::UObject *>(meta_class));
                ci.is_blueprint = (meta_name == "BlueprintGeneratedClass" || meta_name == "WidgetBlueprintGeneratedClass" || meta_name == "AnimBlueprintGeneratedClass");

                // Walk own properties and functions
                ci.properties = walk_properties(reinterpret_cast<const ue::UStruct *>(cls), false);
                ci.functions = walk_functions(reinterpret_cast<const ue::UStruct *>(cls), false);

                fresh->class_map[ci.name] = fresh->classes.size();
                fresh->classes.push_back(ci);
                class_count++;
            }
            else if (is_ustruct(obj))
            {
                ue::UStruct *st = reinterpret_cast<ue::UStruct *>(obj);
                StructInfo si;
                si.name = name;
                si.package_name = get_package_name(obj);
                si.raw = st;
                si.properties_size = ue::ustruct_get_properties_size(st);

                ue::UStruct *super = ue::ustruct_get_super(st);
                if (super && is_readable_ptr(super))
                {
                    si.parent_name = get_short_name(reinterpret_cast<const ue::UObject *>(super));
                }

                si.properties = walk_properties(st, false);

                fresh->struct_map[si.name] = fresh->structs.size();
                fresh->structs.push_back(si);
                struct_count++;
            }
            else if (is_uenum(obj))
            {
                ue::UEnum *ue_enum = reinterpret_cast<ue::UEnum *>(obj);
                EnumInfo ei;
                ei.name = name;
                ei.package_name = get_package_name(obj);
                ei.raw = ue_enum;

                // Read enum values: TArray<TPair<FName,int64>> at offset 0x40
                uintptr_t data_ptr = ue::read_field<uintptr_t>(ue_enum, ue::uenum::NAMES_DATA);
                int32_t num_values = ue::read_field<int32_t>(ue_enum, ue::uenum::NAMES_NUM);

                if (is_readable_ptr(reinterpret_cast<const void *>(data_ptr)) && num_values > 0 && num_values < 10000)
                {
                    for (int32_t j = 0; j < num_values; j++)
                    {
                        uintptr_t entry = data_ptr + j * ue::uenum::ENUM_ENTRY_SIZE;
                        int32_t value_name_idx = ue::read_field<int32_t>(reinterpret_cast<const void *>(entry), 0);
                        int64_t value = ue::read_field<int64_t>(reinterpret_cast<const void *>(entry), 8);
                        std::string value_name = fname_to_string(value_name_idx);

                        // Strip the enum class prefix (e.g. "ECollisionChannel::ECC_WorldStatic" → "ECC_WorldStatic")
                        size_t sep = value_name.find("::");
                        if (sep != std::string::npos)
                        {
                            value_name = value_name.substr(sep + 2);
                        }

                        // Skip the _MAX sentinel value
                        if (value_name.size() >= 4 && value_name.substr(value_name.size() - 4) == "_MAX")
                            continue;

                        ei.values.push_back({value_name, value});
                    }
                }

                fresh->enum_map[ei.name] = fresh->enums.size();
                fresh->enums.push_back(ei);
                enum_count++;
            }
        }

        logger::log_info("REFLECT", "Walk complete: %d classes, %d structs, %d enums (null=%d, invalid=%d)",
                         class_count, struct_count, enum_count, null_count, invalid_count);

        publish();
    }

    // ═══ Getters ════════════════════════════════════════════════════════════
    // Each call pins the snapshot current at that moment; references and
    // pointers returned remain valid forever (snapshots are never freed), they
    // just go stale relative to a later re-walk.
    const std::vector<ClassInfo> &get_classes() { return snap()->classes; }
    const std::vector<StructInfo> &get_structs() { return snap()->structs; }
    const std::vector<EnumInfo> &get_enums() { return snap()->enums; }

    ClassInfo *find_class(const std::string &name)
    {
        Snapshot *s = snap();
        auto it = s->class_map.find(name);
        if (it != s->class_map.end())
            return &s->classes[it->second];
        return nullptr;
    }

    StructInfo *find_struct(const std::string &name)
    {
        Snapshot *s = snap();
        auto it = s->struct_map.find(name);
        if (it != s->struct_map.end())
            return &s->structs[it->second];
        return nullptr;
    }

    EnumInfo *find_enum(const std::string &name)
    {
        Snapshot *s = snap();
        auto it = s->enum_map.find(name);
        if (it != s->enum_map.end())
            return &s->enums[it->second];
        return nullptr;
    }

    ue::UObject *find_object_by_name(const std::string &name)
    {
        int32_t count = get_num_elements();
        for (int32_t i = 0; i < count; i++)
        {
            ue::UObject *obj = get_object_at_index(i);
            if (!obj || !ue::is_valid_ptr(obj))
                continue;
            std::string obj_name = get_short_name(obj);
            if (obj_name == name)
                return obj;
        }
        return nullptr;
    }

    ue::UObject *find_object_by_path(const std::string &path)
    {
        if (path.empty())
            return nullptr;

        // Parse the path to extract the short name (last component after '.' or '/')
        // Examples:
        //   "/Script/Engine.PlayerController" → short="PlayerController", pkg="Engine"
        //   "/Script/Engine.Default__PlayerController" → short="Default__PlayerController"
        //   "/Game/Maps/MainLevel.MainLevel" → short="MainLevel"
        //   "PlayerController" → short="PlayerController" (no package)
        std::string short_name;
        std::string package_name;

        // Strip /Script/ or /Game/ prefix
        std::string work = path;
        if (work.compare(0, 8, "/Script/") == 0)
            work = work.substr(8);
        else if (work.compare(0, 6, "/Game/") == 0)
            work = work.substr(6);
        else if (work[0] == '/')
            work = work.substr(1);

        // Split on last '.' to get package.shortname
        size_t dot = work.rfind('.');
        if (dot != std::string::npos)
        {
            package_name = work.substr(0, dot);
            short_name = work.substr(dot + 1);
        }
        else
        {
            short_name = work;
        }

        if (short_name.empty())
            return nullptr;

        // First try: exact match via find_class_ptr (fast, uses cached class list)
        if (!package_name.empty())
        {
            ue::UClass *cls = find_class_ptr(short_name);
            if (cls)
            {
                // Verify package matches if specified
                std::string obj_pkg = get_package_name(reinterpret_cast<const ue::UObject *>(cls));
                // Package names: "/Script/Engine" outer chain gives us "Engine"
                if (obj_pkg == package_name || package_name.empty())
                    return reinterpret_cast<ue::UObject *>(cls);
            }
        }

        // Second try: scan GUObjectArray for exact short name match
        // For full path matching, also verify the outer chain
        int32_t count = get_num_elements();
        ue::UObject *best_match = nullptr;

        for (int32_t i = 0; i < count; i++)
        {
            ue::UObject *obj = get_object_at_index(i);
            if (!obj || !ue::is_valid_ptr(obj))
                continue;
            std::string obj_name = get_short_name(obj);
            if (obj_name != short_name)
                continue;

            // Short name matches — if no package filter, return first match
            if (package_name.empty())
                return obj;

            // Verify package/outer chain matches
            std::string obj_pkg = get_package_name(obj);
            if (obj_pkg == package_name)
                return obj;

            // Also check outer name (for sub-objects)
            ue::UObject *outer = ue::uobj_get_outer(obj);
            if (outer && ue::is_valid_ptr(outer))
            {
                std::string outer_name = get_short_name(outer);
                if (outer_name == package_name)
                    return obj;
            }

            // Keep as fallback in case nothing else matches
            if (!best_match)
                best_match = obj;
        }

        return best_match;
    }

    ue::UClass *find_class_ptr(const std::string &name)
    {
        auto *ci = find_class(name);
        if (ci)
            return ci->raw;

        // Accept caller passing BP_Class without/with _C.
        if (name.size() > 2 && name.substr(name.size() - 2) == "_C")
        {
            auto *ci2 = find_class(name.substr(0, name.size() - 2));
            if (ci2)
                return ci2->raw;
        }
        else
        {
            auto *ci2 = find_class(name + "_C");
            if (ci2)
                return ci2->raw;
        }

        // Runtime-loaded Blueprint classes are absent from the boot snapshot.
        // Keep their GUObjectArray slot, not just the pointer: a slot check
        // invalidates the entry after GC without rescanning the entire world.
        static std::mutex runtime_class_mutex;
        static std::unordered_map<std::string, std::pair<int32_t, ue::UClass *>> runtime_classes;
        static std::unordered_map<std::string, std::pair<int32_t, std::chrono::steady_clock::time_point>> absent_classes;
        const int32_t live_count = get_num_elements();
        {
            std::lock_guard<std::mutex> lock(runtime_class_mutex);
            auto it = runtime_classes.find(name);
            if (it != runtime_classes.end())
            {
                auto *live = get_object_at_index(it->second.first);
                if (live == reinterpret_cast<ue::UObject *>(it->second.second))
                    return it->second.second;
                runtime_classes.erase(it);
            }
            auto absent = absent_classes.find(name);
            if (absent != absent_classes.end() && absent->second.first == live_count &&
                std::chrono::steady_clock::now() - absent->second.second < std::chrono::seconds(1))
                return nullptr;
        }

        // Fallback: scan GUObjectArray
        int32_t count = get_num_elements();
        for (int32_t i = 0; i < count; i++)
        {
            ue::UObject *obj = get_object_at_index(i);
            if (!obj || !ue::is_valid_ptr(obj))
                continue;
            if (!is_uclass(obj))
                continue;

            std::string obj_name = get_short_name(obj);
            if (type_name_matches(name, obj_name))
            {
                auto *found = reinterpret_cast<ue::UClass *>(obj);
                std::lock_guard<std::mutex> lock(runtime_class_mutex);
                runtime_classes[name] = {i, found};
                absent_classes.erase(name);
                return found;
            }
        }

        // UE may load a Blueprint after the boot snapshot. A short negative
        // cache prevents repeated full-world scans while still retrying when
        // the object count changes or the timeout expires.
        {
            std::lock_guard<std::mutex> lock(runtime_class_mutex);
            absent_classes[name] = {count, std::chrono::steady_clock::now()};
        }

        return nullptr;
    }

    // FindFirstOf is called from bridge commands and mod status/poll code on the
    // game thread. A full GUObjectArray walk is ~25 ms on PFXVR (500k objects) —
    // 2-3 dropped VR frames per call. Cache the last hit per class name together
    // with its array index and revalidate it in O(1): the same pointer must still
    // occupy that slot with the same class and no unsafe lifecycle flags. A GC'd
    // object frees its slot (pointer changes / destroy flags), so a stale entry
    // can never be returned; only a miss pays for the scan.
    static constexpr int32_t FIRST_INSTANCE_UNSAFE =
        ue::RF_ClassDefaultObject | ue::RF_ArchetypeObject | ue::RF_BeginDestroyed |
        ue::RF_FinishDestroyed | ue::RF_NeedInitialization | ue::RF_NeedLoad | ue::RF_NeedPostLoad;

    struct FirstInstanceHit
    {
        ue::UObject *obj;
        ue::UClass *cls;
        int32_t index;
    };
    static std::mutex s_first_instance_mutex;
    static std::unordered_map<std::string, FirstInstanceHit> s_first_instance_cache;
    // Misses (no live instance) always cost a full scan; remember them briefly so a
    // burst of lookups (status commands, per-tick polls) pays once, while a newly
    // spawned instance is still found within MISS_TTL.
    static std::unordered_map<std::string, std::chrono::steady_clock::time_point> s_first_instance_miss;
    static constexpr auto MISS_TTL = std::chrono::milliseconds(250);

    ue::UObject *find_first_instance(const std::string &class_name)
    {
        {
            std::lock_guard<std::mutex> lk(s_first_instance_mutex);
            auto m = s_first_instance_miss.find(class_name);
            if (m != s_first_instance_miss.end())
            {
                if (std::chrono::steady_clock::now() - m->second < MISS_TTL)
                    return nullptr;
                s_first_instance_miss.erase(m);
            }
            auto it = s_first_instance_cache.find(class_name);
            if (it != s_first_instance_cache.end())
            {
                const FirstInstanceHit &h = it->second;
                if (h.index < get_num_elements() && get_object_at_index(h.index) == h.obj &&
                    ue::is_valid_ptr(h.obj) && ue::uobj_get_class(h.obj) == h.cls &&
                    !(ue::uobj_get_flags(h.obj) & FIRST_INSTANCE_UNSAFE))
                    return h.obj;
                s_first_instance_cache.erase(it);
            }
        }

        ue::UClass *target_cls = find_class_ptr(class_name);
        int32_t count = get_num_elements();
        for (int32_t i = 0; i < count; i++)
        {
            ue::UObject *obj = get_object_at_index(i);
            if (!obj || !ue::is_valid_ptr(obj))
                continue;
            if (ue::uobj_get_flags(obj) & FIRST_INSTANCE_UNSAFE)
                continue;
            ue::UClass *cls = ue::uobj_get_class(obj);
            if (!cls || !ue::is_valid_ptr(cls))
                continue;
            if (target_cls) {
                if (cls != target_cls) continue;
            } else {
                std::string cls_name = get_short_name(reinterpret_cast<const ue::UObject *>(cls));
                if (!type_name_matches(class_name, cls_name)) continue;
            }
            std::string obj_name = get_short_name(obj);
            if (!obj_name.empty() && !ue::is_default_object(obj_name.c_str()))
            {
                std::lock_guard<std::mutex> lk(s_first_instance_mutex);
                s_first_instance_cache[class_name] = FirstInstanceHit{obj, cls, i};
                return obj;
            }
        }
        {
            std::lock_guard<std::mutex> lk(s_first_instance_mutex);
            s_first_instance_miss[class_name] = std::chrono::steady_clock::now();
        }
        return nullptr;
    }

    std::vector<ue::UObject *> find_all_instances(const std::string &class_name)
    {
        // Flags that indicate an object is not safe to use as a live instance:
        // loading (PrimaryDataAsset async), uninitialized, CDO, archetype, or being GC'd.
        static constexpr int32_t UNSAFE_FLAGS =
            ue::RF_ClassDefaultObject |
            ue::RF_ArchetypeObject |
            ue::RF_NeedInitialization |
            ue::RF_NeedLoad |
            ue::RF_NeedPostLoad |
            ue::RF_NeedPostLoadSubobjects |
            ue::RF_BeginDestroyed |
            ue::RF_FinishDestroyed;

        std::vector<ue::UObject *> result;
        // Resolve the class once. Comparing its pointer before any FName work
        // avoids converting the name of every object in a large UE world.
        ue::UClass *target_cls = find_class_ptr(class_name);
        int32_t count = get_num_elements();
        for (int32_t i = 0; i < count; i++)
        {
            ue::UObject *obj = get_object_at_index(i);
            if (!obj || !ue::is_valid_ptr(obj))
                continue;
            // Reject objects in unsafe lifecycle states
            int32_t obj_flags = ue::uobj_get_flags(obj);
            if (obj_flags & UNSAFE_FLAGS)
                continue;
            ue::UClass *cls = ue::uobj_get_class(obj);
            if (!cls || !ue::is_valid_ptr(cls))
                continue;
            if (target_cls)
            {
                if (cls == target_cls)
                    result.push_back(obj);
                continue;
            }
            // Keep the name-based fallback for classes not yet in the cache.
            std::string cls_name = get_short_name(reinterpret_cast<const ue::UObject *>(cls));
            if (type_name_matches(class_name, cls_name)
                && !ue::is_default_object(get_short_name(obj).c_str()))
                result.push_back(obj);
        }
        return result;
    }

    int32_t get_object_count() { return s_object_count; }

    int32_t get_live_object_count() { return get_num_elements(); }

    ue::UObject *get_object_by_index(int32_t index)
    {
        return get_object_at_index(index);
    }

    int32_t get_object_serial_number(int32_t internal_index)
    {
        if (s_guobject_array == 0 || internal_index < 0)
            return 0;

        uintptr_t embedded_start = s_guobject_array + ue::GUOBJECTARRAY_TO_OBJECTS;
        uintptr_t obj_objects = ue::read_field<uintptr_t>(
            reinterpret_cast<const void *>(embedded_start), 0);

        if (!ue::is_valid_ptr(reinterpret_cast<const void *>(obj_objects)))
            return 0;

        int32_t chunk_idx = internal_index / static_cast<int32_t>(ue::FUOBJECTITEM_CHUNK_SIZE);
        int32_t within_chunk = internal_index % static_cast<int32_t>(ue::FUOBJECTITEM_CHUNK_SIZE);

        uintptr_t chunk_ptr = ue::read_field<uintptr_t>(
            reinterpret_cast<const void *>(obj_objects), chunk_idx * 8);

        if (!ue::is_valid_ptr(reinterpret_cast<const void *>(chunk_ptr)))
            return 0;

        // FUObjectItem layout: +0x00 UObject*(8), +0x08 Flags(4), +0x0C ClusterRootIndex(4), +0x10 SerialNumber(4)
        uintptr_t item_addr = chunk_ptr + static_cast<uintptr_t>(within_chunk) * FUOBJECTITEM_SIZE;
        return ue::read_field<int32_t>(reinterpret_cast<const void *>(item_addr), 0x10);
    }

} // namespace reflection
