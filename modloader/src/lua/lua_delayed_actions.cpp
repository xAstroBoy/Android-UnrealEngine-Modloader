// modloader/src/lua/lua_delayed_actions.cpp
// UE4SS-compatible delayed action system — ALL 19+ functions
// Runs on game thread via ProcessEvent tick

#include "modloader/lua_delayed_actions.h"
#include "modloader/lua_engine.h"
#include "modloader/logger.h"

#include <vector>
#include <mutex>
#include <chrono>
#include <atomic>
#include <algorithm>
#include <thread>
#include <cmath>
#include <unordered_map>
#include <cstdio>
#include <cstring>

namespace lua_delayed
{
    thread_local char active_owner[64] = {};
    thread_local uint64_t active_handle = 0;
    static std::atomic<uint64_t> s_active_owner_hash{0};
    static std::atomic<uint64_t> s_active_action_handle{0};
    uint64_t active_owner_hash() { return s_active_owner_hash.load(std::memory_order_acquire); }
    uint64_t active_action_handle() { return s_active_action_handle.load(std::memory_order_acquire); }
    static uint64_t hash_owner(const std::string &owner)
    {
        uint64_t h = 14695981039346656037ULL;
        for (unsigned char c : owner) { h ^= c; h *= 1099511628211ULL; }
        return h;
    }

    // ═══════════════════════════════════════════════════════════════════════
    // Internal delayed action entry
    // ═══════════════════════════════════════════════════════════════════════

    struct DelayedAction
    {
        uint64_t handle;
        std::string owner; // MOD_NAME of the registering env ("" = no mod)
        sol::function callback;

        // Timing
        bool is_frame_based; // true = frame count, false = milliseconds
        double delay_ms;     // milliseconds delay (if !is_frame_based)
        int delay_frames;    // frames delay (if is_frame_based)

        // State
        double accumulated_ms;
        int accumulated_frames;
        bool is_loop;
        bool cancelled;
        bool execute_on_game_thread; // true = guaranteed game thread via PE tick

        // Timing reference
        std::chrono::steady_clock::time_point last_tick;
    };

    // MUST be recursive_mutex: tick_game_thread() holds this while executing
    // callbacks, and callbacks may call ExecuteWithDelay/LoopAsync which call
    // add_action() and re-lock the same mutex. A plain std::mutex would deadlock.
    static std::recursive_mutex s_mutex;
    static std::vector<DelayedAction> s_actions;
    static std::vector<DelayedAction> s_pending; // new actions added during tick
    static bool s_ticking = false;               // true while iterating s_actions
    static std::atomic<uint64_t> s_next_handle{1};
    static bool s_initialized = false;
    struct PerfBucket { uint64_t calls = 0; double total_ms = 0; double max_ms = 0; };
    static std::unordered_map<std::string, PerfBucket> s_perf;
    static std::chrono::steady_clock::time_point s_perf_last_report;
    static std::chrono::steady_clock::time_point s_last_scan;

    static void report_process_memory(size_t timers)
    {
        // /proc/self/status is a small, kernel-provided snapshot. Sampling it
        // with the existing 15 s perf report distinguishes RSS growth from a
        // timer leak without walking smaps on the game thread.
        FILE *file = fopen("/proc/self/status", "r");
        if (!file) return;
        unsigned long rss_kb = 0, hwm_kb = 0, swap_kb = 0;
        char line[256];
        while (fgets(line, sizeof(line), file))
        {
            if (strncmp(line, "VmRSS:", 6) == 0)
                sscanf(line + 6, "%lu", &rss_kb);
            else if (strncmp(line, "VmHWM:", 6) == 0)
                sscanf(line + 6, "%lu", &hwm_kb);
            else if (strncmp(line, "VmSwap:", 7) == 0)
                sscanf(line + 7, "%lu", &swap_kb);
        }
        fclose(file);
        logger::log_info("MEM", "rss=%lu KiB hwm=%lu KiB swap=%lu KiB lua=%zu KiB delayed_actions=%zu",
                         rss_kb, hwm_kb, swap_kb, lua_engine::memory_bytes() / 1024, timers);
    }

    struct TickCleanup
    {
        ~TickCleanup() noexcept
        {
            s_ticking = false;
            try
            {
                if (!s_pending.empty())
                {
                    s_actions.insert(s_actions.end(),
                                     std::make_move_iterator(s_pending.begin()),
                                     std::make_move_iterator(s_pending.end()));
                    s_pending.clear();
                }
                s_actions.erase(
                    std::remove_if(s_actions.begin(), s_actions.end(),
                                   [](const DelayedAction &a) { return a.cancelled; }),
                    s_actions.end());
            }
            catch (...)
            {
                // Never throw while unwinding through Unreal's ProcessEvent.
                logger::log_error("DELAY", "Timer cleanup failed; retrying on next tick");
            }
        }
    };

