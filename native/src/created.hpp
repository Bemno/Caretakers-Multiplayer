// Objects of one class as the game makes them, without walking the object
// list (docs/native-plan.md). The Lua mod looked for the muzzle flash a shot
// spawns by going over every Niagara component in the world: 60 to 110 ms in
// one frame (host alone, 2026-12-14). Here the engine tells the DLL of each
// new object (UE4SS' FUObjectArray::AddUObjectCreateListener puts the
// listener into the game's own list), and the DLL keeps the last ones of the
// watched class; Lua asks for those made since a point it noted.
//
//   CoopNativeWatchNew(classAddress) -> the current mark, or nil
//       classAddress: GetAddress() of the class object (e.g. the Niagara
//       component's UClass). Watching another class starts the list anew.
//   CoopNativeNewSince(mark, max) -> new mark, then up to max objects (newest
//       first) of the watched class made after the mark that still live.
//
// The engine may make objects on other threads (loading): the listener only
// compares the new object's class with the watched one and, for a match,
// notes address and index under a lock. Nothing of the object is used there.
// The objects are handed to Lua on the game thread, and only when the slot at
// the noted index still holds that address, is not being destroyed, and the
// object is still of the watched class.
#pragma once

#include <atomic>
#include <cstddef>
#include <cstdint>
#include <mutex>

#include "ue4ss_abi.hpp"

namespace coopsync::created
{
    using namespace RC::Unreal;

    constexpr size_t KEEP = 256;   // the last ones noted; a shot asks for a frame's worth
    // 1 + 12 values: a C function may count on 20 free Lua stack slots
    // (LUA_MINSTACK), and pushing an object takes a few more for a moment.
    constexpr int64_t MAX_OUT = 12;

    struct Entry
    {
        const UObjectBase* obj = nullptr;
        int32_t index = -1;
        uint64_t mark = 0;
    };

    struct State
    {
        std::mutex mu;
        Entry ring[KEEP]{};
        uint64_t mark = 0;
        std::atomic<UClass*> watched{nullptr};
        std::atomic<ptrdiff_t> classAt{-1};   // offset of ClassPrivate in an object
        std::atomic<bool> listening{false};
        std::atomic<bool> shutDown{false};
    };

    inline State& state()
    {
        static State s;
        return s;
    }

    inline UClass* class_of(const UObjectBase* o, ptrdiff_t at)
    {
        return *reinterpret_cast<UClass* const*>(reinterpret_cast<const unsigned char*>(o) + at);
    }

    class Listener final : public FUObjectCreateListener
    {
      public:
        void NotifyUObjectCreated(const UObjectBase* object, int32_t index) override
        {
            auto& s = state();
            UClass* w = s.watched.load(std::memory_order_acquire);
            const ptrdiff_t at = s.classAt.load(std::memory_order_acquire);
            if (!w || at < 0 || !object) return;
            if (class_of(object, at) != w) return;
            std::lock_guard lock{s.mu};
            ++s.mark;
            s.ring[s.mark % KEEP] = Entry{object, index, s.mark};
        }
        // The engine ends with a fatal error when a listener is still in its
        // list after this call (the game crashed on quitting, 2026-12-14).
        void OnUObjectArrayShutdown() override
        {
            auto& s = state();
            s.shutDown = true;
            if (s.listening.exchange(false)) FUObjectArray::RemoveUObjectCreateListener(this);
        }
    };

    inline Listener& listener()
    {
        static Listener l;
        return l;
    }

    inline void stop()
    {
        auto& s = state();
        if (s.listening.exchange(false)) FUObjectArray::RemoveUObjectCreateListener(&listener());
    }

    inline int watch(const RC::Lua& lua)
    {
        auto& s = state();
        const int64_t addr = lua.is_integer() ? lua.get_integer() : 0;
        if (addr < 0x10000 || s.shutDown)
        {
            lua.set_nil();
            return 1;
        }
        auto* cls = reinterpret_cast<UClass*>(addr);
        // The offset of ClassPrivate, from the class object itself (a UObject too).
        auto* asObject = reinterpret_cast<UObjectBase*>(cls);
        const ptrdiff_t at = reinterpret_cast<unsigned char*>(&asObject->GetClassPrivate()) - reinterpret_cast<unsigned char*>(asObject);
        {
            std::lock_guard lock{s.mu};
            if (s.watched.load() != cls)
            {
                for (auto& e : s.ring) e = Entry{};
                s.classAt = at;
                s.watched = cls;
            }
        }
        if (!s.listening.exchange(true))
        {
            try
            {
                FUObjectArray::AddUObjectCreateListener(&listener());
            }
            catch (...)
            {
                // Already in the list (a DLL started twice): it is ours.
            }
        }
        std::lock_guard lock{s.mu};
        lua.set_integer(static_cast<int64_t>(s.mark));
        return 1;
    }

    inline int since(const RC::Lua& lua)
    {
        auto& s = state();
        const int64_t from = lua.is_integer() ? lua.get_integer() : 0;
        int64_t max = lua.is_integer() ? lua.get_integer() : MAX_OUT;
        if (max < 0) max = 0;
        if (max > MAX_OUT) max = MAX_OUT;
        Entry got[MAX_OUT];
        int n = 0;
        uint64_t mark;
        UClass* w;
        ptrdiff_t at;
        {
            std::lock_guard lock{s.mu};
            mark = s.mark;
            w = s.watched;
            at = s.classAt;
            const uint64_t oldest = mark >= KEEP ? mark - KEEP + 1 : 1;
            const uint64_t after = from < 0 ? 1 : static_cast<uint64_t>(from) + 1;
            const uint64_t first = after > oldest ? after : oldest;
            for (uint64_t m = mark; m >= first && m > 0 && n < max; --m)
            {
                const Entry& e = s.ring[m % KEEP];
                if (e.mark == m) got[n++] = e;
            }
        }
        lua.set_integer(static_cast<int64_t>(mark));
        int pushed = 0;
        for (int i = 0; i < n; ++i)
        {
            FUObjectItem* item = FUObjectArray::IndexToObject(got[i].index);
            if (!item) continue;
            UObject* o = item->GetUObject();
            if (reinterpret_cast<const UObjectBase*>(o) != got[i].obj) continue;
            if (item->IsUnreachable() || item->IsPendingKill()) continue;
            if (!w || at < 0 || class_of(got[i].obj, at) != w) continue;
            RC::LuaType::auto_construct_object(lua, o);
            ++pushed;
        }
        return 1 + pushed;
    }

    inline void register_all(const RC::Lua& lua)
    {
        lua.register_function("CoopNativeWatchNew", &watch);
        lua.register_function("CoopNativeNewSince", &since);
    }
} // namespace coopsync::created
