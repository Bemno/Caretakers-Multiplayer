// One native function of the game held for single objects, with the game's
// own gate, and a float kept from outliving the actor it stands for
// (growth.lua).
//
//   CoopNativeGate(function address, object, holder, "Field") -> true; nil, why
//       While the function runs for the object, the bool Field of the holder
//       reads true: set before the call, put back after it. For a function
//       that looks at that bool itself and does nothing when it is set (read
//       in the game's program for each use), and that calls no other held
//       function. Field: a bool in a byte of its own. The same object and
//       function again: taken anew.
//   CoopNativeWard(ward, object, "Field") -> true; nil, why
//       When the actor `ward` is destroyed (not unloaded), the float Field of
//       the object is set to 0 if it is above, inside the call that destroys
//       it. The same ward again: taken anew.
//   CoopNativeGateClear()
//       No call is held and no actor warded any more (the caller gives all of
//       them again: a world has a handful).
//   CoopNativeGateTold() -> held, unpaired, object [, object ...]
//       held: calls held since the DLL was loaded. unpaired: calls whose end
//       was not heard; after the first nothing is held any more and
//       CoopNativeGate refuses, so the caller can stop relying on it.
//       objects: those whose float was set to 0 since the last call (at most
//       6 a call).
//
// Why: a human in a Lazarus pod grows in one game only (each game would eat
// its own food out of the shared rack and make a human of its own), and the
// other games show that game's state. Their pod's FeedHuman, called from the
// pod's blueprint every frame, must do nothing. It returns at once when its
// rack is paused (read in the game's program, 2026-12-19: FeedHuman tests
// bPaused of the attach parent first), but a rack shown as paused is not what
// the growing game shows. So the rack is paused only for the length of that
// one call. The preview (Simulate) calls FeedHuman in the game's own C++,
// past this, as it should: it must show the same forecast everywhere.
// Hooked here, not in Lua: three pods in powered racks are 225 calls a second.
//
// The ward: Simulate steps its copy of the growth until the pod's GrowTimer
// is at 0, and FeedHuman leaves GrowTimer alone when the pod has no seed. In
// a game of its own a growing pod always has its seed. A pod that shows
// another game's growth has the timer above 0 for as long as that lasts; its
// seed destroyed in that time (the other game's human is finished, the word
// of the seed comes before the word of the pod) and one change of the rack's
// contents would run Simulate for ever: the game hangs. So the timer falls
// with the seed, in the same call.
//
// The callbacks run inside the game's calls on the thread that makes them
// (the game thread, for a blueprint's tick and for an actor's end): one load
// when nothing is asked for.
#pragma once

#include <atomic>
#include <cstdint>
#include <cstring>
#include <deque>
#include <memory>
#include <mutex>
#include <string>
#include <unordered_map>
#include <vector>

#include "fields.hpp"
#include "objects.hpp"
#include "ue4ss_abi.hpp"

namespace coopsync::gate
{
    using namespace RC::Unreal;
    using coopsync::objects::Weak;

    constexpr size_t ENTRIES = 64; // held objects and wards, each
    constexpr size_t TOLD = 64;    // zeroed objects kept until Lua asks

    struct Entry
    {
        UFunction* fn = nullptr;
        UObject* objAt = nullptr;
        Weak obj;
        UObject* holderAt = nullptr;
        Weak holder;
        int at = 0;
    };

    struct Ward
    {
        const void* wardAt = nullptr;
        UObject* objAt = nullptr;
        Weak obj;
        int at = 0;
    };

    // The hooks on one function, in until the DLL goes.
    struct FnHook
    {
        Weak fn;
        int32_t pre = 0, post = 0;
    };

    // The call held on this thread: what to put back.
    struct Open
    {
        bool on = false;
        UFunction* fn = nullptr;
        UObject* obj = nullptr;
        UObject* holderAt = nullptr;
        Weak holder;
        int at = 0;
        unsigned char was = 0;
    };

    struct State
    {
        std::atomic<int> gates{0}, wards{0};
        std::atomic<bool> broken{false};
        std::atomic<uint64_t> held{0}, unpaired{0};
        std::mutex mu;
        std::vector<Entry> entries;
        std::vector<Ward> warded;
        std::deque<Weak> told;
        std::unordered_map<UFunction*, std::unique_ptr<FnHook>> hooks;
        uint64_t endId = 0;
        bool endOn = false;
    };

    inline State& state()
    {
        static State s;
        return s;
    }

    inline Open& open_call()
    {
        thread_local Open o;
        return o;
    }

    inline void put_back(Open& o)
    {
        if (!o.on) return;
        o.on = false;
        if (o.holder.get() == o.holderAt) reinterpret_cast<unsigned char*>(o.holderAt)[o.at] = o.was;
    }

