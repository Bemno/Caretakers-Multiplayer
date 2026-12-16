// Objects of the game for the Lua mod: handles that cannot go stale, and the
// setters it calls every frame done here, without the UE4SS Lua layer
// (docs/native-plan.md, step 2 and the first part of step 4).
//
//   CoopNativeHold(address) -> handle, or nil. The address is obj:GetAddress()
//                              of an object Lua has just found valid; the
//                              handle is a weak pointer: it never reaches a
//                              freed object.
//   CoopNativeAlive(handle) -> true while the object lives
//   CoopNativeObject(handle) -> the object (UE4SS' own UObject), or nil
//   CoopNativeDrop(handle)
//   CoopNativeFirst(class)  -> FindFirstOf(class), kept as a weak pointer: the
//                              object list is walked only when it is gone
//   CoopNativeFind(path)    -> the object at that path, nil, or false (see find)
//   CoopNativeSet(handle, setter, x, y, z, pitch, yaw, roll, teleport)
//       -> true when called; false when the setter cannot be used on this
//          object (Lua then calls it itself); nil when the object is gone.
//       setter: 1 K2_SetActorLocationAndRotation (an actor)
//               2 K2_SetRelativeLocationAndRotation (a scene component)
//               3 K2_SetWorldLocationAndRotation (a scene component)
//               4 K2_SetRelativeRotation (a scene component; x, y, z unused)
//
// The setters' parameters are found by name in the game's own function at the
// first use (offsets and sizes from UE4SS' reflection, the same it uses for
// every Lua call); a setter whose parameters are not what is expected (a
// vector of floats, a missing name) is never called from here. Everything
// runs on the thread Lua runs on, the game thread, inside the Lua call.
#pragma once

#include <cmath>
#include <array>
#include <cstdint>
#include <cstring>
#include <new>
#include <string>
#include <unordered_map>
#include <vector>

#include "ue4ss_abi.hpp"

namespace RC::Unreal::coopsync_access
{
    struct Fields
    {
        static FField* next(FField* f) { return f->GetNext(); }
    };
} // namespace RC::Unreal::coopsync_access

namespace coopsync::objects
{
    using namespace RC::Unreal;

    // UE4SS' FWeakObjectPtr is the engine's (index, serial number); the room is
    // kept larger in case a build of UE4SS adds to it.
    struct Weak
    {
        alignas(16) unsigned char room[64]{};
        bool set = false;

        void hold(const UObject* o)
        {
            new (room) FWeakObjectPtr(o);
            set = true;
        }
        UObject* get() const
        {
            return set ? reinterpret_cast<const FWeakObjectPtr*>(room)->Get() : nullptr;
        }
    };

    constexpr int SETTERS = 4;
    constexpr const wchar_t* SETTER_NAMES[SETTERS + 1] = {
        nullptr,
        L"K2_SetActorLocationAndRotation",
        L"K2_SetRelativeLocationAndRotation",
        L"K2_SetWorldLocationAndRotation",
        L"K2_SetRelativeRotation",
    };
    constexpr size_t PARMS_MAX = 1024;

    // Where the parameters are in one setter's parameter block.
    struct Layout
    {
        Weak fn;
        bool ok = false;
        int size = 0;
        int loc = -1, rot = -1, sweep = -1, teleport = -1;
    };

    struct State
    {
        std::vector<Weak> handles{Weak{}}; // 0 is no handle
        std::vector<int64_t> free;
        std::unordered_map<std::wstring, Weak> firsts;
        std::unordered_map<UClass*, std::array<Layout, SETTERS + 1>> layouts;
    };

    inline State& state()
    {
        static State s;
        return s;
    }

    inline UObject* resolve(int64_t h)
    {
        auto& s = state();
        if (h <= 0 || h >= static_cast<int64_t>(s.handles.size())) return nullptr;
        return s.handles[static_cast<size_t>(h)].get();
    }