    // ═══════════════════════════════════════════════════════════════════════

    void init()
    {
        std::lock_guard<std::recursive_mutex> lock(s_mutex);
        s_actions.clear();
        s_perf.clear();
        s_perf_last_report = std::chrono::steady_clock::now();
        s_last_scan = {};
        s_initialized = true;
        logger::log_info("DELAY", "Delayed action system initialized");
    }

    void tick_game_thread()
    {
        if (!s_initialized)
            return;

        // Guard against re-entrant ticks.  When a delayed-action callback
        // calls Lua Call() → ProcessEvent → hooked_process_event → tick,
        // we must NOT re-process the action list.  Just return immediately.
        if (s_ticking)
            return;

        // ProcessEvent may fire thousands of times in one rendered frame.
        // Timer deadlines need millisecond precision, not a full vector walk
        // for every Blueprint call. Keep a 4 ms upper bound on dispatch jitter
        // while limiting scheduler work to at most 250 scans/second.
        auto now = std::chrono::steady_clock::now();
        if (now - s_last_scan < std::chrono::milliseconds(4))
            return;
        s_last_scan = now;

        std::lock_guard<std::recursive_mutex> lock(s_mutex);

        // Mark that we're iterating — add_action() will use s_pending instead
        s_ticking = true;
        TickCleanup cleanup;

        // Process all pending actions using INDEX-BASED iteration.
        // We must NOT use range-for or iterators because callbacks can call
        // add_action() which appends to s_pending (not s_actions during tick).
        // We cache the size upfront so newly-merged actions from a previous
        // callback in this same tick don't get processed twice.
        size_t count = s_actions.size();
        for (size_t i = 0; i < count; i++)
        {
            auto &action = s_actions[i];
            if (action.cancelled)
                continue;

            bool should_fire = false;

            if (action.is_frame_based)
            {
                action.accumulated_frames++;
                if (action.accumulated_frames >= action.delay_frames)
                {
                    should_fire = true;
                    action.accumulated_frames = 0;
                }
            }
            else
            {
                double elapsed_ms = std::chrono::duration<double, std::milli>(now - action.last_tick).count();
                action.accumulated_ms += elapsed_ms;
                action.last_tick = now;

                if (action.accumulated_ms >= action.delay_ms)
                {
                    should_fire = true;
                    action.accumulated_ms -= action.delay_ms; // preserve excess for loops
                }
            }

            if (should_fire)
            {
                // For one-shot actions, mark cancelled BEFORE calling the callback.
                // This prevents re-entrant tick_game_thread() (triggered by Lua
                // Call() → ProcessEvent → hooked_process_event → tick) from
                // firing the same one-shot action again while we're still inside
                // its callback.
                if (!action.is_loop)
                {
                    action.cancelled = true;
                }

                auto callback_start = std::chrono::steady_clock::now();
                std::snprintf(active_owner, sizeof(active_owner), "%s", action.owner.c_str());
                active_handle = action.handle;
                s_active_owner_hash.store(hash_owner(action.owner), std::memory_order_release);
                s_active_action_handle.store(action.handle, std::memory_order_release);
                try
                {
                    // A regular sol::function call invokes Lua without a protected
                    // boundary. An error in any delayed mod callback then reaches
                    // sol's panic handler and aborts the entire game thread.
                    // Do not resolve sol2's process-global default handler
                    // while running a mod callback. A failed Lua global lookup
                    // here used to throw from a noexcept constructor and
                    // terminate the entire GameThread (tombstone_14).
                    sol::reference no_handler(action.callback.lua_state(), sol::lua_nil);
                    sol::protected_function callback(action.callback, std::move(no_handler));
                    auto result = callback();
                    if (!result.valid())
                    {
                        sol::error err = result;
                        logger::log_error("DELAY", "Delayed action %lu owner=%s error: %s",
                                          (unsigned long)action.handle, action.owner.c_str(), err.what());
                        action.cancelled = true;
                    }
                    else if (action.is_loop && result.get_type() == sol::type::boolean && result.get<bool>())
                    {
                        action.cancelled = true;
                    }
                }
                catch (const std::exception &err)
                {
                    logger::log_error("DELAY", "Delayed action %lu owner=%s exception: %s",
                                      (unsigned long)action.handle, action.owner.c_str(), err.what());
                    action.cancelled = true;
                }
                catch (...)
                {
                    logger::log_error("DELAY", "Delayed action %lu owner=%s threw an unknown exception",
                                      (unsigned long)action.handle, action.owner.c_str());
                    action.cancelled = true;
                }
                active_owner[0] = '\0';
                active_handle = 0;
                s_active_action_handle.store(0, std::memory_order_release);
                s_active_owner_hash.store(0, std::memory_order_release);
                double callback_ms = std::chrono::duration<double, std::milli>(
                    std::chrono::steady_clock::now() - callback_start).count();
                auto &bucket = s_perf[action.owner.empty() ? "<unowned>" : action.owner];
                bucket.calls++;
                bucket.total_ms += callback_ms;
                bucket.max_ms = std::max(bucket.max_ms, callback_ms);
            }
        }

        if (std::chrono::steady_clock::now() - s_perf_last_report >= std::chrono::seconds(15))
        {
            for (const auto &[owner, bucket] : s_perf)
                logger::log_info("PERF", "Lua delayed %s: %llu calls, %.2f ms total, %.2f ms max / 15s",
                                 owner.c_str(), (unsigned long long)bucket.calls,
                                 bucket.total_ms, bucket.max_ms);
            s_perf.clear();
            report_process_memory(s_actions.size() + s_pending.size());
            s_perf_last_report = std::chrono::steady_clock::now();
        }

    }

