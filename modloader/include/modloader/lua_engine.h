#pragma once
// modloader/include/modloader/lua_engine.h
// Sol2-based Lua 5.4 engine — creates the Lua state, exposes the full API

#include <string>
#include <mutex>
#include <cstddef>

#define SOL_ALL_SAFETIES_ON 1
#include <sol/sol.hpp>

namespace lua_engine
{

    struct ExecResult
    {
        bool success;
        std::string output;
        std::string error;
    };

    // Initialize the Lua engine — creates the state, registers all bindings
    bool init();

    // Get the global Lua state
    sol::state &state();

    // Check if initialized
    bool is_initialized();
    // Bytes currently allocated by the Lua VM, including state creation.
    size_t memory_bytes();

    // Shared recursive execution mutex for ALL C++ entrypoints into the Lua VM.
    // Recursive because Lua callbacks can legitimately re-enter via ProcessEvent.
    std::recursive_mutex &execution_mutex();

    // Execute a Lua string (for ADB exec_lua)
    // max_instructions: 0 = unlimited, >0 = abort after N Lua VM instructions (prevents infinite loops/recursion)
    ExecResult exec_string(const std::string &code, const std::string &chunk_name = "=exec", int max_instructions = 0);

    // Load and execute a Lua file
    ExecResult exec_file(const std::string &filepath);

    // Execute a Lua file in a sandboxed environment
    ExecResult exec_file_in_env(const std::string &filepath, sol::environment &env);

    // Create a sandboxed environment for a mod
    sol::environment create_mod_environment(const std::string &mod_name);

    // Recover the main Lua thread after a native fault (SIGSEGV/SIGBUS) escaped
    // the Lua VM via siglongjmp — e.g. a mod's native call faulted mid-load and
    // was recovered by the mod-load crash guard, which unwinds the C++ stack but
    // NOT the Lua call stack, leaving L->ci / L->top dangling. Left uncleaned, the
    // next GC cycle traverses the corrupt thread and crashes (traversethread).
    // This calls lua_closethread() to unwind the CallInfo list back to base and
    // reset the stack, WITHOUT touching globals/registry (loaded mods survive).
    // Safe/no-op if not initialized. Returns true if a reset was performed.
    bool reset_after_crash();

    // Shutdown — closes the Lua state
    void shutdown();

} // namespace lua_engine
