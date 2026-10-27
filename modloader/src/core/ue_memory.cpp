// modloader/src/core/ue_memory.cpp
// Resolve Unreal's GMalloc through its FMemory::Malloc dispatch rather than
// version-specific RVAs. The dispatch loads GMalloc and calls vtable slots
// +0x30/+0x40/+0x50 for Malloc/Realloc/Free on the ARM64 UE builds we support.

#include "modloader/ue_memory.h"
#include "modloader/symbols.h"
#include "modloader/logger.h"
#include "modloader/safe_call.h"
#include "modloader/pattern_scanner.h"

#include <cstring>
#include <atomic>
#include <chrono>
#include <mutex>

namespace ue_memory
{
    // Function pointer types matching FMallocBinned2 signatures
    using FnMalloc = void *(*)(void *thisptr, size_t count, uint32_t alignment);
    using FnRealloc = void *(*)(void *thisptr, void *original, size_t count, uint32_t alignment);
    using FnFree = void (*)(void *thisptr, void *original);

    // Resolved GMalloc instance pointer
    static std::atomic<void *> s_gmalloc{nullptr};
    static std::mutex s_init_mutex;
    static std::chrono::steady_clock::time_point s_last_attempt{};

    // Resolved function pointers (direct, not vtable)
    static FnMalloc s_fn_malloc = nullptr;
    static FnRealloc s_fn_realloc = nullptr;
    static FnFree s_fn_free = nullptr;

    static bool is_text_pointer(uintptr_t ptr)
    {
        return ptr >= pattern::text_start() && ptr < pattern::text_end() &&
               (ptr & 3) == 0 && safe_call::probe_read(reinterpret_cast<void *>(ptr), 4);
    }

    // Android's heap pointers may carry a top-byte allocation tag. CPU loads
    // accept them, while /proc/self/mem (used by probe_read) needs the
    // underlying untagged virtual address.
    static bool probe_pointer(const void *ptr, size_t size)
    {
        const uintptr_t address = reinterpret_cast<uintptr_t>(ptr) & 0x00FFFFFFFFFFFFFFULL;
        return safe_call::probe_read(reinterpret_cast<const void *>(address), size);
    }

    static uintptr_t decode_adrp_page(uint32_t instruction, uintptr_t pc)
    {
        if ((instruction & 0x9F000000) != 0x90000000)
            return 0;
        int64_t immediate = static_cast<int64_t>(((instruction >> 5) & 0x7FFFF) << 2) |
                            ((instruction >> 29) & 3);
        if (immediate & (1 << 20))
            immediate -= (1 << 21);
        return (pc & ~uintptr_t(0xFFF)) + immediate * 0x1000;
    }

