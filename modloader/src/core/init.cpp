// modloader/src/core/init.cpp
// Boot sequence orchestration — correct dependency order per instructions:
//   1. paths → logger → crash handler
//   2. wait for libUE4 → resolve symbols
//   3. ProcessEvent hook + ADB bridge (BEFORE reflection wait)
//   4. Wait for GUObjectArray (120s, MIN_OBJECTS >= 5000, heavy diagnostics)
//   5. Walk reflection → SDK → class rebuilder → Lua → mods → paks → notifications

#include <thread>
#include <chrono>

#include "modloader/init.h"
#include "modloader/logger.h"
#include "modloader/paths.h"
#include "modloader/crash_handler.h"
#include "modloader/crash_guard.h"
#include "modloader/memtrace.h"
#include "modloader/symbols.h"
#include "modloader/pattern_scanner.h"
#include "modloader/reflection_walker.h"
#include "modloader/lua_dump_generator.h"
#include "modloader/class_rebuilder.h"
#include "modloader/process_event_hook.h"
#include "modloader/native_hooks.h"
#include "modloader/re4_cutscene.h"
#include "modloader/lua_engine.h"
#include "modloader/mod_loader.h"
#include "modloader/dotnet_host.h"
#include "modloader/pak_mounter.h"
#include "modloader/adb_bridge.h"
#include "modloader/notification.h"
#include "modloader/object_monitor.h"
#include "modloader/aes_extractor.h"
#include "modloader/config.h"
#include "modloader/game_profile.h"
#include "modloader/auto_offsets.h"
#include "modloader/ue_memory.h"
#include "modloader/safe_call.h"

#include <chrono>
#include <unistd.h>
#include <dlfcn.h>
#include <pthread.h>
#include <cstdint>
#include <cstring>
#include <cinttypes>
#include <fstream>
#include <exception>

namespace
{
    static bool starts_with(const std::string &s, const char *prefix)
    {
        if (!prefix)
            return false;
        size_t n = std::strlen(prefix);
        return s.size() >= n && s.compare(0, n, prefix) == 0;
    }
}

namespace init
{

    static bool s_initialized = false;

    // ═══ Wait for engine library to be fully loaded ═════════════════════════
    static bool wait_for_engine_lib(int timeout_ms)
    {
        const std::string &lib_name = game_profile::engine_lib_name();
        auto start = std::chrono::steady_clock::now();
        while (true)
        {
            void *lib = dlopen(lib_name.c_str(), RTLD_NOLOAD | RTLD_NOW);
            if (lib)
            {
                dlclose(lib);
                return true;
            }

            // For unknown games, also try the other common name
            if (game_profile::detected_game() == game_profile::GameID::UNKNOWN)
            {
                const char *alt = (lib_name == "libUE4.so") ? "libUnreal.so" : "libUE4.so";
                lib = dlopen(alt, RTLD_NOLOAD | RTLD_NOW);
                if (lib)
                {
                    dlclose(lib);
                    return true;
                }
            }

            auto elapsed = std::chrono::duration_cast<std::chrono::milliseconds>(
                               std::chrono::steady_clock::now() - start)
                               .count();
            if (elapsed >= timeout_ms)
                return false;

            usleep(50000); // 50ms
        }
    }

    // ═══ Hex dump memory region for diagnostics ═════════════════════════════
    static void hex_dump(const char *label, uintptr_t addr, int bytes)
    {
        if (addr == 0)
        {
            logger::log_warn("DIAG", "%s: address is NULL", label);
            return;
        }
        char line[256];
        for (int i = 0; i < bytes; i += 16)
        {
            int n = snprintf(line, sizeof(line), "%s @ 0x%lX+0x%02X: ",
                             label, (unsigned long)addr, i);
            for (int j = 0; j < 16 && (i + j) < bytes; j++)
            {
                uint8_t b = *reinterpret_cast<const uint8_t *>(addr + i + j);
                n += snprintf(line + n, sizeof(line) - n, "%02X ", b);
            }
            logger::log_info("DIAG", "%s", line);
        }
    }

    // ═══ Wait for a live runtime world (not Default__) ═════════════════════
    // This prevents Lua mods from executing too early against CDO/default objects
    // during intro boot animation.
    static bool wait_for_runtime_world(int timeout_ms)
    {
        const int poll_ms = 100;
        int waited = 0;
        int last_log = -2000;
        static ue::UObject *discovered_world = nullptr;

        while (waited < timeout_ms)
        {
            bool gworld_slot_ok = false;
            bool world_ptr_ok = false;
            bool runtime_world_ok = false;
            std::string world_name;

            // A stripped engine may have no discoverable GWorld global. The
            // reflection walk has already populated the object graph here, so
            // resolve a live World without depending on ProcessEvent traffic.
            if (!symbols::GWorld && waited % 5000 == 0)
            {
                for (ue::UObject *candidate : reflection::find_all_instances("World"))
                {
                    if (!candidate || !ue::is_valid_ptr(candidate))
                        continue;
                    std::string name = reflection::get_short_name(candidate);
                    if (name.empty() || starts_with(name, "Default__"))
                        continue;
                    discovered_world = candidate;
                    symbols::GWorld = &discovered_world;
                    logger::log_info("DEFER", "GWorld resolved from live World instance: %s (%p)",
                                     name.c_str(), (void *)candidate);
                    break;
                }
            }

            if (symbols::GWorld)
            {
                gworld_slot_ok = true;
                ue::UObject *world = *reinterpret_cast<ue::UObject **>(symbols::GWorld);
                if (world && ue::is_valid_ptr(world))
                {
                    world_ptr_ok = true;
                    world_name = reflection::get_short_name(world);
                    if (!world_name.empty() && !starts_with(world_name, "Default__"))
                    {
                        runtime_world_ok = true;
                    }
                }
            }

            if (runtime_world_ok)
            {
                logger::log_info("DEFER", "Runtime world ready: %s (waited %dms)",
                                 world_name.c_str(), waited);
                return true;
            }

            if (waited - last_log >= 2000)
            {
                logger::log_info("DEFER", "World gate @ %dms — GWorld:%s world:%s name:%s",
                                 waited,
                                 gworld_slot_ok ? "set" : "null",
                                 world_ptr_ok ? "valid" : "null/invalid",
                                 world_name.empty() ? "<none>" : world_name.c_str());
                last_log = waited;
            }

            usleep(poll_ms * 1000);
            waited += poll_ms;
        }

        logger::log_warn("DEFER", "Runtime world gate timed out after %dms — loading mods anyway", timeout_ms);
        return false;
    }

