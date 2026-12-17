// CoopSync's C++ part (Mods/CoopSync/dlls/main.dll), for the Lua mod of the
// same folder. Taken from meigrafd's fork (github.com/meigrafd/
// Caretakers-Multiplayer, native/, GPL-3.0): the engine's create and delete
// listeners and the weak handles. native.lua falls back to plain Lua when the
// DLL is not there.
//   CoopNativeTime()     -> microseconds, for measuring
//   CoopNativeHold / Alive / Object / Drop / First / Set / Find -> objects.hpp
//   CoopNativeWatchNew / NewSince -> created.hpp
//   CoopNativeTrack / Events      -> live.hpp
//   CoopNativeHooks / WatchEnd & co. -> hooks.hpp: an actor's end as it happens
//   CoopNativeSaveBytes / ApplyProps / Restore -> persist.hpp: a placed thing
//                          as the game's save record (placed.lua)
// Nothing here may throw: UE4SS turns an exception into a Lua error.
#include <Windows.h>

#include "created.hpp"
#include "hooks.hpp"
#include "live.hpp"
#include "objects.hpp"
#include "persist.hpp"
#include "ue4ss_abi.hpp"

using RC::Lua;

namespace
{
    constexpr auto LUA_MOD = L"CoopSync";

    int time(const Lua& lua)
    {
        LARGE_INTEGER now, perSecond;
        QueryPerformanceCounter(&now);
        QueryPerformanceFrequency(&perSecond);
        lua.set_number(static_cast<double>(now.QuadPart) * 1e6 / static_cast<double>(perSecond.QuadPart));
        return 1;
    }

    class CoopSyncNative final : public RC::CppUserModBase
    {
      public:
        CoopSyncNative()
        {
            ModName = L"CoopSyncNative";
            ModVersion = L"1";
        }

        ~CoopSyncNative() override
        {
            // The game would call a listener of an unloaded DLL.
            coopsync::hooks::stop();
            coopsync::created::stop();
            coopsync::live::stop();
        }

        using CppUserModBase::on_lua_start;
        // Called before the Lua mod's main.lua runs. All its states share their
        // globals, so one registration serves hooks and timers as well.
        auto on_lua_start(RC::StringViewType mod, Lua& lua, Lua&, Lua&, Lua*) -> void override
        {
            if (mod != LUA_MOD) return;
            lua.register_function("CoopNativeTime", &time);
            // A new start of the Lua mod: its handles were for the one before.
            coopsync::objects::reset();
            coopsync::objects::register_all(lua);
            coopsync::created::register_all(lua);
            coopsync::live::register_all(lua);
            coopsync::hooks::reset();
            coopsync::hooks::register_all(lua);
            coopsync::persist::reset();
            coopsync::persist::register_all(lua);
        }
    };
} // namespace

extern "C" __declspec(dllexport) RC::CppUserModBase* start_mod()
{
    return new CoopSyncNative();
}

extern "C" __declspec(dllexport) void uninstall_mod(RC::CppUserModBase* mod)
{
    delete mod;
}
