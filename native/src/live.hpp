// The live objects of the classes the Lua mod polls, kept by the engine's own
// create and delete listeners (docs/native-plan.md, step 2).
//
// The polls asked FindObjects for a whole class every few seconds (modules,
// inventories, fabricators, cables, loose pieces, NPCs): UE4SS walks only that
// class's objects, but every one of them became a new Lua object each time,
// hundreds per poll. Here the DLL hears of each object made and each one
// destroyed and keeps, per watched class, the changes in order; Lua keeps its
// own list and applies only those (live.lua). An unchanged class costs one
// call that finds nothing.
//
//   CoopNativeTrack(className, comparisonIndex, anchorClassAddress)
//       -> slot, mark; or nil. Watches the class and its subclasses (by the
//          FName comparison index of its name, as FindObjects matches names)
//          from now on, and takes in the ones that already exist (UE4SS'
//          FindObjects, once). The anchor is any class object (offsets are
//          read from it on this thread). Class default objects and archetypes
//          are never kept.
//   CoopNativeEvents(slot, mark) -> new mark, lost, then up to EVENTS pairs
//       (kind, value), oldest first: kind 1 = made, value the object (left
//       out once it is no longer alive); kind 2 = gone, value its address.
//       lost: more changed than the DLL keeps; Lua starts that class anew.
//       Asked again until no pair comes.
//
// Threads: the engine makes objects on the loading threads too, and may
// destroy them off the game thread. The listeners read only the new object's
// class chain (pointer and name index reads, at offsets taken on the game
// thread) and, for a delete, look the address up; everything else is under one
// lock. The deleted object itself is never read: its class may be gone
// already.
//
// How many classes: the mod's modules ask for some 40 class names between
// them (35 in a guest's game right after joining, 2026-12-20), and a slot is
// never given back. With 32 slots the last ones asked got none: at a guest
// the builders of the level's cables (levelmade.lua), the switches and the
// loose pieces, which were then walked with FindObjects at every ask. So
// there are 256, a bit set of four words in each change kept, and the class
// names are found by a hash table, so an object made costs one lookup per
// class in its chain however many are watched.
#pragma once

#include <atomic>
#include <bitset>
#include <cstddef>
#include <cstdint>
#include <mutex>
#include <string>
#include <unordered_map>
#include <vector>

#include "ue4ss_abi.hpp"

namespace coopsync::live
{
    using namespace RC::Unreal;

    constexpr int SLOTS = 256;
    constexpr uint32_t CELLS = 1024;   // the names' hash table: a power of two, at most a quarter full
    using Mask = std::bitset<SLOTS>;
    constexpr size_t RING = 16384;     // changes kept across all watched classes
    // Pairs per call: 2 + 12 values. A C function may count on 20 free
    // stack slots (LUA_MINSTACK), and pushing an object takes a few more for
    // a moment.
    constexpr int EVENTS = 6;
    constexpr int DEPTH = 32;          // class chain walked at most
    constexpr uint32_t BANNED = 0x10 | 0x20;   // RF_ClassDefaultObject | RF_ArchetypeObject

    struct Event
    {
        const UObjectBase* obj = nullptr;
        int32_t index = -1;
        Mask slots;
        uint64_t mark = 0;
        bool gone = false;
    };

    struct Offsets
    {
        ptrdiff_t cls = -1, name = -1, super = -1, flags = -1;
    };

    struct State
    {
        std::mutex mu;
        // name index << 32 | slot + 1, 0 = free; written once under mu, read
        // by the listeners on any thread. A name is never taken out.
        std::atomic<uint64_t> cells[CELLS]{};
        std::atomic<int> count{0};
        std::atomic<bool> ready{false};
        Offsets at;                                    // written once before ready
        std::unordered_map<const UObjectBase*, Mask> live;
        std::atomic<size_t> liveCount{0};
        std::vector<Event> ring = std::vector<Event>(RING);
        uint64_t mark = 0;
        std::atomic<bool> createIn{false}, deleteIn{false};   // in the engine's lists
        std::atomic<bool> shutDown{false};
    };

    inline State& state()
    {
        static State s;
        return s;
    }

    template <typename T>
    inline T read(const void* base, ptrdiff_t at)
    {
        return *reinterpret_cast<const T*>(reinterpret_cast<const unsigned char*>(base) + at);
    }

    inline uint32_t cell_of(uint32_t name) { return (name * 0x9E3779B1u) >> 22; }   // 10 bits: CELLS