    void cancel(uint64_t handle)
    {
        std::lock_guard<std::recursive_mutex> lock(s_mutex);
        for (auto &action : s_actions)
        {
            if (action.handle == handle)
            {
                action.cancelled = true;
                return;
            }
        }
    }

    int cancel_all_for_mod(const std::string &mod)
    {
        if (mod.empty())
            return 0;
        std::lock_guard<std::recursive_mutex> lock(s_mutex);
        int cancelled = 0;
        for (auto &action : s_actions)
        {
            if (!action.cancelled && action.owner == mod)
            {
                action.cancelled = true;
                cancelled++;
            }
        }
        // Actions registered from a callback during THIS tick sit in s_pending
        for (auto &action : s_pending)
        {
            if (!action.cancelled && action.owner == mod)
            {
                action.cancelled = true;
                cancelled++;
            }
        }
        return cancelled;
    }

    bool is_valid(uint64_t handle)
    {
        std::lock_guard<std::recursive_mutex> lock(s_mutex);
        for (const auto &action : s_actions)
        {
            if (action.handle == handle && !action.cancelled)
            {
                return true;
            }
        }
        return false;
    }

    bool set_interval(uint64_t handle, double delay_ms)
    {
        if (!std::isfinite(delay_ms) || delay_ms < 1.0 || delay_ms > 600000.0)
            return false;
        std::lock_guard<std::recursive_mutex> lock(s_mutex);
        for (auto *list : {&s_actions, &s_pending})
        {
            for (auto &action : *list)
            {
                if (action.handle != handle || action.cancelled ||
                    !action.is_loop || action.is_frame_based)
                    continue;
                action.delay_ms = delay_ms;
                action.accumulated_ms = 0.0;
                action.last_tick = std::chrono::steady_clock::now();
                return true;
            }
        }
        return false;
    }

    // ═══════════════════════════════════════════════════════════════════════
    // Internal: add an action
    // ═══════════════════════════════════════════════════════════════════════

    // Owner (MOD_NAME) of the registering environment, so a mod's loops can
    // be cancelled wholesale on unload. "" when there is no mod env.
    static std::string owner_from_env(const sol::this_environment &te)
    {
        if (te.env)
        {
            sol::optional<std::string> mn = (*te.env)["MOD_NAME"];
            if (mn && !mn->empty())
                return *mn;
        }
        // Calls made from inside a delayed mod callback often reach these
        // globally registered C functions without a sol::this_environment.
        // Inherit the executing action's owner so a hot reload cancels every
        // descendant callback before unloading its Lua closure.
        if (active_owner[0] != '\0')
            return std::string(active_owner);
        return std::string();
    }

    static uint64_t add_action(sol::function callback, double delay_ms, int delay_frames,
                               bool is_loop, bool is_frame_based, bool game_thread,
                               const std::string &owner = std::string())
    {
        std::lock_guard<std::recursive_mutex> lock(s_mutex);

        DelayedAction action;
        action.handle = s_next_handle.fetch_add(1);
        action.owner = owner;
        action.callback = callback;
        action.delay_ms = delay_ms;
        action.delay_frames = delay_frames;
        action.is_frame_based = is_frame_based;
        action.is_loop = is_loop;
        action.cancelled = false;
        action.execute_on_game_thread = game_thread;
        action.accumulated_ms = 0.0;
        action.accumulated_frames = 0;
        action.last_tick = std::chrono::steady_clock::now();
        if (action.owner == "PFX_FingerMode")
            logger::log_info("DELAY", "FingerMode timer handle=%lu interval=%.0f loop=%d",
                             (unsigned long)action.handle, action.delay_ms, action.is_loop ? 1 : 0);

        // If tick_game_thread() is currently iterating s_actions, push to
        // s_pending instead to avoid invalidating the iteration.
        // s_pending is merged into s_actions after the iteration completes.
        if (s_ticking)
        {
            s_pending.push_back(std::move(action));
            return s_pending.back().handle;
        }
        else
        {
            s_actions.push_back(std::move(action));
            return s_actions.back().handle;
        }
    }

