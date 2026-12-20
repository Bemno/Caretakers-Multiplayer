// Which objects of a class are new, and which changed in the fields that
// matter, compared in memory: for the cables (power.lua), whose plugs, length
// and directions the game sets in its own C++ where no hook hears of it.
//
//   CoopNativeFieldsWatch(className, comparisonIndex, classAddress, fields)
//       -> watch, how many objects there are; nil when a field is not found.
//       className, comparisonIndex as for CoopNativeTrack (live.hpp);
//       classAddress: the class object that has the fields; fields: names with
//       ";" between them, "Part>Field" for a field of the object a pointer
//       field holds (a cable's component). The objects there are now are kept
//       as they are, not told. Called again for the same class and fields:
//       anew.
//   CoopNativeFieldsChanged(watch) -> up to PAIRS pairs (kind, object):
//       kind 1 = made since, 2 = changed since it was last told. Asked again
//       until none comes; the next call after that compares anew.
//
// Why: the mod looked at every cable from Lua once a second, about 20 reads
// each for some 200 cables, 22 ms a second, and a cable plugged and the world
// saved within that second was taken for one the save had brought (two copies
// on one PC, 2026-12-19). Compared here a cable takes well under a
// microsecond, so all of them are looked at every tick.
//
// Fields are compared byte by byte (numbers, flags, pointers: no strings or
// arrays). Objects made and gone come from live.hpp's list; one the engine is
// still loading is told when it is done. Everything runs inside the Lua call
// on the game thread; an object is read only while its weak pointer answers.
#pragma once

#include <cstdint>
#include <cstring>
#include <string>
#include <unordered_map>
#include <vector>

#include "live.hpp"
#include "objects.hpp"
#include "ue4ss_abi.hpp"

namespace coopsync::fields
{
    using namespace RC::Unreal;
    using coopsync::objects::Weak;

    constexpr int PAIRS = 6;        // 12 values: see live.hpp, EVENTS
    constexpr int FIELD_MAX = 64;   // bytes of one field
    constexpr size_t WATCHES = 32;  // the mod has 7 (cables 3, modules, builders, racks, pods; 2026-12-20)

    struct Field
    {
        int at = -1, size = 0;
        std::wstring part;          // the field's name in the object at points to
        const void* partClass = nullptr;
        int partAt = -1, partSize = 0;
    };

    struct Seen
    {
        Weak obj;
        std::vector<unsigned char> was;
        bool told = true;           // false: made, not told yet
    };

    struct Watch
    {
        std::wstring name;
        std::string text;           // the fields as asked for
        int slot = -1;
        uint64_t mark = 0;
        std::vector<Field> fields;
        std::unordered_map<const void*, Seen> seen;
        std::vector<std::pair<int, const void*>> out; // found by the last comparison, not handed out yet
        bool handing = false;
    };

    inline std::vector<Watch>& watches()
    {
        static std::vector<Watch> w;
        return w;
    }

    inline bool find_field(const UClass* cls, const std::wstring& name, int& at, int& size)
    {
        for (auto* st = reinterpret_cast<UStruct*>(const_cast<UClass*>(cls)); st; st = st->GetSuperStruct())
            for (FField* f = st->GetChildProperties(); f; f = coopsync_access::Fields::next(f))
            {
                if (f->GetName() != name) continue;
                auto* p = static_cast<FProperty*>(f);
                at = p->GetOffset_Internal();
                size = p->GetElementSize() * p->GetArrayDim();
                return at > 0 && size > 0 && size <= FIELD_MAX;
            }
        return false;
    }

    // The compared bytes of an object, one field after the other. A part that
    // is not there reads as zeros.
    inline void read(Watch& w, const UObject* o, std::vector<unsigned char>& out)
    {
        out.clear();
        const auto* mem = reinterpret_cast<const unsigned char*>(o);
        for (Field& f : w.fields)
        {
            if (f.part.empty())
            {
                out.insert(out.end(), mem + f.at, mem + f.at + f.size);
                continue;
            }
            UObject* part = *reinterpret_cast<UObject* const*>(mem + f.at);
            if (part)
            {
                Weak there;
                there.hold(part);
                part = there.get();
            }
            if (part && part->GetClassPrivate() != f.partClass)
            {
                f.partClass = part->GetClassPrivate();
                if (!find_field(part->GetClassPrivate(), f.part, f.partAt, f.partSize)) f.partAt = -1;
            }
            if (part && f.partAt > 0)
            {
                const auto* from = reinterpret_cast<const unsigned char*>(part) + f.partAt;
                out.insert(out.end(), from, from + f.partSize);
            }
            else
            {
                out.push_back(0);
            }
        }
    }

    // Takes in every object there is; those not known before as told or not.
    inline void collect(Watch& w, bool told)
    {
        std::vector<UObject*> found;
        UObjectGlobals::FindObjects(0, w.name.c_str(), L"", found, 0, static_cast<int32_t>(coopsync::live::BANNED), false);
        for (UObject* o : found)
        {
            if (w.seen.contains(o)) continue;
            Seen& s = w.seen[o];
            s.obj.hold(o);
            s.told = told;
            if (told && s.obj.get()) read(w, o, s.was);
        }
    }