    // The slot watching this name, or -1.
    inline int slot_of(const State& s, uint32_t name)
    {
        for (uint32_t i = cell_of(name);; i = (i + 1) & (CELLS - 1))
        {
            const uint64_t c = s.cells[i].load(std::memory_order_acquire);
            if (c == 0) return -1;
            if (static_cast<uint32_t>(c >> 32) == name) return static_cast<int>(c & 0xFFFFFFFFu) - 1;
        }
    }

    // The watched slots the object's class or one of its supers is named for.
    inline Mask slots_of(const UObjectBase* o)
    {
        auto& s = state();
        Mask mask;
        if (s.count.load(std::memory_order_acquire) == 0) return mask;
        const Offsets& at = s.at;
        if (read<uint32_t>(o, at.flags) & BANNED) return mask;
        const void* c = read<const void*>(o, at.cls);
        for (int depth = 0; c && depth < DEPTH; ++depth)
        {
            const int slot = slot_of(s, read<uint32_t>(c, at.name));
            if (slot >= 0) mask.set(static_cast<size_t>(slot));
            c = read<const void*>(c, at.super);
        }
        return mask;
    }

    inline void push(State& s, const UObjectBase* o, int32_t index, const Mask& slots, bool gone)
    {
        ++s.mark;
        s.ring[s.mark % RING] = Event{o, index, slots, s.mark, gone};
    }

    class Created final : public FUObjectCreateListener
    {
      public:
        void NotifyUObjectCreated(const UObjectBase* object, int32_t index) override
        {
            auto& s = state();
            if (!object || !s.ready.load(std::memory_order_acquire)) return;
            const Mask m = slots_of(object);
            if (m.none()) return;
            std::lock_guard lock{s.mu};
            s.live[object] = m;
            s.liveCount = s.live.size();
            push(s, object, index, m, false);
        }
        // The engine ends with a fatal error when a listener is still in its
        // list after this call (UObjectArray.cpp, ShutdownUObjectArray; the
        // game crashed on quitting, 2026-12-14): each takes itself out here.
        void OnUObjectArrayShutdown() override
        {
            auto& s = state();
            s.shutDown = true;
            if (s.createIn.exchange(false)) FUObjectArray::RemoveUObjectCreateListener(this);
        }
        // In the engine's newer listeners; never called by older ones.
        virtual size_t GetAllocatedSize() const { return 0; }
    };

    class Deleted final : public FUObjectDeleteListener
    {
      public:
        void NotifyUObjectDeleted(const UObjectBase* object, int32_t index) override
        {
            auto& s = state();
            if (s.liveCount.load(std::memory_order_relaxed) == 0) return;
            std::lock_guard lock{s.mu};
            auto it = s.live.find(object);
            if (it == s.live.end()) return;
            const Mask m = it->second;
            s.live.erase(it);
            s.liveCount = s.live.size();
            push(s, object, index, m, true);
        }
        void OnUObjectArrayShutdown() override
        {
            auto& s = state();
            s.shutDown = true;
            if (s.deleteIn.exchange(false)) FUObjectArray::RemoveUObjectDeleteListener(this);
        }
        virtual size_t GetAllocatedSize() const { return 0; }
    };

    inline Created& created()
    {
        static Created l;
        return l;
    }
    inline Deleted& deleted()
    {
        static Deleted l;
        return l;
    }

    inline void stop()
    {
        auto& s = state();
        if (s.createIn.exchange(false)) FUObjectArray::RemoveUObjectCreateListener(&created());
        if (s.deleteIn.exchange(false)) FUObjectArray::RemoveUObjectDeleteListener(&deleted());
    }

    inline ptrdiff_t offset(const void* base, const void* field)
    {
        return reinterpret_cast<const unsigned char*>(field) - reinterpret_cast<const unsigned char*>(base);
    }

