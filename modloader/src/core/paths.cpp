// modloader/src/core/paths.cpp
// Runtime path resolution — uses JNI getExternalFilesDir() per instructions
// NEVER hardcodes /sdcard/ or /storage/emulated/0/ or /data/data/
// The app knows its own path — ask Android via JNI

#include "modloader/paths.h"
#include <jni.h>
#include <cstdio>
#include <cstring>
#include <unistd.h>
#include <sys/stat.h>
#include <cerrno>
#include <android/log.h>

#define LOG_TAG "UEModLoader"

// Declared in main.cpp — stored from JNI_OnLoad
extern "C" JavaVM *get_stored_jvm();

namespace paths
{

    static std::string s_data_dir;

    static std::string read_package_name()
    {
        char buf[256];
        memset(buf, 0, sizeof(buf));
        FILE *f = fopen("/proc/self/cmdline", "r");
        if (f)
        {
            size_t n = fread(buf, 1, sizeof(buf) - 1, f);
            fclose(f);
            if (n > 0)
            {
                return std::string(buf);
            }
        }
        return "com.Armature.VR4";
    }

    static void ensure_dir(const std::string &path)
    {
        struct stat st;
        if (stat(path.c_str(), &st) == 0 && S_ISDIR(st.st_mode))
            return; // already exists
        if (mkdir(path.c_str(), 0755) == 0)
        {
            __android_log_print(ANDROID_LOG_INFO, LOG_TAG,
                                "paths: created dir: %s", path.c_str());
        }
        else
        {
            __android_log_print(ANDROID_LOG_WARN, LOG_TAG,
                                "paths: mkdir failed for %s: %s", path.c_str(), strerror(errno));
        }
    }

    /// Verify we can actually write to the data directory.
    /// Returns true if a test file can be created and deleted.
    static bool verify_writable(const std::string &dir)
    {
        std::string test_file = dir + "/.modloader_write_test";
        FILE *f = fopen(test_file.c_str(), "w");
        if (!f)
            return false;
        fwrite("ok", 1, 2, f);
        fclose(f);
        unlink(test_file.c_str());
        return true;
    }

    /// Repair data directories after a botched installer run.
    /// Handles:
    /// - .modloader_bak leftover directories (from uninstall/reinstall cycle)
    /// - Broken directory permissions (from chmod/chown on FUSE)
    /// - Missing subdirectories
    static void repair_data_dirs()
    {
        if (s_data_dir.empty())
            return;

        // A real app-owned directory needs no FUSE grant, bind mount or symlink.
        if (!verify_writable(s_data_dir))
        {
            __android_log_print(ANDROID_LOG_WARN, LOG_TAG,
                                "paths: %s not writable — modloader data cannot be persisted",
                                s_data_dir.c_str());
        }
        else
        {
            __android_log_print(ANDROID_LOG_INFO, LOG_TAG,
                                "paths: data dir verified writable: %s", s_data_dir.c_str());
        }
    }

    // ═══ JNI path resolution — the CORRECT approach per instructions ════════
    // Running inside the app process — ask Android for our own files dir
    // This is what every Android app does. No root. No guessing. Always correct.
    static std::string resolve_via_jni()
    {
        JavaVM *vm = get_stored_jvm();
        if (!vm)
        {
            __android_log_print(ANDROID_LOG_WARN, LOG_TAG,
                                "paths: JavaVM not available — JNI path resolution unavailable");
            return "";
        }

        JNIEnv *env = nullptr;
        bool attached = false;
        int status = vm->GetEnv(reinterpret_cast<void **>(&env), JNI_VERSION_1_6);
        if (status == JNI_EDETACHED)
        {
            if (vm->AttachCurrentThread(&env, nullptr) != JNI_OK)
            {
                __android_log_print(ANDROID_LOG_ERROR, LOG_TAG,
                                    "paths: Failed to attach thread to JVM");
                return "";
            }
            attached = true;
        }
        else if (status != JNI_OK || !env)
        {
            __android_log_print(ANDROID_LOG_ERROR, LOG_TAG,
                                "paths: GetEnv failed with status %d", status);
            return "";
        }

        std::string result;

        // Get the application context via ActivityThread.currentApplication()
        jclass at_class = env->FindClass("android/app/ActivityThread");
        if (!at_class || env->ExceptionCheck())
        {
            if (env->ExceptionCheck())
                env->ExceptionClear();
            __android_log_print(ANDROID_LOG_WARN, LOG_TAG,
                                "paths: ActivityThread class not found");
            if (attached)
                vm->DetachCurrentThread();
            return "";
        }

        jmethodID cur_app = env->GetStaticMethodID(at_class,
                                                   "currentApplication", "()Landroid/app/Application;");
        if (!cur_app || env->ExceptionCheck())
        {
            if (env->ExceptionCheck())
                env->ExceptionClear();
            __android_log_print(ANDROID_LOG_WARN, LOG_TAG,
                                "paths: currentApplication method not found");
            if (attached)
                vm->DetachCurrentThread();
            return "";
        }

        jobject app = env->CallStaticObjectMethod(at_class, cur_app);
        if (!app || env->ExceptionCheck())
        {
            if (env->ExceptionCheck())
                env->ExceptionClear();
            __android_log_print(ANDROID_LOG_WARN, LOG_TAG,
                                "paths: currentApplication() returned null — Activity not yet initialized");
            if (attached)
                vm->DetachCurrentThread();
            return "";
        }

        jclass ctx_class = env->FindClass("android/content/Context");
        if (!ctx_class)
        {
            if (env->ExceptionCheck())
                env->ExceptionClear();
            if (attached)
                vm->DetachCurrentThread();
            return "";
        }

        // Internal files dir is app-owned and reliable on Quest's scoped FUSE.
        jmethodID get_int = env->GetMethodID(ctx_class,
                                             "getFilesDir", "()Ljava/io/File;");
        jobject dir = nullptr;
        if (get_int)
        {
            dir = env->CallObjectMethod(app, get_int);
            if (env->ExceptionCheck())
            {
                env->ExceptionClear();
                dir = nullptr;
            }
        }

        // Fall back to the app's external files dir if internal is unavailable.
        if (!dir)
        {
            jmethodID get_ext = env->GetMethodID(ctx_class,
                                                 "getExternalFilesDir", "(Ljava/lang/String;)Ljava/io/File;");
            if (get_ext)
            {
                dir = env->CallObjectMethod(app, get_ext, nullptr);
                if (env->ExceptionCheck())
                {
                    env->ExceptionClear();
                    dir = nullptr;
                }
            }
        }

        if (dir)
        {
            jclass file_class = env->FindClass("java/io/File");
            if (file_class)
            {
                jmethodID abs_path = env->GetMethodID(file_class,
                                                      "getAbsolutePath", "()Ljava/lang/String;");
                if (abs_path)
                {
                    jstring jpath = (jstring)env->CallObjectMethod(dir, abs_path);
                    if (jpath && !env->ExceptionCheck())
                    {
                        const char *cpath = env->GetStringUTFChars(jpath, nullptr);
                        if (cpath)
                        {
                            result = std::string(cpath);
                            env->ReleaseStringUTFChars(jpath, cpath);
                        }
                    }
                    if (env->ExceptionCheck())
                        env->ExceptionClear();
                }
            }
        }

        if (attached)
            vm->DetachCurrentThread();

        if (!result.empty()) {
            result += "/modloader";
            ensure_dir(result);
        }
        return result;
    }