    // ═══════════════════════════════════════════════════════════════════════
    // Register all UE4SS-compatible delayed action functions
    // ═══════════════════════════════════════════════════════════════════════

    void register_all(sol::state &lua)
    {

        // ── ExecuteWithDelay(delayInMilliseconds, callback) → handle
        // Executes callback once after delay on the game thread
        lua.set_function("ExecuteWithDelay", [](sol::this_environment te, double delay_ms, sol::function callback) -> uint64_t
                         { return add_action(callback, delay_ms, 0, false, false, true, owner_from_env(te)); });

        // ── ExecuteAsync(callback) → handle
        // Executes callback on next tick (0ms delay, one-shot)
        lua.set_function("ExecuteAsync", [](sol::this_environment te, sol::function callback) -> uint64_t
                         { return add_action(callback, 0, 0, false, false, false, owner_from_env(te)); });

        // ── LoopAsync(delayInMilliseconds, callback) → handle
        // Executes callback repeatedly every delay_ms
        lua.set_function("LoopAsync", [](sol::this_environment te, double delay_ms, sol::function callback) -> uint64_t
                         { return add_action(callback, delay_ms, 0, true, false, false, owner_from_env(te)); });

        // ── ExecuteInGameThread(callback)
        // Already exists in lua_bindings.cpp — this is a backup
        // We register it here too so the delayed system has its own version
        // (The lua_bindings version takes priority since it's registered first)

        // ── ExecuteInGameThreadWithDelay(delayInMilliseconds, callback) → handle
        lua.set_function("ExecuteInGameThreadWithDelay", [](sol::this_environment te, double delay_ms, sol::function callback) -> uint64_t
                         { return add_action(callback, delay_ms, 0, false, false, true, owner_from_env(te)); });

        // ── LoopInGameThread(delayInMilliseconds, callback) → handle
        lua.set_function("LoopInGameThread", [](sol::this_environment te, double delay_ms, sol::function callback) -> uint64_t
                         { return add_action(callback, delay_ms, 0, true, false, true, owner_from_env(te)); });

        // ── Frame-based variants ─────────────────────────────────────────

        // ── ExecuteWithDelayFrames(delayInFrames, callback) → handle
        lua.set_function("ExecuteWithDelayFrames", [](sol::this_environment te, int delay_frames, sol::function callback) -> uint64_t
                         { return add_action(callback, 0, delay_frames, false, true, true, owner_from_env(te)); });

        // ── LoopAsyncFrames(delayInFrames, callback) → handle
        lua.set_function("LoopAsyncFrames", [](sol::this_environment te, int delay_frames, sol::function callback) -> uint64_t
                         { return add_action(callback, 0, delay_frames, true, true, false, owner_from_env(te)); });

        // ── LoopInGameThreadFrames(delayInFrames, callback) → handle
        lua.set_function("LoopInGameThreadFrames", [](sol::this_environment te, int delay_frames, sol::function callback) -> uint64_t
                         { return add_action(callback, 0, delay_frames, true, true, true, owner_from_env(te)); });

        // ── ExecuteInGameThreadWithDelayFrames(delayInFrames, callback) → handle
        lua.set_function("ExecuteInGameThreadWithDelayFrames", [](sol::this_environment te, int delay_frames, sol::function callback) -> uint64_t
                         { return add_action(callback, 0, delay_frames, false, true, true, owner_from_env(te)); });

        // ── Handle management ────────────────────────────────────────────

        // ── CancelDelayedAction(handle)
        lua.set_function("CancelDelayedAction", [](uint64_t handle)
                         { cancel(handle); });

        // ── IsDelayedActionValid(handle) → bool
        lua.set_function("IsDelayedActionValid", [](uint64_t handle) -> bool
                         { return is_valid(handle); });

        lua.set_function("SetDelayedActionInterval", [](uint64_t handle, double delay_ms) -> bool
                         { return set_interval(handle, delay_ms); });

        logger::log_info("LUA", "Delayed action API registered (12 functions)");
    }

} // namespace lua_delayed