    // ═══ Wait for GUObjectArray to populate ═════════════════════════════════
    // Per instructions: 120s timeout, MIN_OBJECTS >= 5000, poll 100ms, log every 5s
    // Heavy diagnostic logging to understand any failures
    static bool wait_for_guobjectarray(int timeout_ms)
    {
        if (!symbols::GUObjectArray)
        {
            logger::log_error("BOOT", "GUObjectArray symbol is NULL — cannot wait");
            return false;
        }

        uintptr_t guoa = reinterpret_cast<uintptr_t>(symbols::GUObjectArray);
        uintptr_t embedded_start = guoa + ue::GUOBJECTARRAY_TO_OBJECTS;

        logger::log_info("BOOT", "GUObjectArray wait — base: 0x%lX, embedded: 0x%lX",
                         (unsigned long)guoa, (unsigned long)embedded_start);
        logger::log_info("BOOT", "  GUOBJECTARRAY_TO_OBJECTS = 0x%X", ue::GUOBJECTARRAY_TO_OBJECTS);
        logger::log_info("BOOT", "  TUOBJECTARRAY_NUM_ELEMENTS = 0x%X", ue::TUOBJECTARRAY_NUM_ELEMENTS);
        logger::log_info("BOOT", "  NumElements addr = 0x%lX",
                         (unsigned long)(embedded_start + ue::TUOBJECTARRAY_NUM_ELEMENTS));

        // Diagnostic: dump raw bytes of GUObjectArray region
        hex_dump("GUObjectArray", guoa, 64);

        constexpr int MIN_OBJECTS = 5000;
        constexpr int POLL_INTERVAL_MS = 100;
        int waited = 0;
        int last_log_time = 0;

        while (waited < timeout_ms)
        {
            // Read Objects** pointer
            uintptr_t obj_ptrs = ue::read_field<uintptr_t>(
                reinterpret_cast<const void *>(embedded_start), 0);

            // Read NumElements
            int32_t count = ue::read_field<int32_t>(
                reinterpret_cast<const void *>(embedded_start), ue::TUOBJECTARRAY_NUM_ELEMENTS);

            bool ptrs_valid = ue::is_valid_ptr(reinterpret_cast<const void *>(obj_ptrs));

            // Log every 5 seconds
            if (waited - last_log_time >= 5000 || waited == 0)
            {
                logger::log_info("BOOT", "GUObjectArray poll @ %dms — Objects**: 0x%lX (%s), NumElements: %d",
                                 waited,
                                 (unsigned long)obj_ptrs,
                                 ptrs_valid ? "valid" : "INVALID",
                                 count);

                // Dump fresh bytes every 15 seconds
                if (waited % 15000 == 0 && waited > 0)
                {
                    hex_dump("GUObjectArray(live)", guoa, 64);
                }

                last_log_time = waited;
            }

            if (ptrs_valid && count >= MIN_OBJECTS)
            {
                logger::log_info("BOOT", "GUObjectArray populated — %d objects (waited %dms)", count, waited);
                return true;
            }

            // Also accept count > 100 after 30s as a fallback — maybe this game has fewer objects
            if (ptrs_valid && count > 100 && waited >= 30000)
            {
                logger::log_warn("BOOT", "GUObjectArray has %d objects after %dms — below %d threshold but proceeding",
                                 count, waited, MIN_OBJECTS);
                return true;
            }

            usleep(POLL_INTERVAL_MS * 1000);
            waited += POLL_INTERVAL_MS;
        }

        // Timeout — log final state with full diagnostics
        uintptr_t final_obj_ptrs = ue::read_field<uintptr_t>(
            reinterpret_cast<const void *>(embedded_start), 0);
        int32_t final_count = ue::read_field<int32_t>(
            reinterpret_cast<const void *>(embedded_start), ue::TUOBJECTARRAY_NUM_ELEMENTS);

        logger::log_error("BOOT", "GUObjectArray TIMEOUT after %dms — Objects**: 0x%lX, NumElements: %d",
                          timeout_ms, (unsigned long)final_obj_ptrs, final_count);

        // Final hex dump for debugging
        hex_dump("GUObjectArray(timeout)", guoa, 64);

        // If we have ANY objects, proceed anyway
        if (final_count > 0 && ue::is_valid_ptr(reinterpret_cast<const void *>(final_obj_ptrs)))
        {
            logger::log_warn("BOOT", "Proceeding with %d objects despite timeout", final_count);
            return true;
        }

        return false;
    }

