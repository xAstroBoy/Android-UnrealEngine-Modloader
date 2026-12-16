// modloader/src/util/safe_call.cpp
// ═══════════════════════════════════════════════════════════════════════════
// Safe-call wrapper — DUAL crash recovery
//
// 1. try/catch — catches C++ exceptions (std::exception, std::bad_alloc, etc.)
// 2. sigsetjmp/siglongjmp — catches fatal signals (SIGSEGV, SIGBUS, SIGFPE)
//
// The signal recovery cooperates with crash_handler.h:
//   - crash_handler installs a global SIGSEGV/SIGBUS/SIGFPE handler
//   - when a signal fires, it checks safe_call::is_in_safe_region()
//   - if true, it calls safe_call::signal_recovery() which does siglongjmp
//   - if false, it proceeds with the default crash behavior (tombstone/abort)
//
// Thread safety: all mutable state is thread_local. No contention.
// ═══════════════════════════════════════════════════════════════════════════

#include "modloader/safe_call.h"
#include "modloader/crash_handler.h"
#include "modloader/logger.h"
#include <atomic>
#include <cstring>
#include <csignal>
#include <csetjmp>
#include <cerrno>
#include <exception>
#include <stdexcept>
#include <inttypes.h>
#include <fcntl.h>
#include <unistd.h>

namespace safe_call
{

    // ═══ Thread-local state ═════════════════════════════════════════════════
    // Each thread has its own recovery point and flags. execute() can be
    // nested (for example a native hook invoking a Lua native call), so the
    // outer checkpoint must be restored when the inner call finishes.

    struct ThreadState
    {
        sigjmp_buf jmp_buf;          // recovery point for siglongjmp
        volatile int in_safe_region; // 1 if inside execute(), 0 otherwise
        int recovered_signal;        // signal number that triggered recovery
        uintptr_t recovered_fault;   // fault address from siginfo
    };

    static thread_local ThreadState t_state = {};

    // ═══ Global statistics ══════════════════════════════════════════════════
    static std::atomic<uint64_t> s_total_recoveries{0};
    static std::atomic<uint64_t> s_exception_count{0};
    static std::atomic<uint64_t> s_signal_count{0};
    static std::atomic<uint64_t> s_probe_signal_recoveries{0};
    static thread_local std::string t_last_context;

    // ═══ Initialization ═════════════════════════════════════════════════════
    void init()
    {
        // Nothing heavy to do — thread_local state is zero-initialized.
        // The crash_handler module does the actual signal handler installation.
        // We just provide the is_in_safe_region() / signal_recovery() API
        // that the crash handler calls into.
        logger::log_info("SAFECALL", "Safe-call subsystem initialized (try/catch + signal recovery)");
    }