    // What live.hpp heard of since: made ones in, gone ones out.
    inline void take_events(Watch& w)
    {
        auto& s = coopsync::live::state();
        const auto bit = static_cast<size_t>(w.slot);
        std::vector<coopsync::live::Event> got;
        bool lost;
        {
            std::lock_guard lock{s.mu};
            const uint64_t oldest = s.mark >= coopsync::live::RING ? s.mark - coopsync::live::RING + 1 : 1;
            lost = w.mark + 1 < oldest;
            if (!lost)
                for (uint64_t m = w.mark + 1; m <= s.mark; ++m)
                {
                    const auto& e = s.ring[m % coopsync::live::RING];
                    if (e.mark == m && e.slots.test(bit)) got.push_back(e);
                }
            w.mark = s.mark;
        }
        if (lost)
        {
            for (auto it = w.seen.begin(); it != w.seen.end();) it = it->second.obj.get() == it->first ? std::next(it) : w.seen.erase(it);
            collect(w, false);
            return;
        }
        for (const auto& e : got)
        {
            w.seen.erase(e.obj);
            if (e.gone || !coopsync::live::alive(e, w.slot)) continue;
            Seen& n = w.seen[e.obj];
            n.obj.hold(static_cast<const UObject*>(e.obj));
            n.told = false;
        }
    }

    inline void compare(Watch& w)
    {
        static std::vector<unsigned char> is;
        take_events(w);
        w.out.clear();
        for (auto it = w.seen.begin(); it != w.seen.end();)
        {
            Seen& s = it->second;
            UObject* o = s.obj.get();
            if (!o || o != it->first)
            {
                it = w.seen.erase(it);
                continue;
            }
            if (s.told || !o->HasAnyInternalFlags(static_cast<EInternalObjectFlags>(coopsync::objects::kAsyncLoading)))
            {
                read(w, o, is);
                if (!s.told || is != s.was)
                {
                    w.out.emplace_back(s.told ? 2 : 1, it->first);
                    s.told = true;
                    s.was = is;
                }
            }
            ++it;
        }
    }

    inline int watch(const RC::Lua& lua)
    {
        auto refuse = [&lua] {
            lua.set_nil();
            return 1;
        };
        if (!lua.is_string()) return refuse();
        const auto name8 = lua.get_string();
        Watch w;
        w.name.assign(name8.begin(), name8.end());
        const int64_t index = lua.is_integer() ? lua.get_integer() : 0;
        const int64_t address = lua.is_integer() ? lua.get_integer() : 0;
        if (address < 0x10000 || !lua.is_string()) return refuse();
        w.text = std::string(lua.get_string());
        const std::string& text = w.text;
        for (size_t from = 0; from < text.size();)
        {
            size_t to = text.find(';', from);
            if (to == std::string::npos) to = text.size();
            const std::string one = text.substr(from, to - from);
            from = to + 1;
            const size_t sub = one.find('>');
            Field f;
            const std::string head = one.substr(0, sub);
            if (!find_field(reinterpret_cast<const UClass*>(address), std::wstring(head.begin(), head.end()), f.at, f.size)) return refuse();
            if (sub != std::string::npos)
            {
                if (f.size != sizeof(void*)) return refuse();
                f.part.assign(one.begin() + static_cast<std::ptrdiff_t>(sub) + 1, one.end());
            }
            w.fields.push_back(std::move(f));
        }
        if (w.fields.empty() || !coopsync::live::start(w.name, index, address, w.slot, w.mark)) return refuse();
        collect(w, true);
        auto& all = watches();
        size_t i = 0;
        while (i < all.size() && !(all[i].name == w.name && all[i].text == w.text)) ++i;
        if (i >= WATCHES) return refuse();
        const auto there = static_cast<int64_t>(w.seen.size());
        if (i == all.size()) all.push_back(std::move(w));
        else all[i] = std::move(w);
        lua.set_integer(static_cast<int64_t>(i));
        lua.set_integer(there);
        return 2;
    }

    inline int changed(const RC::Lua& lua)
    {
        auto& all = watches();
        const int64_t i = lua.is_integer() ? lua.get_integer() : -1;
        if (i < 0 || i >= static_cast<int64_t>(all.size())) return 0;
        Watch& w = all[static_cast<size_t>(i)];
        if (!w.handing) compare(w);
        int n = 0;
        while (!w.out.empty() && n < PAIRS)
        {
            const auto [kind, obj] = w.out.back();
            w.out.pop_back();
            const auto it = w.seen.find(obj);
            UObject* o = it == w.seen.end() ? nullptr : it->second.obj.get();
            if (!o) continue;
            lua.set_integer(kind);
            RC::LuaType::auto_construct_object(lua, o);
            ++n;
        }
        w.handing = n > 0;
        return n * 2;
    }

    inline void reset() { watches().clear(); }

    inline void register_all(const RC::Lua& lua)
    {
        lua.register_function("CoopNativeFieldsWatch", &watch);
        lua.register_function("CoopNativeFieldsChanged", &changed);
    }
} // namespace coopsync::fields