    static bool try_resolve()
    {
        if (!symbols::lib_base() || !pattern::text_start())
        {
            logger::log_warn("UE_MEM", "Cannot resolve: engine text unavailable");
            return false;
        }

        // FMemory::Malloc dispatch sequence, anchored on its virtual Malloc
        // call. ADRP/GOT displacements and the library base are decoded live.
        const auto matches = pattern::scan_all(
            "28 01 40 F9 ?? ?? ?? B4 09 01 40 F9 23 19 40 F9 E0 03 08 AA");
        for (void *match : matches)
        {
            const uintptr_t hit = reinterpret_cast<uintptr_t>(match);
            if (hit < pattern::text_start() + 16 ||
                !safe_call::probe_read(reinterpret_cast<void *>(hit - 16), 20))
                continue;
            const uint32_t adrp = *reinterpret_cast<const uint32_t *>(hit - 16);
            const uint32_t ldr = *reinterpret_cast<const uint32_t *>(hit - 4);
            if ((adrp & 31) != 9 || (ldr & 0xFFC00000) != 0xF9400000 ||
                (ldr & 31) != 9 || ((ldr >> 5) & 31) != 9)
            {
                logger::log_warn("UE_MEM", "Dispatch candidate %p has unexpected ADRP/LDR", match);
                continue;
            }
            const uintptr_t page = decode_adrp_page(adrp, hit - 16);
            if (!page)
                continue;
            const uintptr_t slot = page + (((ldr >> 10) & 0xFFF) * 8);
            if (!safe_call::probe_read(reinterpret_cast<void *>(slot), sizeof(void *)))
            {
                logger::log_warn("UE_MEM", "Dispatch candidate GOT slot %p unreadable", (void *)slot);
                continue;
            }
            void *global = *reinterpret_cast<void **>(slot);
            if (!global || !probe_pointer(global, sizeof(void *)))
            {
                logger::log_warn("UE_MEM", "Dispatch candidate GOT slot %p -> global %p not ready", (void *)slot, global);
                continue;
            }
            void *instance = *reinterpret_cast<void **>(global);
            if (!instance || !probe_pointer(instance, sizeof(void *)))
            {
                logger::log_warn("UE_MEM", "Dispatch candidate global %p -> instance %p not ready", global, instance);
                continue;
            }
            void *vtable = *reinterpret_cast<void **>(instance);
            if (!vtable || !probe_pointer(static_cast<uint8_t *>(vtable) + 0x50, sizeof(void *)))
            {
                logger::log_warn("UE_MEM", "Dispatch candidate instance %p -> vtable %p invalid", instance, vtable);
                continue;
            }
            const uintptr_t malloc_ptr = *reinterpret_cast<uintptr_t *>(static_cast<uint8_t *>(vtable) + 0x30);
            const uintptr_t realloc_ptr = *reinterpret_cast<uintptr_t *>(static_cast<uint8_t *>(vtable) + 0x40);
            const uintptr_t free_ptr = *reinterpret_cast<uintptr_t *>(static_cast<uint8_t *>(vtable) + 0x50);
            if (!is_text_pointer(malloc_ptr) || !is_text_pointer(realloc_ptr) ||
                !is_text_pointer(free_ptr))
            {
                logger::log_warn("UE_MEM", "Dispatch vtable slots invalid: %p %p %p, text %p-%p",
                                 (void *)malloc_ptr, (void *)realloc_ptr, (void *)free_ptr,
                                 (void *)pattern::text_start(), (void *)pattern::text_end());
                continue;
            }

            s_fn_malloc = reinterpret_cast<FnMalloc>(malloc_ptr);
            s_fn_realloc = reinterpret_cast<FnRealloc>(realloc_ptr);
            s_fn_free = reinterpret_cast<FnFree>(free_ptr);
            s_gmalloc.store(instance);
            logger::log_info("UE_MEM", "GMalloc resolved through FMemory dispatch: global=%p instance=%p",
                             global, instance);
            logger::log_info("UE_MEM", "Malloc=%p Realloc=%p Free=%p",
                             (void *)malloc_ptr, (void *)realloc_ptr, (void *)free_ptr);
            return true;
        }
        logger::log_warn("UE_MEM", "GMalloc dispatch not found or failed structural validation (%zu matches)",
                         matches.size());
        return false;
    }

    // ═══ PUBLIC API ═════════════════════════════════════════════════════════

    bool init()
    {
        if (s_gmalloc.load())
            return true;
        std::lock_guard<std::mutex> lock(s_init_mutex);
        if (s_gmalloc.load())
            return true;
        const auto now = std::chrono::steady_clock::now();
        if (s_last_attempt.time_since_epoch().count() != 0 &&
            now - s_last_attempt < std::chrono::seconds(5))
            return false;
        s_last_attempt = now;

        if (try_resolve())
        {
            logger::log_info("UE_MEM", "UE memory allocator initialized successfully (direct dispatch)");
            return true;
        }

        logger::log_warn("UE_MEM", "UE memory allocator NOT available — engine-owned array growth deferred");
        return false;
    }

    bool available()
    {
        return s_gmalloc.load() != nullptr || init();
    }

    void *malloc(size_t size, uint32_t alignment)
    {
        void *gm = s_gmalloc.load();
        if (!gm)
            return ::malloc(size);

        return s_fn_malloc(gm, size, alignment);
    }

    void *realloc(void *original, size_t size, uint32_t alignment)
    {
        void *gm = s_gmalloc.load();
        if (!gm)
            return ::realloc(original, size);

        return s_fn_realloc(gm, original, size, alignment);
    }

    void free(void *original)
    {
        if (!original)
            return;

        void *gm = s_gmalloc.load();
        if (!gm)
        {
            ::free(original);
            return;
        }

        s_fn_free(gm, original);
    }

} // namespace ue_memory