    // ═══ Full protection: try/catch + signal recovery ═══════════════════════
    Result execute(const std::function<void()> &func, const std::string &context)
    {
        Result result;
        result.ok = false;
        result.signal = 0;
        result.fault_addr = 0;

        // Ensure this thread has a large alt-stack so the SA_ONSTACK handler can
        // run (and siglongjmp back here) even after a stack overflow/smash inside
        // func(). Without it the handler double-faults on the broken stack.
        crash_handler::ensure_thread_sigaltstack();

        sigjmp_buf parent_jmp;
        const int parent_active = t_state.in_safe_region;
        const int parent_signal = t_state.recovered_signal;
        const uintptr_t parent_fault = t_state.recovered_fault;
        if (parent_active)
            std::memcpy(&parent_jmp, &t_state.jmp_buf, sizeof(parent_jmp));
        auto restore_parent = [&]()
        {
            if (parent_active)
                std::memcpy(&t_state.jmp_buf, &parent_jmp, sizeof(parent_jmp));
            t_state.recovered_signal = parent_signal;
            t_state.recovered_fault = parent_fault;
            t_state.in_safe_region = parent_active;
        };

        // ── Layer 1: sigsetjmp for signal-based crashes ─────────────────────
        // Set up the recovery point FIRST so that if a signal fires inside
        // the try block, we have somewhere to jump back to.
        t_state.recovered_signal = 0;
        t_state.recovered_fault = 0;
        t_state.in_safe_region = 1;

        int sig = sigsetjmp(t_state.jmp_buf, 1); // save signal mask
        if (sig != 0)
        {
            // ── SIGNAL RECOVERED ────────────────────────────────────────────
            // siglongjmp brought us here from the signal handler.
            t_state.in_safe_region = 0;

            result.signal = t_state.recovered_signal;
            result.fault_addr = t_state.recovered_fault;

            const char *sig_name = "UNKNOWN";
            switch (result.signal)
            {
            case SIGSEGV:
                sig_name = "SIGSEGV";
                break;
            case SIGBUS:
                sig_name = "SIGBUS";
                break;
            case SIGFPE:
                sig_name = "SIGFPE";
                break;
            case SIGABRT:
                sig_name = "SIGABRT";
                break;
            }

            char msg[512];
            snprintf(msg, sizeof(msg),
                     "Signal %s (%d) at fault_addr=0x%lX [%s]",
                     sig_name, result.signal,
                     static_cast<unsigned long>(result.fault_addr),
                     context.c_str());
            result.error_msg = msg;

            s_total_recoveries.fetch_add(1, std::memory_order_relaxed);
            s_signal_count.fetch_add(1, std::memory_order_relaxed);
            t_last_context = context;

            const bool probe_context = (context == "probe_read" || context == "safe_memcpy");
            if (probe_context)
            {
                uint64_t n = s_probe_signal_recoveries.fetch_add(1, std::memory_order_relaxed) + 1;
                // Probe failures are expected during heuristic scans. Log every 200th
                // recovery to keep diagnostics without flooding logcat/UEModLoader.log.
                if (n == 1 || (n % 200) == 0)
                {
                    logger::log_warn("SAFECALL",
                                     "Probe signal recoveries=%" PRIu64 " (latest: sig=%d fault=0x%lX)",
                                     n, result.signal,
                                     static_cast<unsigned long>(result.fault_addr));
                }
            }
            else
            {
                logger::log_error("SAFECALL",
                                  "SIGNAL RECOVERY: %s (sig=%d, fault=0x%lX) — recovered",
                                  context.c_str(), result.signal,
                                  static_cast<unsigned long>(result.fault_addr));
            }

            restore_parent();
            return result;
        }

        // ── Layer 2: try/catch for C++ exceptions ───────────────────────────
        try
        {
            func();
            result.ok = true;
        }
        catch (const std::exception &e)
        {
            result.error_msg = std::string("C++ exception: ") + e.what() + " [" + context + "]";
            s_total_recoveries.fetch_add(1, std::memory_order_relaxed);
            s_exception_count.fetch_add(1, std::memory_order_relaxed);
            t_last_context = context;
            logger::log_error("SAFECALL", "EXCEPTION: %s — %s", context.c_str(), e.what());
        }
        catch (...)
        {
            result.error_msg = std::string("Unknown C++ exception [") + context + "]";
            s_total_recoveries.fetch_add(1, std::memory_order_relaxed);
            s_exception_count.fetch_add(1, std::memory_order_relaxed);
            t_last_context = context;
            logger::log_error("SAFECALL", "UNKNOWN EXCEPTION: %s", context.c_str());
        }

        restore_parent();
        return result;
    }