    // Watches a class from now on (see CoopNativeTrack). False: refused.
    inline bool start(const std::wstring& name, int64_t index, int64_t anchor, int& slot, uint64_t& mark)
    {
        auto& s = state();
        if (index <= 0 || index > 0xFFFFFFFFll || anchor < 0x10000 || s.shutDown) return false;
        if (!s.ready)
        {
            // Offsets from the anchor class (a UStruct and a UObject): the
            // generated getters return references into the object.
            auto* c = reinterpret_cast<UStruct*>(anchor);
            Offsets at;
            at.cls = offset(c, &static_cast<UObjectBase*>(c)->GetClassPrivate());
            at.name = offset(c, &static_cast<UObjectBase*>(c)->GetNamePrivate());
            at.flags = offset(c, &static_cast<UObjectBase*>(c)->GetObjectFlags());
            at.super = offset(c, &c->GetSuperStruct());
            s.at = at;
            s.ready.store(true, std::memory_order_release);
        }
        slot = -1;
        {
            std::lock_guard lock{s.mu};
            const int n = s.count;
            const auto wanted = static_cast<uint32_t>(index);
            slot = slot_of(s, wanted);
            if (slot < 0)
            {
                if (n >= SLOTS) return false;
                slot = n;
                uint32_t i = cell_of(wanted);
                while (s.cells[i].load(std::memory_order_relaxed) != 0) i = (i + 1) & (CELLS - 1);
                s.cells[i].store(static_cast<uint64_t>(wanted) << 32 | static_cast<uint32_t>(n + 1), std::memory_order_release);
                s.count.store(n + 1, std::memory_order_release);
            }
            mark = s.mark;
        }
        // Already in a list (a DLL started twice) throws: it is ours then.
        if (!s.createIn.exchange(true))
        {
            try { FUObjectArray::AddUObjectCreateListener(&created()); }
            catch (...) {}
        }
        if (!s.deleteIn.exchange(true))
        {
            try { FUObjectArray::AddUObjectDeleteListener(&deleted()); }
            catch (...) {}
        }
        // The ones that exist already, so that their end is heard as well.
        std::vector<UObject*> found;
        UObjectGlobals::FindObjects(0, name.c_str(), L"", found, 0, static_cast<int32_t>(BANNED), false);
        {
            std::lock_guard lock{s.mu};
            for (UObject* o : found)
            {
                const auto* b = static_cast<const UObjectBase*>(o);
                s.live[b].set(static_cast<size_t>(slot));
            }
            s.liveCount = s.live.size();
        }
        return true;
    }

    inline int track(const RC::Lua& lua)
    {
        const bool named = lua.is_string();
        const auto name8 = named ? lua.get_string() : std::string_view{};
        const int64_t index = named && lua.is_integer() ? lua.get_integer() : 0;
        const int64_t anchor = named && lua.is_integer() ? lua.get_integer() : 0;
        int slot;
        uint64_t mark;
        if (!start(std::wstring(name8.begin(), name8.end()), index, anchor, slot, mark))
        {
            lua.set_nil();
            return 1;
        }
        lua.set_integer(slot);
        lua.set_integer(static_cast<int64_t>(mark));
        return 2;
    }

    inline bool alive(const Event& e, int slot)
    {
        FUObjectItem* item = FUObjectArray::IndexToObject(e.index);
        if (!item) return false;
        UObject* o = item->GetUObject();
        if (static_cast<const UObjectBase*>(o) != e.obj) return false;
        if (item->IsUnreachable() || item->IsPendingKill()) return false;
        return slots_of(e.obj).test(static_cast<size_t>(slot));
    }

    inline int events(const RC::Lua& lua)
    {
        auto& s = state();
        const int64_t slot = lua.is_integer() ? lua.get_integer() : -1;
        const int64_t from = lua.is_integer() ? lua.get_integer() : 0;
        if (slot < 0 || slot >= SLOTS || from < 0)
        {
            lua.set_nil();
            return 1;
        }
        const auto bit = static_cast<size_t>(slot);
        Event got[EVENTS];
        int n = 0;
        uint64_t upTo;
        bool lost;
        {
            std::lock_guard lock{s.mu};
            const uint64_t oldest = s.mark >= RING ? s.mark - RING + 1 : 1;
            lost = static_cast<uint64_t>(from) + 1 < oldest;
            upTo = static_cast<uint64_t>(from);
            if (!lost)
            {
                for (uint64_t m = static_cast<uint64_t>(from) + 1; m <= s.mark; ++m)
                {
                    const Event& e = s.ring[m % RING];
                    upTo = m;
                    if (e.mark == m && e.slots.test(bit)) got[n++] = e;
                    if (n == EVENTS) break;
                }
            }
            if (lost) upTo = s.mark;
        }
        lua.set_integer(static_cast<int64_t>(upTo));
        lua.set_bool(lost);
        int pushed = 2;
        for (int i = 0; i < n; ++i)
        {
            if (got[i].gone)
            {
                lua.set_integer(2);
                lua.set_integer(reinterpret_cast<int64_t>(got[i].obj));
            }
            else if (alive(got[i], static_cast<int>(slot)))
            {
                lua.set_integer(1);
                RC::LuaType::auto_construct_object(lua, const_cast<UObject*>(static_cast<const UObject*>(got[i].obj)));
            }
            else
            {
                continue;
            }
            pushed += 2;
        }
        return pushed;
    }

    inline void register_all(const RC::Lua& lua)
    {
        lua.register_function("CoopNativeTrack", &track);
        lua.register_function("CoopNativeEvents", &events);
    }
} // namespace coopsync::live