    // ═══ Deferred init — runs after engine is fully initialized ═════════════
    // Waits for GUObjectArray, walks reflection, generates SDK, mounts PAKs.
    // This runs on its own thread so mods load instantly at boot.
    static void *deferred_init_thread(void *arg)
    {
        bool notif_ok = (reinterpret_cast<uintptr_t>(arg) != 0);

        // ── Re-install crash handler on deferred thread ─────────────────────
        // By now (~5-10s after boot), the Oculus VR runtime has likely
        // installed its own SIGSEGV handler. Re-assert ours so the safe-call
        // guard in dispatch_full() keeps working for the lifetime of the process.
        crash_handler::reinstall();

        // Wait for GUObjectArray to populate — engine needs time to init.
        // If GUObjectArray is unresolved on this build, DO NOT call reflection::walk_all()
        // (it will dereference null and crash the process).
        bool guoa_ok = false;
        bool reflection_ok = false;
        if (!symbols::GUObjectArray)
        {
            logger::log_error("DEFER", "GUObjectArray unresolved — skipping reflection walk to avoid crash");
        }
        else
        {
            logger::log_info("DEFER", "Waiting for GUObjectArray to populate (120s timeout, min 5000 objects)...");
            guoa_ok = wait_for_guobjectarray(120000);

            // Reinstall immediately before walk_all() — our main-thread reinstall at
            // boot-complete already fires after Oculus's ForegroundAppHandler (~6.82s),
            // so no additional sleep is needed. The 3s sleep was causing the game to
            // crash at t=7.284s because our handler wasn't active during that window.
            crash_handler::reinstall();
            logger::log_info("DEFER", "Walking UE4 reflection graph...");
            auto walk_res = safe_call::execute([&]()
                                               { reflection::walk_all(); },
                                               "deferred_init::reflection::walk_all");
            if (walk_res.ok)
            {
                reflection_ok = true;
                logger::log_info("DEFER", "Reflection walk complete");
            }
            else
            {
                logger::log_error("DEFER", "Reflection walk FAILED: %s", walk_res.error_msg.c_str());
                reflection_ok = false;
            }
        }

        // ── Load Lua mods ONLY after runtime world is live ─────────────────
        // Prevents early boot execution against Default__ objects and intro-time
        // freezes when mods mutate UI/game state before world readiness.
        if (config::lua_mods_enabled())
            wait_for_runtime_world(90000);

        // ── RE4: getPartsPtr guard — the ENHANCED replacement ──────────────
        // install_getpartsptr_guard now installs ONLY the getPartsPtr DobbyHook,
        // whose getparts_safe is a FAITHFUL reproduction of the stock function
        // (verified against the decompile: same a2<0→this, same *(v2+9)&0x20
        // ARRAY (+496*a2), same LIST walk count, same head-null path). For every
        // real model — Ashley, doors, carts — it returns EXACTLY what the game's
        // own getPartsPtr would; the only added behaviour is a guarded fallback
        // where the original would deref off the end and crash.
        //
        // The cSubChar::moveFace INSTRUMENT is NO LONGER installed (it was an
        // inline probe on the per-frame sub-character update and was breaking
        // Ashley's follow). See install_getpartsptr_guard.
        if (game_profile::detected_game() == game_profile::GameID::RE4_VR)
        {
            uintptr_t b = symbols::lib_base();
            if (b)
            {
                native_hooks::install_getpartsptr_guard(b + 0x5F81AFC);
                logger::log_info("DEFER", "RE4 getPartsPtr enhanced replacement installed "
                                          "(faithful; moveFace instrument NOT installed)");
                // EspCommonTrans use-after-free guard — stops the MTXConcat
                // SIGSEGV when an effect outlives its freed parent (tombstone_02/03).
                native_hooks::install_esp_parent_guard(b + 0x5F14E7C);
                // The cutscene subsystem (keep-pawn / input unfreeze / force models
                // visible / drive player + entities). It owns its own RVA table and
                // registers its own PCBridge toggles — see modloader/re4_cutscene.h
                // for what a cutscene does to the game and why each patch exists.
                re4_cutscene::install_all(b);
            }
            else
            {
                logger::log_error("DEFER", "RE4 getPartsPtr install skipped — lib_base unavailable");
            }
        }

        int mods_loaded = 0;
        int mods_failed = 0;
        if (config::lua_mods_enabled())
        {
            logger::log_info("DEFER", "Loading Lua mods (world gate passed or timed out)...");
            mods_loaded = mod_loader::load_all();
            mods_failed = mod_loader::failed_count();
        }
        else
        {
            logger::log_info("DEFER", "Lua mods disabled by config; skipping mod load");
        }
        logger::log_info("DEFER", "Mods: %d loaded, %d failed", mods_loaded, mods_failed);

        if (notif_ok)
        {
            notification::post_boot(mods_loaded, mods_failed);
        }

        auto &classes = reflection::get_classes();
        auto &structs = reflection::get_structs();
        auto &enums = reflection::get_enums();
        logger::log_info("DEFER", "Reflection complete: %zu classes, %zu structs, %zu enums",
                         classes.size(), structs.size(), enums.size());

        // ── C# / .NET mods ───────────────────────────────────────────────────
        // Boot the Mono host after the reflection graph + Lua mods are ready.
        // No-op (logs) if the runtime pack isn't installed or dotnet is disabled.
        dotnet_host::init();

        // Auto-dump ONCE: generate the full SDK/IDA dump on the first launch, then
        // write a marker so subsequent launches skip the heavy boot-time dump.
        // Regenerate any time on demand via the ADB bridge (dump_sdk / dump_ida).
        std::string dump_marker = paths::data_dir() + "/.sdk_dumped";
        bool already_dumped = false;
        {
            FILE *mf = fopen(dump_marker.c_str(), "r");
            if (mf)
            {
                already_dumped = true;
                fclose(mf);
            }
        }

        // Generate SDK (once)
        if (reflection_ok && config::auto_dump_on_boot() && !already_dumped &&
            (!classes.empty() || !structs.empty() || !enums.empty()))
        {
            logger::log_info("DEFER", "Generating SDK (one-time boot dump)...");
            // The boot dump must never take the game down. sdk_gen::generate()
            // now isolates each pass, but keep a hard backstop here so nothing
            // (this block's own gnames/gobjects walks included) can escape to
            // std::terminate. On a memory-starved device the realistic failure is
            // std::bad_alloc; we swallow it, leave the marker UNwritten, and let a
            // future launch retry when memory is free.
            bool dump_threw = false;
            try
            {
                sdk_gen::generate();
                logger::log_info("DEFER", "SDK written to %s", paths::sdk_dir().c_str());

            // ── GNames dump (best-effort — FName pool walking can fault) ────
            {
                std::string gnames_path = paths::data_dir() + "/gnames_dump.txt";
                FILE *gnames_f = fopen(gnames_path.c_str(), "w");
                if (gnames_f)
                {
                    int gn_count = 0;
                    auto result = safe_call::execute([&]()
                                                     { reflection::walk_all_fnames([&](int32_t index, const std::string &name)
                                                                                   {
                        fprintf(gnames_f, "[%d] %s\n", index, name.c_str());
                        gn_count++; }); }, "GNames dump walk_all_fnames");
                    fflush(gnames_f);
                    fclose(gnames_f);
                    if (result.ok)
                    {
                        logger::log_info("DEFER", "GNames dump: %d names → %s", gn_count, gnames_path.c_str());
                    }
                    else
                    {
                        logger::log_warn("DEFER", "GNames dump: partial (%d names before fault) — %s",
                                         gn_count, result.error_msg.c_str());
                    }
                }
                else
                {
                    logger::log_error("DEFER", "GNames dump: cannot open %s", gnames_path.c_str());
                }
            }

            // ── GObjects dump ───────────────────────────────────────────────
            {
                std::string gobjects_path = paths::data_dir() + "/gobjects_dump.txt";
                std::ofstream gobjects_ofs(gobjects_path);
                if (gobjects_ofs.is_open())
                {
                    int32_t total = reflection::get_live_object_count();
                    int go_count = 0;
                    gobjects_ofs << "# GUObjectArray Dump — " << total << " total slots\n";
                    gobjects_ofs << "# Format: [Index] ClassName FullPath (Address) Flags=0xHEX\n\n";
                    auto dump_result = safe_call::execute([&]()
                                                          {
                        for (int32_t i = 0; i < total; i++)
                        {
                            ue::UObject *obj = reflection::get_object_by_index(i);
                            if (!obj || !ue::is_valid_ptr(obj))
                                continue;
                            std::string obj_name = reflection::get_short_name(obj);
                            if (obj_name.empty())
                                continue;
                            std::string full_name = reflection::get_full_name(obj);
                            std::string cls_name = "???";
                            ue::UClass *cls = ue::uobj_get_class(obj);
                            if (cls && ue::is_valid_ptr(cls))
                                cls_name = reflection::get_short_name(reinterpret_cast<const ue::UObject *>(cls));
                            int32_t flags = ue::uobj_get_flags(obj);
                            char addr_buf[32];
                            snprintf(addr_buf, sizeof(addr_buf), "0x%lX", (unsigned long)(uintptr_t)obj);
                            gobjects_ofs << "[" << i << "] " << cls_name << " " << full_name
                                         << " (" << addr_buf << ") Flags=0x" << std::hex << flags << std::dec << "\n";
                            go_count++;
                        } }, "GObjects dump");
                    gobjects_ofs.close();
                    if (dump_result.ok)
                    {
                        logger::log_info("DEFER", "GObjects dump: %d objects → %s", go_count, gobjects_path.c_str());
                    }
                    else
                    {
                        logger::log_warn("DEFER", "GObjects dump: partial (%d objects before fault) → %s",
                                         go_count, gobjects_path.c_str());
                    }
                }
                else
                {
                    logger::log_error("DEFER", "GObjects dump: cannot open %s", gobjects_path.c_str());
                }
            }

            }
            catch (const std::exception &e)
            {
                dump_threw = true;
                logger::log_error("DEFER", "SDK boot dump threw '%s' (likely OOM under memory pressure). "
                                           "Game continues; marker NOT written — a future launch will retry.",
                                  e.what());
            }
            catch (...)
            {
                dump_threw = true;
                logger::log_error("DEFER", "SDK boot dump threw an unknown exception. "
                                           "Game continues; marker NOT written — a future launch will retry.");
            }

            // Mark the one-time boot dump as done ONLY on a clean run — skip it on
            // future launches. If a pass failed (sdk_gen::had_errors) or the block
            // threw, we deliberately leave the marker absent so the auto-dump runs
            // again next launch (honouring "no SDK ⇒ auto-dump") — but now without
            // crashing, since the failure is caught either way.
            if (!dump_threw && !sdk_gen::had_errors())
            {
                FILE *mf = fopen(dump_marker.c_str(), "w");
                if (mf)
                {
                    fputs("1\n", mf);
                    fclose(mf);
                }
                logger::log_info("DEFER", "One-time boot dump complete — marker written (%s). "
                                          "Future launches skip auto-dump; use bridge dump_sdk/dump_ida to refresh.",
                                 dump_marker.c_str());
            }
            else
            {
                logger::log_warn("DEFER", "SDK boot dump incomplete — marker NOT written; auto-dump will "
                                          "retry on the next launch. Free device memory (reboot) for the best chance.");
            }
        }
        else if (!reflection_ok)
        {
            logger::log_warn("DEFER", "Skipping SDK generation — reflection walk unavailable on this session");
        }
        else if (already_dumped)
        {
            logger::log_info("DEFER", "SDK already dumped once (marker present) — skipping boot dump. "
                                      "Delete %s or use bridge dump_sdk/dump_ida to regenerate.",
                             dump_marker.c_str());
        }
        else if (!config::auto_dump_on_boot())
        {
            logger::log_info("DEFER", "SDK auto-dump disabled by config — skipping");
        }
        else
        {
            logger::log_warn("DEFER", "Skipping SDK generation — no types found");
        }

        // PAK mounting is handled by the Dobby hooks installed in boot().
        // The hooks capture FPakPlatformFile from the engine's own Mount calls
        // and schedule custom PAK mounting with a 2s delay at priority 1000+.
        // No need to mount here — the hooks handle it automatically.
        logger::log_info("DEFER", "PAK mounting handled by Dobby hooks (Frida-style capture)");

        // ── Deferred AES fallback scan ─────────────────────────────────────
        // SKIPPED: scan_for_keys() touches unmapped memory and SIGSEGVs
        // on this binary, killing the process. FAES::DecryptData not found
        // via pattern scan, so there's nothing to scan safely.
        // if (!aes_extractor::has_keys())
        // {
        //     struct timespec ts = {8, 0};
        //     nanosleep(&ts, nullptr);
        //     int found = aes_extractor::scan_for_keys();
        // }
        logger::log_info("DEFER", "AES fallback scan SKIPPED (unsafe on this binary)");

        // Post SDK notification
        if (notif_ok && !classes.empty())
        {
            notification::post_sdk(static_cast<int>(classes.size()));
        }

        // Start object monitor if configured
        if (config::object_monitor_enabled() && config::auto_dump_on_level_change())
        {
            object_monitor::start(
                config::monitor_poll_interval_ms(),
                config::monitor_growth_threshold(),
                config::monitor_cooldown_ms());
            logger::log_info("DEFER", "Object monitor started");
        }

        logger::log_info("DEFER", "Deferred init complete — %zu classes (PAK mount via hooks)",
                         classes.size());

        // ── Final signal handler re-install + PERMANENT watchdog ────────────
        // The Oculus VR runtime (libvrapi.so) installs its own SIGSEGV handler
        // and will happily do it long after boot, replacing ours. While ours is
        // replaced, EVERY safe-call guard is silently a no-op: the sigsetjmp in
        // dispatch_full is armed, but nothing ever siglongjmps back, so a fault
        // inside a guarded original kills the process exactly as if unguarded.
        //
        // This loop used to run 12 x 5s and then STOP — 60 seconds of protection,
        // and the thread exited. Every guard died at the 1:00 mark. That is how
        // em32's guard was in the backtrace (thunk_3 -> dispatch_full) and the game
        // still died on the very fault it exists to swallow (0x180), minutes in.
        // The cModel::modelInit guard for the cut-NPC/police spawn had the same
        // hole and nobody noticed, because you have to survive a minute to see it.
        //
        // So: run FOREVER. It is four sigaction() calls every 5s on a detached
        // thread, and reinstall() is silent unless something actually replaced us.
        // That cost is nothing next to a guard that only works for the first
        // minute of play.
        crash_handler::reinstall();
        for (;;)
        {
            struct timespec ts = {5, 0};
            nanosleep(&ts, nullptr);
            crash_handler::reinstall();
            // Flush crash-guard-suppressed crashes from the async-safe ring to
            // modloader_recovered.log (no-op when nothing was recovered).
            crash_guard::drain();
            // Flush hardware-watchpoint samples to memtrace_live.log so trace
            // data survives a later crash (no-op when no watch is armed).
            memtrace::live_drain();
        }

        return nullptr;   // not reached — the watchdog is for the process lifetime
    }