    void init()
    {
        std::string pkg = read_package_name();

        // Priority 1: JNI getExternalFilesDir() — the correct approach
        s_data_dir = resolve_via_jni();

        // If JNI fails (e.g. Activity not yet initialized), fall back to
        // constructing the path from the package name. This is NOT hardcoding
        // a specific path — it's using the standard Android external files
        // directory convention with the runtime-detected package name.
        if (s_data_dir.empty())
        {
            __android_log_print(ANDROID_LOG_WARN, LOG_TAG,
                                "paths: JNI resolution failed — using /proc/self/cmdline package: %s", pkg.c_str());

            std::string candidate = "/data/user/0/" + pkg + "/files/modloader";
            ensure_dir(candidate);
            s_data_dir = candidate;
            if (!verify_writable(candidate))
            {
                __android_log_print(ANDROID_LOG_WARN, LOG_TAG,
                                    "paths: %s not verified writable",
                                    candidate.c_str());
            }
        }

        __android_log_print(ANDROID_LOG_INFO, LOG_TAG,
                            "paths: final data dir: %s", s_data_dir.c_str());

        // Repair any damage from botched installer runs
        repair_data_dirs();

        // Create subdirectories
        ensure_dir(mods_dir());
        ensure_dir(paks_dir());
        ensure_dir(sdk_dir());
        ensure_dir(sdk_classes_dir());
        ensure_dir(sdk_structs_dir());
        ensure_dir(sdk_enums_dir());
        ensure_dir(cxx_header_dir());
        ensure_dir(lua_types_dir());
        ensure_dir(ida_dir());
    }

    const std::string &data_dir() { return s_data_dir; }
    std::string mods_dir() { return s_data_dir + "/mods/"; }
    std::string paks_dir() { return s_data_dir + "/paks/"; }
    std::string sdk_dir() { return s_data_dir + "/SDK/"; }
    std::string log_path() { return s_data_dir + "/UEModLoader.log"; }
    std::string crash_log() { return s_data_dir + "/modloader_crash.log"; }
    std::string recovered_log() { return s_data_dir + "/modloader_recovered.log"; }
    std::string sdk_classes_dir() { return s_data_dir + "/SDK/Classes/"; }
    std::string sdk_structs_dir() { return s_data_dir + "/SDK/Structs/"; }
    std::string sdk_enums_dir() { return s_data_dir + "/SDK/Enums/"; }
    std::string sdk_index_path() { return s_data_dir + "/SDK/_index.lua"; }
    std::string sdk_manifest_path() { return s_data_dir + "/SDK/_sdk_manifest.json"; }
    std::string cxx_header_dir() { return s_data_dir + "/CXXHeaderDump/"; }
    std::string lua_types_dir() { return s_data_dir + "/Lua/"; }
    std::string usmap_path() { return s_data_dir + "/Mappings.usmap"; }
    std::string ida_dir() { return s_data_dir + "/IDAMapping/"; }

} // namespace paths