    inline void read_layout(UFunction* fn, Layout& out)
    {
        out = Layout{};
        out.fn.hold(fn);
        out.size = fn->GetParmsSize();
        if (out.size <= 0 || out.size > static_cast<int>(PARMS_MAX)) return;
        int locSize = 0, rotSize = 0;
        for (FField* f = fn->GetChildProperties(); f; f = coopsync_access::Fields::next(f))
        {
            auto* p = static_cast<FProperty*>(f);
            const auto name = f->GetName();
            const int at = p->GetOffset_Internal(), size = p->GetElementSize();
            if (at < 0 || at + size > out.size) return;
            if (name == L"NewLocation") out.loc = at, locSize = size;
            else if (name == L"NewRotation") out.rot = at, rotSize = size;
            else if (name == L"bSweep" && size == 1) out.sweep = at;
            else if (name == L"bTeleport" && size == 1) out.teleport = at;
        }
        // Doubles (UE 5): a vector and a rotator are 24 bytes each.
        out.ok = out.rot >= 0 && rotSize == 24 && out.sweep >= 0 && out.teleport >= 0 && (out.loc < 0 || locSize == 24);
    }

    // The setter's layout for this object's class, read once per class.
    inline Layout* layout_for(UObject* o, int setter)
    {
        auto& s = state();
        UClass* cls = o->GetClassPrivate();
        if (!cls) return nullptr;
        auto& slot = s.layouts[cls][static_cast<size_t>(setter)];
        if (slot.fn.set && slot.fn.get()) return slot.ok ? &slot : nullptr;
        UFunction* fn = o->GetFunctionByNameInChain(SETTER_NAMES[setter]);
        if (!fn)
        {
            slot = Layout{};
            return nullptr;
        }
        read_layout(fn, slot);
        if (setter == 4) slot.ok = slot.ok && slot.loc < 0;
        else slot.ok = slot.ok && slot.loc >= 0;
        return slot.ok ? &slot : nullptr;
    }

    inline int hold(const RC::Lua& lua)
    {
        auto& s = state();
        const int64_t address = lua.is_integer() ? lua.get_integer() : 0;
        if (address < 0x10000)
        {
            lua.set_nil();
            return 1;
        }
        int64_t h;
        if (!s.free.empty())
        {
            h = s.free.back();
            s.free.pop_back();
        }
        else
        {
            h = static_cast<int64_t>(s.handles.size());
            s.handles.emplace_back();
        }
        s.handles[static_cast<size_t>(h)].hold(reinterpret_cast<const UObject*>(address));
        if (s.handles[static_cast<size_t>(h)].get() != reinterpret_cast<UObject*>(address))
        {
            // Not an object the game lists (anymore): no handle.
            s.handles[static_cast<size_t>(h)] = Weak{};
            s.free.push_back(h);
            lua.set_nil();
            return 1;
        }
        lua.set_integer(h);
        return 1;
    }

    inline int alive(const RC::Lua& lua)
    {
        const int64_t h = lua.is_integer() ? lua.get_integer() : 0;
        lua.set_bool(resolve(h) != nullptr);
        return 1;
    }

    inline int object(const RC::Lua& lua)
    {
        const int64_t h = lua.is_integer() ? lua.get_integer() : 0;
        UObject* o = resolve(h);
        if (o) RC::LuaType::auto_construct_object(lua, o);
        else lua.set_nil();
        return 1;
    }

    inline int drop(const RC::Lua& lua)
    {
        auto& s = state();
        const int64_t h = lua.is_integer() ? lua.get_integer() : 0;
        if (h > 0 && h < static_cast<int64_t>(s.handles.size()) && s.handles[static_cast<size_t>(h)].set)
        {
            s.handles[static_cast<size_t>(h)] = Weak{};
            s.free.push_back(h);
        }
        return 0;
    }

    inline int first(const RC::Lua& lua)
    {
        auto& s = state();
        if (!lua.is_string())
        {
            lua.set_nil();
            return 1;
        }
        const auto name8 = lua.get_string();
        const std::wstring name(name8.begin(), name8.end());
        auto& w = s.firsts[name];
        UObject* o = w.get();
        if (!o)
        {
            o = UObjectGlobals::FindFirstOf(name.c_str());
            w = Weak{};
            if (o) w.hold(o);
        }
        if (o) RC::LuaType::auto_construct_object(lua, o);
        else lua.set_nil();
        return 1;
    }