    inline void before(State& s, UFunction* fn, UObject* o)
    {
        Open& open = open_call();
        if (open.on)
        {
            // The end of the last held call never came: nothing is held from
            // here on, or the bool would stay set between the calls.
            put_back(open);
            s.unpaired.fetch_add(1);
            s.broken = true;
        }
        if (!o || s.gates.load(std::memory_order_relaxed) == 0 || s.broken.load(std::memory_order_relaxed)) return;
        std::lock_guard lock{s.mu};
        for (const Entry& e : s.entries)
        {
            if (e.objAt != o || e.fn != fn) continue;
            if (e.obj.get() != o || e.holder.get() != e.holderAt) return;
            auto* at = reinterpret_cast<unsigned char*>(e.holderAt) + e.at;
            open.on = true;
            open.fn = fn;
            open.obj = o;
            open.holderAt = e.holderAt;
            open.holder = e.holder;
            open.at = e.at;
            open.was = *at;
            *at = 1;
            return;
        }
    }

    inline void after(State& s, UFunction* fn, UObject* o)
    {
        Open& open = open_call();
        if (!open.on || open.obj != o || open.fn != fn) return;
        put_back(open);
        s.held.fetch_add(1, std::memory_order_relaxed);
    }

    // An actor ends play. reason: the engine's EEndPlayReason, 0 = Destroyed.
    inline void ended(State& s, const void* actor, int reason)
    {
        if (s.wards.load(std::memory_order_relaxed) == 0 || reason != 0) return;
        std::lock_guard lock{s.mu};
        for (auto it = s.warded.begin(); it != s.warded.end(); ++it)
        {
            if (it->wardAt != actor) continue;
            if (it->obj.get() == it->objAt)
            {
                auto* at = reinterpret_cast<unsigned char*>(it->objAt) + it->at;
                float value;
                std::memcpy(&value, at, sizeof value);
                if (value > 0.0f)
                {
                    value = 0.0f;
                    std::memcpy(at, &value, sizeof value);
                    if (s.told.size() >= TOLD) s.told.pop_front();
                    s.told.push_back(it->obj);
                }
            }
            s.warded.erase(it);
            s.wards = static_cast<int>(s.warded.size());
            return;
        }
    }

    inline UObject* object_at(int64_t address)
    {
        if (address < 0x10000) return nullptr;
        Weak weak;
        weak.hold(reinterpret_cast<const UObject*>(address));
        UObject* o = weak.get();
        return o == reinterpret_cast<UObject*>(address) ? o : nullptr;
    }

    inline int refuse(const RC::Lua& lua, const char* why)
    {
        lua.set_nil();
        lua.set_string(why, std::strlen(why));
        return 2;
    }

    // The field's place in the object, when it has exactly `size` bytes.
    inline bool field_of(UObject* o, const std::string& name, int size, int& at)
    {
        int has = 0;
        return coopsync::fields::find_field(static_cast<UObjectBase*>(o)->GetClassPrivate(), std::wstring(name.begin(), name.end()), at, has) && has == size;
    }

    inline bool hook(State& s, UFunction* fn)
    {
        if (s.hooks.contains(fn)) return true;
        auto h = std::make_unique<FnHook>();
        h->fn.hold(reinterpret_cast<UObject*>(fn));
        try
        {
            h->pre = fn->RegisterPreHook([fn](UnrealScriptFunctionCallableContext& c, void*) { before(state(), fn, c.Context); }, nullptr);
            h->post = fn->RegisterPostHook([fn](UnrealScriptFunctionCallableContext& c, void*) { after(state(), fn, c.Context); }, nullptr);
        }
        catch (...)
        {
            if (h->pre != 0)
            {
                try { fn->UnregisterHook(h->pre); }
                catch (...) {}
            }
            return false;
        }
        s.hooks.emplace(fn, std::move(h));
        return true;
    }

    inline int gate(const RC::Lua& lua)
    {
        auto& s = state();
        const int64_t fnAt = lua.is_integer() ? lua.get_integer() : 0;
        const int64_t objAt = lua.is_integer() ? lua.get_integer() : 0;
        const int64_t holderAt = lua.is_integer() ? lua.get_integer() : 0;
        const std::string name = lua.is_string() ? std::string(lua.get_string()) : std::string();
        if (s.broken) return refuse(lua, "the end of a held call was not heard");
        auto* fn = reinterpret_cast<UFunction*>(object_at(fnAt));
        UObject* obj = object_at(objAt);
        UObject* holder = object_at(holderAt);
        if (!fn || !obj || !holder) return refuse(lua, "no object");
        Entry e;
        if (!field_of(holder, name, 1, e.at)) return refuse(lua, "no such bool");
        e.fn = fn;
        e.objAt = obj;
        e.obj.hold(obj);
        e.holderAt = holder;
        e.holder.hold(holder);
        std::lock_guard lock{s.mu};
        if (!hook(s, fn)) return refuse(lua, "the function cannot be hooked");
        size_t i = 0;
        while (i < s.entries.size() && !(s.entries[i].objAt == obj && s.entries[i].fn == fn)) ++i;
        if (i == s.entries.size())
        {
            if (i >= ENTRIES) return refuse(lua, "no room");
            s.entries.push_back(e);
        }
        else s.entries[i] = e;
        s.gates = static_cast<int>(s.entries.size());
        lua.set_bool(true);
        return 1;
    }