    // ═══ Exception-only protection (RAII-safe) ══════════════════════════════
    Result execute_safe(const std::function<void()> &func, const std::string &context)
    {
        Result result;
        result.ok = false;
        result.signal = 0;
        result.fault_addr = 0;

        try
        {
            func();
            result.ok = true;
        }
        catch (const std::exception &e)
        {
            result.error_msg = std::string("C++ exception: ") + e.what() + " [" + context + "]";
            s_total_recoveries.fetch_add(1, std::memory_order_relaxed);
            s_exception_count.fetch_add(1, std::memory_order_relaxed);
            t_last_context = context;
            logger::log_error("SAFECALL", "EXCEPTION (safe): %s — %s", context.c_str(), e.what());
        }
        catch (...)
        {
            result.error_msg = std::string("Unknown C++ exception [") + context + "]";
            s_total_recoveries.fetch_add(1, std::memory_order_relaxed);
            s_exception_count.fetch_add(1, std::memory_order_relaxed);
            t_last_context = context;
            logger::log_error("SAFECALL", "UNKNOWN EXCEPTION (safe): %s", context.c_str());
        }

        return result;
    }

    // ═══ Non-faulting /proc/self/mem probe fd ═══════════════════════════════
    // A readability test must never itself crash. Dereferencing the pointer and
    // catching the SIGSEGV (the old approach) both relied on the crash handler
    // and turned every heuristic-scan miss into an expensive signal round-trip.
    // Reading through /proc/self/mem instead is kernel-mediated: pread returns
    // -1/EIO for unmapped or PROT_NONE pages instead of raising a signal, so the
    // offset scanner can probe millions of garbage candidates without a single
    // fault. Same primitive the ADB bridge's mem_read uses. O_RDONLY: probing
    // never writes. The fd lives for the process; we never close it.
    static int probe_mem_fd()
    {
        static int fd = -1;
        if (fd < 0)
            fd = open("/proc/self/mem", O_RDONLY | O_CLOEXEC);
        return fd;
    }

    // ═══ Pointer probe (non-faulting) ═══════════════════════════════════════
    bool probe_read(const void *addr, size_t size)
    {
        if (!addr)
            return false;
        int fd = probe_mem_fd();
        if (fd < 0)
            return false;

        off64_t base = static_cast<off64_t>(reinterpret_cast<uintptr_t>(addr));
        uint8_t b;
        // Verify the first and last byte of the range are mapped/readable.
        if (pread64(fd, &b, 1, base) != 1)
            return false;
        if (size > 1)
        {
            if (pread64(fd, &b, 1, base + static_cast<off64_t>(size - 1)) != 1)
                return false;
        }
        return true;
    }

    // ═══ Safe memcpy (non-faulting) ═════════════════════════════════════════
    bool safe_memcpy(void *out, const void *addr, size_t size)
    {
        if (!addr || !out || size == 0)
            return false;
        int fd = probe_mem_fd();
        if (fd < 0)
            return false;
        return pread64(fd, out, size,
                       static_cast<off64_t>(reinterpret_cast<uintptr_t>(addr))) ==
               static_cast<ssize_t>(size);
    }

    // ═══ Statistics ═════════════════════════════════════════════════════════
    uint64_t crash_recovery_count()
    {
        return s_total_recoveries.load(std::memory_order_relaxed);
    }

    uint64_t exception_count()
    {
        return s_exception_count.load(std::memory_order_relaxed);
    }

    uint64_t signal_recovery_count()
    {
        return s_signal_count.load(std::memory_order_relaxed);
    }

    const std::string &last_crash_context()
    {
        return t_last_context;
    }

    // ═══ Thread-local state queries (for crash_handler) ═════════════════════
    bool is_in_safe_region()
    {
        return t_state.in_safe_region != 0;
    }

    void signal_recovery(int sig, uintptr_t fault_addr)
    {
        // Called by the crash handler's signal handler.
        // Store the signal info so execute() can read it after siglongjmp.
        t_state.recovered_signal = sig;
        t_state.recovered_fault = fault_addr;
        t_state.in_safe_region = 0;

        // Jump back to the sigsetjmp in execute().
        // The non-zero value tells execute() that a signal was caught.
        siglongjmp(t_state.jmp_buf, sig);
    }

} // namespace safe_call