    // CoopNativeFind(path) -> the object; nil when there is none; false when
    // the DLL cannot say (UE4SS' object tables not in use, a path that is not
    // plain ASCII): the caller asks the game as before.
    // Through the engine's own hash tables as UE4SS reads them, one lookup per
    // part of the path: an object that is not there is answered as fast as
    // one that is. StaticFindObject from Lua walked every object of the game
    // for a path that was not there, 12-16 ms each (2026-12-14, 1100 of them
    // in a quarter of an hour).
    inline int find(const RC::Lua& lua)
    {
        if (!lua.is_string())
        {
            lua.set_bool(false);
            return 1;
        }
        const auto path8 = lua.get_string();
        std::wstring path;
        path.reserve(path8.size());
        for (const char c : path8)
        {
            if (static_cast<unsigned char>(c) >= 0x80 || c == 0)
            {
                lua.set_bool(false);
                return 1;
            }
            path.push_back(static_cast<wchar_t>(c));
        }
        try
        {
            if (path.empty() || !RC::UE4SSRuntime::IsFUObjectHashTablesAvailable())
            {
                lua.set_bool(false);
                return 1;
            }
            UObject* o = FUObjectHashTables::StaticFindObjectByPath(nullptr, path.c_str(), false, true);
            if (o) RC::LuaType::auto_construct_object(lua, o);
            else lua.set_nil();
        }
        catch (...)
        {
            lua.set_bool(false);
        }
        return 1;
    }

    inline void put3(unsigned char* at, double a, double b, double c)
    {
        const double v[3] = {a, b, c};
        std::memcpy(at, v, sizeof v);
    }

    inline int set(const RC::Lua& lua)
    {
        const int64_t h = lua.is_integer() ? lua.get_integer() : 0;
        const int64_t setter = lua.is_integer() ? lua.get_integer() : 0;
        // Six numbers, all of them finite, or nothing is set. A nil among
        // them stayed on the stack (only get_number takes a value off), every
        // value after it read as 0, and the object would have been put at the
        // world's origin; from Lua the same call raises an error. "false"
        // sends the caller to Lua's own setter, which does.
        double v[6]{};
        bool whole = true;
        for (double& x : v)
        {
            if (!lua.is_number())
            {
                whole = false;
                break;
            }
            x = lua.get_number();
            if (!std::isfinite(x)) whole = false;
        }
        if (!whole)
        {
            lua.set_bool(false);
            return 1;
        }
        const bool teleport = lua.get_bool();
        UObject* o = resolve(h);
        if (!o)
        {
            lua.set_nil();
            return 1;
        }
        if (setter < 1 || setter > SETTERS)
        {
            lua.set_bool(false);
            return 1;
        }
        Layout* l = layout_for(o, static_cast<int>(setter));
        UFunction* fn = l ? static_cast<UFunction*>(l->fn.get()) : nullptr;
        if (!fn)
        {
            lua.set_bool(false);
            return 1;
        }
        // On the stack: a hook of the game may call into Lua, and Lua here again.
        alignas(16) std::array<unsigned char, PARMS_MAX> p;
        std::memset(p.data(), 0, static_cast<size_t>(l->size));
        if (l->loc >= 0) put3(p.data() + l->loc, v[0], v[1], v[2]);
        // FRotator is Pitch, Yaw, Roll.
        put3(p.data() + l->rot, v[3], v[4], v[5]);
        p[static_cast<size_t>(l->sweep)] = 0;
        p[static_cast<size_t>(l->teleport)] = teleport ? 1 : 0;
        o->ProcessEvent(fn, p.data());
        lua.set_bool(true);
        return 1;
    }

    inline void reset()
    {
        auto& s = state();
        s.handles.assign(1, Weak{});
        s.free.clear();
        s.firsts.clear();
        s.layouts.clear();
    }

    inline void register_all(const RC::Lua& lua)
    {
        lua.register_function("CoopNativeHold", &hold);
        lua.register_function("CoopNativeAlive", &alive);
        lua.register_function("CoopNativeObject", &object);
        lua.register_function("CoopNativeDrop", &drop);
        lua.register_function("CoopNativeFirst", &first);
        lua.register_function("CoopNativeSet", &set);
        lua.register_function("CoopNativeFind", &find);
    }
} // namespace coopsync::objects