    inline int ward(const RC::Lua& lua)
    {
        auto& s = state();
        const int64_t wardAt = lua.is_integer() ? lua.get_integer() : 0;
        const int64_t objAt = lua.is_integer() ? lua.get_integer() : 0;
        const std::string name = lua.is_string() ? std::string(lua.get_string()) : std::string();
        UObject* actor = object_at(wardAt);
        UObject* obj = object_at(objAt);
        if (!actor || !obj) return refuse(lua, "no object");
        Ward w;
        if (!field_of(obj, name, static_cast<int>(sizeof(float)), w.at)) return refuse(lua, "no such float");
        w.wardAt = actor;
        w.objAt = obj;
        w.obj.hold(obj);
        std::lock_guard lock{s.mu};
        if (!s.endOn)
        {
            try
            {
                if (!RC::UE4SSRuntime::IsProcessEventAvailable()) return refuse(lua, "no hooks");
                s.endId = Hook::RegisterEndPlayPreCallback(
                    [](Hook::TCallbackIterationData<void>&, AActor* a, EEndPlayReason reason) { ended(state(), a, static_cast<int>(reason) & 0xFF); },
                    Hook::FCallbackOptions{});
                s.endOn = true;
            }
            catch (...)
            {
                return refuse(lua, "no hooks");
            }
        }
        size_t i = 0;
        while (i < s.warded.size() && s.warded[i].wardAt != actor) ++i;
        if (i == s.warded.size())
        {
            if (i >= ENTRIES) return refuse(lua, "no room");
            s.warded.push_back(w);
        }
        else s.warded[i] = w;
        s.wards = static_cast<int>(s.warded.size());
        lua.set_bool(true);
        return 1;
    }

    inline int clear(const RC::Lua&)
    {
        auto& s = state();
        std::lock_guard lock{s.mu};
        s.entries.clear();
        s.warded.clear();
        s.gates = 0;
        s.wards = 0;
        return 0;
    }

    inline int told(const RC::Lua& lua)
    {
        auto& s = state();
        UObject* objs[6];
        int n = 0;
        {
            std::lock_guard lock{s.mu};
            while (!s.told.empty() && n < 6)
            {
                if (UObject* o = s.told.front().get()) objs[n++] = o;
                s.told.pop_front();
            }
        }
        lua.set_integer(static_cast<int64_t>(s.held.load()));
        lua.set_integer(static_cast<int64_t>(s.unpaired.load()));
        for (int i = 0; i < n; ++i) RC::LuaType::auto_construct_object(lua, objs[i]);
        return 2 + n;
    }

    // Before the DLL goes: the game would call into freed code.
    inline void stop()
    {
        auto& s = state();
        std::lock_guard lock{s.mu};
        for (auto& [fn, h] : s.hooks)
        {
            if (h->fn.get() != reinterpret_cast<UObject*>(fn)) continue;
            try { fn->UnregisterHook(h->pre); }
            catch (...) {}
            try { fn->UnregisterHook(h->post); }
            catch (...) {}
        }
        s.hooks.clear();
        if (s.endOn)
        {
            try { Hook::UnregisterCallback(s.endId); }
            catch (...) {}
            s.endOn = false;
        }
        s.entries.clear();
        s.warded.clear();
        s.gates = 0;
        s.wards = 0;
    }

    // A new start of the Lua mod: what it asked for was for the one before.
    inline void reset()
    {
        auto& s = state();
        std::lock_guard lock{s.mu};
        s.entries.clear();
        s.warded.clear();
        s.told.clear();
        s.gates = 0;
        s.wards = 0;
        s.broken = false;
        s.unpaired = 0;
    }

    inline void register_all(const RC::Lua& lua)
    {
        lua.register_function("CoopNativeGate", &gate);
        lua.register_function("CoopNativeWard", &ward);
        lua.register_function("CoopNativeGateClear", &clear);
        lua.register_function("CoopNativeGateTold", &told);
    }
} // namespace coopsync::gate