    // ═══ Main boot sequence ═════════════════════════════════════════════════
    bool boot()
    {
        if (s_initialized)
            return true;

        auto boot_start = std::chrono::steady_clock::now();

        // ── Step 1: Initialize paths (JNI) ──────────────────────────────────
        paths::init();

        // ── Step 2: Initialize logger ───────────────────────────────────────
        logger::init(paths::log_path());
        logger::log_info("BOOT", "=== SESSION START ===");
        logger::log_info("BOOT", "UE ModLoader initializing");
        logger::log_info("BOOT", "Data dir: %s", paths::data_dir().c_str());

        // NOTE: do NOT map page 0 here. Tried it — the process died immediately
        // after "Data dir:", i.e. inside install_null_page_guard. ART uses
        // implicit null checks (it relies on page 0 faulting and catches the
        // SIGSEGV), so mapping it breaks the runtime itself. Kept the function
        // for reference but it must never be called in an ART process.

        // ── Step 2.5: Detect game and load profile ──────────────────────────
        game_profile::init();
        logger::log_info("BOOT", "Game detected: %s (%s), Engine lib: %s",
                         game_profile::display_name().c_str(),
                         game_profile::package_name().c_str(),
                         game_profile::engine_lib_name().c_str());

        // Apply game-specific type offsets to the runtime UE type system
        ue::apply_type_offsets(game_profile::offsets());
        logger::log_info("BOOT", "Type offsets applied from game profile:");
        logger::log_info("BOOT", "  FUObjectItem size: 0x%X", game_profile::offsets().FUObjectItem_size);
        logger::log_info("BOOT", "  FField::Next: 0x%X, FField::Name: 0x%X",
                         game_profile::offsets().FField_next, game_profile::offsets().FField_name);
        logger::log_info("BOOT", "  FProp::ElementSize: 0x%X, FProp::Flags: 0x%X, FProp::Offset: 0x%X",
                         game_profile::offsets().FProp_element_size,
                         game_profile::offsets().FProp_property_flags,
                         game_profile::offsets().FProp_offset_internal);

        // ── Step 3: Install crash handler ───────────────────────────────────
        crash_handler::install();
        logger::log_info("BOOT", "Crash handler installed");

        // ── Step 3.1: Initialize safe-call subsystem ────────────────────────
        safe_call::init();
        logger::log_info("BOOT", "Safe-call subsystem initialized (try/catch + signal recovery)");

        // ── Step 3.5: Load config.json ──────────────────────────────────────
        config::load(paths::data_dir());

        // Apply the log level from config (DEBUG suppressed unless set to "debug").
        logger::set_min_level(logger::level_from_string(config::log_level().c_str()));

        // Apply the crash-guard settings from config.
        //  enabled   — master toggle (OFF = every fault fatal, bug-hunting mode)
        //  global    — instruction-skip coverage OUTSIDE guard regions
        //  quarantine— crashes attributed to one mod before its patches revert
        //
        // GUARD ON (global null-skip). The bug-hunting pass is done: the REAL
        // crossover-enemy crashes were found with the guard OFF and fixed at the
        // SOURCE (stale EmInitFunc -> construct id remap; XSB track over-run ->
        // readable-cursor check; GGCSingleton race -> null-guard). What remains are
        // the engine's OWN ~3900 unguarded null-derefs (getPartsPtr/getRoomSavePtr/
        // MotionMoveCore/... — its house style: "the data is always there", false
        // the instant an enemy stands somewhere unauthored). Those are not
        // individually fixable and were only ever survivable because the guard
        // skipped the faulting read. So: recover them (read 0, advance PC) and log
        // each to modloader_recovered.log. The report-only crash handler stays
        // installed, so any fault the guard does NOT cover still gets the full
        // async-safe dump — nothing new is hidden. Toggle at runtime with
        // SetCrashGuardEnabled/SetCrashGuardGlobalMode if bug-hunting again.
        crash_guard::set_enabled(true);
        crash_guard::set_global_mode(crash_guard::global_mode_from_string("all"));
        crash_guard::set_quarantine_threshold(0);
        logger::log_info("CGUARD", "Crash guard ON (global null-skip) — engine's unguarded null-derefs "
                                   "recovered + logged to modloader_recovered.log; real crashes still dumped");

        // ⚠ DO NOT install_fast_fmodf() HERE — it crashes with a STACK OVERFLOW.
        //     signal 11 (SIGSEGV), code 2 (SEGV_ACCERR)
        //     #00 pc ... [anon:stack_and_tls:NNNNN]      <- guard page
        // The idea (3 hardware FP ops instead of bionic's bit loop for the enemy
        // AI's angle wrapping) is sound, but the IMPLEMENTATION recurses: the
        // fallback path calls s_fmodf_orig() for out-of-range/NaN inputs, and
        // Dobby's trampoline for a function this small re-enters the hook rather
        // than reaching the original, so every fallback recurses until the stack
        // dies. Same family as the GetFiringHand thunk problem: tiny libm/thunk
        // functions are not safe inline-hook targets.
        // A working version must be self-contained — no call back into fmodf at
        // all (handle the out-of-range case with pure FP, or don't hook at all).
        // native_hooks::install_fast_fmodf();

        // ── Step 4: Wait for engine library ──────────────────────────────────
        logger::log_info("BOOT", "Waiting for %s to load...", game_profile::engine_lib_name().c_str());
        if (!wait_for_engine_lib(30000))
        {
            logger::log_error("BOOT", "Timeout waiting for %s — aborting",
                              game_profile::engine_lib_name().c_str());
            return false;
        }

        // ── Step 5: Initialize symbols ──────────────────────────────────────
        symbols::init();
        logger::log_info("BOOT", "Symbol resolver initialized — %s base: 0x%lX",
                         game_profile::engine_lib_name().c_str(),
                         (unsigned long)symbols::lib_base());

        // ── Step 6: Initialize pattern scanner ──────────────────────────────
        pattern::init();
        logger::log_info("BOOT", "Pattern scanner initialized");

        // This scheduler vcall can fault while dynamic discovery is still
        // running. Install its signature-checked guard before that scan rather
        // than after ProcessEvent/Lua initialization.
        if (game_profile::detected_game() == game_profile::GameID::PINBALL_FX_VR)
        {
            static const uint8_t task_sig[] = {
                0x17,0xD9,0x74,0xF8, 0xE8,0x02,0x40,0xF9,
                0xE0,0x03,0x17,0xAA, 0x08,0x5D,0x40,0xF9,
                0x00,0x01,0x3F,0xD6, 0x60,0x01,0x00,0x36
            };
            const uintptr_t base = symbols::lib_base();
            const uintptr_t known = base + 0x1D50314;
            uint8_t found[sizeof(task_sig)] = {};
            uintptr_t task_match = 0;
            if (base && safe_call::safe_memcpy(found, reinterpret_cast<void*>(known), sizeof(found)) &&
                std::memcmp(found, task_sig, sizeof(found)) == 0)
                task_match = known;
            else {
                auto matches = pattern::scan_all(
                    "17 D9 74 F8 E8 02 40 F9 E0 03 17 AA 08 5D 40 F9 "
                    "00 01 3F D6 60 01 00 36");
                if (matches.size() == 1)
                    task_match = reinterpret_cast<uintptr_t>(matches[0]);
            }
            logger::log_info("BOOT", "PFXVR early task queue cleanup: %s",
                task_match && native_hooks::install_invalid_task_queue_cleanup(
                    task_match + 16, "pfx_task_queue_cleanup") ? "installed" : "unavailable");
        }

        // ── Step 6.1: Initialize AES extractor ─────────────────────────────
        // Pinball FX VR stability: skip AES extractor bootstrap at startup.
        // The extractor performs broad string/memory scanning and installs crypto
        // hooks during early load, which has correlated with startup instability
        // in async-loading windows. It can still be used later via bridge commands
        // (aes_scan/aes_*), but we avoid doing this work on the critical boot path.
        if (game_profile::is_pinball_fx())
        {
            logger::log_warn("BOOT", "AES extractor startup init SKIPPED for Pinball FX VR (stability gate)");
        }
        else
        {
            aes_extractor::init();
            logger::log_info("BOOT", "AES extractor initialized");
        }

        // ── Step 6.5: Run dynamic offset discovery ──────────────────────────
        // HandBoi has deterministic IDA-derived offsets in profile; skip broad
        // auto-discovery to avoid noisy string-xref guessing and boot delay.
        if (game_profile::package_name() == "com.Capricia.HandBoi")
        {
            logger::log_info("BOOT", "Auto-offset discovery: SKIPPED for HandBoi (using profile + IDA-derived stable offsets)");
            logger::log_info("BOOT", "Final engine version after profile selection: %s (enum=%u)",
                             game_profile::profile().engine_version.c_str(),
                             static_cast<unsigned>(game_profile::engine_version_enum()));
        }
        else
        {
            // Auto-discovers GNames, GUObjectArray, ProcessEvent, FUObjectItem size,
            // and other critical offsets for ANY UE version. Discovered values are
            // merged into the game profile as fallbacks (game profile takes priority).
            auto_offsets::init();
            auto discovery = auto_offsets::discover_all();
            logger::log_info("BOOT", "Auto-offset discovery: %d found, %d pending optional, %d failed required, version=%s",
                             discovery.total_discoveries, discovery.pending_discoveries,
                             discovery.failed_discoveries,
                             discovery.version_string.c_str());

            // Apply discoveries to the game profile (only fills gaps)
            auto_offsets::apply_to_profile(discovery);

            logger::log_info("BOOT", "Final engine version after binary detection: %s (enum=%u, marker=%s)",
                             game_profile::profile().engine_version.c_str(),
                             static_cast<unsigned>(game_profile::engine_version_enum()),
                             discovery.version_string.empty() ? "<none>" : discovery.version_string.c_str());

            // Re-apply type offsets if auto-discovery changed them
            ue::apply_type_offsets(game_profile::offsets());
            logger::log_info("BOOT", "Type offsets updated after auto-discovery");
        }

        // ── Step 6.6: Initialize UE memory allocator ────────────────────────
        ue_memory::init();

        // ── Step 7: Resolve core symbols ────────────────────────────────────
        symbols::resolve_core_symbols();

        // ── Step 7.5: Install PAK mount hooks IMMEDIATELY after symbols ────
        // CRITICAL: Must happen BEFORE the symbol dump (which takes ~800ms).
        // The engine may mount its PAKs during that window. Our hooks must
        // be in place first, and we mount custom PAKs synchronously — no delay.
        pak_mounter::install_hooks();
        logger::log_info("BOOT", "PAK mount hooks installed + custom PAKs mounted (synchronous)");

        // ── Step 7.6: Dump all ELF symbols for diagnostics ──────────────────
        {
            std::string sym_dump_path = paths::data_dir() + "/symbol_dump.txt";
            int sym_count = symbols::dump_symbols(sym_dump_path);
            if (sym_count > 0)
            {
                logger::log_info("BOOT", "Symbol dump: %d symbols written to %s", sym_count, sym_dump_path.c_str());
            }
            else
            {
                logger::log_warn("BOOT", "Symbol dump failed or empty");
            }
        }

        // ── Step 8: ProcessEvent hook ────────────────────────────────────────
        // Hooks ProcessEvent via Dobby. Enables Lua Hook()/HookPost(), game
        // thread queue draining (ExecuteInGameThread/LoopAsync/ExecuteWithDelay),
        // lazy hook resolution, and game thread ID capture.
        pe_hook::install();
        logger::log_info("BOOT", "ProcessEvent hook installed");

        // ── Step 9: Initialize native hook subsystem EARLY ──────────────────
        native_hooks::init();
        logger::log_info("BOOT", "Native hook subsystem initialized");
        // PFXVR can dispatch through a null menu vtable slot during the
        // reflection walk, before PFX_0_Core.lua has loaded. Install the same
        // signature-checked call-site guard here, ahead of that walk.
        if (game_profile::detected_game() == game_profile::GameID::PINBALL_FX_VR)
        {
            const uintptr_t base = symbols::lib_base();
            const uintptr_t site = base + 0x476C550;
            uint32_t load_insn = 0, call_insn = 0;
            if (base &&
                safe_call::safe_memcpy(&load_insn, reinterpret_cast<void *>(site - 4), sizeof(load_insn)) &&
                safe_call::safe_memcpy(&call_insn, reinterpret_cast<void *>(site), sizeof(call_insn)) &&
                load_insn == 0xF9410908 && call_insn == 0xD63F0100)
            {
                logger::log_info("BOOT", "PFXVR early menu null-vcall guard: %s",
                                 native_hooks::install_null_blr_x8_guard(site, "pfx_early_menu_vcall")
                                     ? "installed" : "failed");
            }

        }
        // ── Step 9.5: Install built-in crash guards ─────────────────────────
        // Hooks known-crashy game functions with NO callbacks — just routes
        // them through dispatch_full()'s sigsetjmp safe-call guard.
        // Must happen BEFORE mods load (which also install hooks).
        // ⚠ DISABLED: Crash guards hook RedrawViewports, UpdateViewTargetInternal,
        // GetProjectionData, UpdateRotation, TickActor — when sigsetjmp catches a
        // crash it returns 0, which causes the VR compositor to get NO frames
        // rendered → black screen. The guards must stay OFF.
        // native_hooks::install_builtin_crash_guards();
        logger::log_info("BOOT", "Built-in crash guards SKIPPED (cause black screen in VR)");
        // ── Step 10: Start ADB bridge EARLY ─────────────────────────────────
        // Per instructions: ADB bridge starts BEFORE reflection walk
        adb_bridge::start();
        logger::log_info("BOOT", "ADB bridge started on :%d", adb_bridge::ADB_BRIDGE_PORT);

        // ── Step 11: Initialize notifications ───────────────────────────────
        bool notif_ok = notification::init();
        if (notif_ok)
        {
            logger::log_info("BOOT", "JNI notification system initialized");
        }
        else
        {
            logger::log_warn("BOOT", "JNI notification init failed — continuing without notifications");
        }

        // ── Step 12: Initialize reflection system (no walk yet) ─────────────
        reflection::init();
        rebuilder::init();

        // ── Step 13: Initialize Lua engine ──────────────────────────────────
        if (!lua_engine::init())
        {
            logger::log_error("BOOT", "Failed to initialize Lua engine");
            return false;
        }

        // ── Step 15.5: Re-install crash handler ─────────────────────────────
        // The Oculus VR runtime and/or Frida may have replaced our SIGSEGV
        // handler during mod loading or between steps. Re-assert it now
        // so the safe-call guard keeps working.
        crash_handler::reinstall();

        // ── Boot complete (fast path) ───────────────────────────────────────
        auto boot_end = std::chrono::steady_clock::now();
        auto boot_ms = std::chrono::duration_cast<std::chrono::milliseconds>(boot_end - boot_start).count();

        // Mark boot complete — enables SIGABRT interception.
        // Before this point, Frida's gadget may call abort() which we
        // intentionally let through. Now all signals are fully caught.
        crash_handler::mark_boot_complete();

        logger::log_info("BOOT", "Boot complete in %lldms — Lua ready, ADB on :%d",
                         (long long)boot_ms, adb_bridge::ADB_BRIDGE_PORT);
        logger::log_info("BOOT", "Deferring world-gated mod load + GUObjectArray wait + reflection + SDK + PAK to background thread");

        s_initialized = true;

        // ── Step 16: Spawn deferred init thread ─────────────────────────────
        // GUObjectArray, reflection walk, SDK dump, PAK mounting all happen
        // in the background AFTER the engine has fully initialized.
        // This avoids the 120s timeout that blocks mod loading.
        pthread_t deferred_tid;
        pthread_attr_t deferred_attr;
        pthread_attr_init(&deferred_attr);
        pthread_attr_setdetachstate(&deferred_attr, PTHREAD_CREATE_DETACHED);
        pthread_attr_setstacksize(&deferred_attr, 4 * 1024 * 1024);
        pthread_create(&deferred_tid, &deferred_attr, deferred_init_thread, reinterpret_cast<void *>(notif_ok ? 1 : 0));
        pthread_attr_destroy(&deferred_attr);

        return true;
    }

    bool is_initialized()
    {
        return s_initialized;
    }

} // namespace init
