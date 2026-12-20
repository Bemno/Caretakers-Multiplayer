// What a player set at a module, seen without writing its save record: a copy
// of the actor's saved properties is kept here and compared with the actor in
// memory by the game's own comparison (FProperty::Identical).
//
//   CoopNativeSettingsIgnore("Runtime;Timer;...") -> how many names
//       Saved properties that hold what a module is doing. Given before the
//       first watch; a class is read once.
//   CoopNativeSettingsWatch(actor, tag) -> how many properties are compared
//       (0: the actor has none of its own, it is not watched); nil when the
//       address is no object. The state now is what later ones are compared
//       with. tag: a number of the caller's. An actor watched already is
//       taken anew under the new tag.
//   CoopNativeSettingsNames(tag) -> the compared names, ";" between them
//   CoopNativeSettingsLook(tag) -> the names that differ from the kept state,
//       ";" between them ("" for none), and the state now is kept; nil when the
//       actor is gone (it is then no longer watched).
//   CoopNativeSettingsScan(microseconds) -> tag, names [, tag, names ...]
//       The same for as many watched actors as fit in the time, one after the
//       other, where the last scan stopped; only those that differ are told
//       (at most 6 a call), a gone one with nil for its names.
//   CoopNativeSettingsDrop(tag)
//   CoopNativeSettingsCount() -> watched actors, and properties compared so far
//
// Which properties: those the game saves (CPF_SaveGame) of the actor's class
// and its parents down to, not including, Actor. Nothing is named here: a
// module of a later update is compared the same way.
//
// Why: the settings were found by writing the whole save record of every
// near module once a second (a signal chip: 48 kB, 1 ms), a list of the module
// classes in Lua, and only within 8 m. Compared here a module takes about a
// microsecond, so all of the world's are looked at, whoever changed them and
// however (user 2026-12-19: "prefer the DLL").
//
// Everything runs inside the Lua call on the game thread. A copy is made and
// taken apart by the property itself (InitializeValue, CopyCompleteValue,
// DestroyValue), in memory of the game's allocator. Properties belong to their
// class: when a blueprint class is gone, its copies are left as they are (a
// leak of a few hundred bytes) and nothing of it is touched.
#pragma once

#include <chrono>
#include <cstdint>
#include <cstring>
#include <map>
#include <memory>
#include <string>
#include <unordered_map>
#include <unordered_set>
#include <vector>

#include "objects.hpp"
#include "ue4ss_abi.hpp"

namespace coopsync::settings
{
    using namespace RC::Unreal;

    constexpr uint64_t CPF_SaveGame = 0x0000000001000000; // ObjectMacros.h
    constexpr int VALUE_MAX = 1 << 20;                    // one property's own size (its arrays lie elsewhere)
    constexpr int TOLD_MAX = 6;

    struct Prop
    {
        FProperty* p;
        int at;
        int size; // of all its elements
        int dim;  // 1, or the elements of a fixed array (Params[3])
        std::string name;
    };

    struct ClassInfo
    {
        coopsync::objects::Weak cls;
        std::vector<Prop> props;
    };

    struct Watched
    {
        coopsync::objects::Weak actor;
        int64_t address = 0;
        std::shared_ptr<ClassInfo> info;
        std::vector<unsigned char*> kept; // one per property
    };

    struct State
    {
        std::unordered_set<std::wstring> ignore;
        std::unordered_map<const void*, std::shared_ptr<ClassInfo>> classes;
        std::map<int64_t, Watched> watched; // by tag, in order: the scan goes round
        std::unordered_map<int64_t, int64_t> tagOf;
        int64_t cursor = 0;
        uint64_t compared = 0;
    };

    inline State& state()
    {
        static State s;
        return s;
    }

    inline std::shared_ptr<ClassInfo> info_of(UObject* actor)
    {
        auto& s = state();
        UClass* cls = actor->GetClassPrivate();
        if (!cls) return nullptr;
        auto& slot = s.classes[cls];
        if (slot && slot->cls.get() == reinterpret_cast<UObject*>(cls)) return slot;
        slot = std::make_shared<ClassInfo>();
        slot->cls.hold(reinterpret_cast<UObject*>(cls));
        for (auto* st = reinterpret_cast<UStruct*>(cls); st; st = st->GetSuperStruct())
        {
            if (st->GetNamePrivate().ToString() == L"Actor") break;
            for (FField* f = st->GetChildProperties(); f; f = coopsync_access::Fields::next(f))
            {
                auto* p = static_cast<FProperty*>(f);
                if (!p->HasAnyPropertyFlags(CPF_SaveGame)) continue;
                const auto name = f->GetName();
                if (s.ignore.contains(name)) continue;
                const int at = p->GetOffset_Internal(), dim = p->GetArrayDim(), each = p->GetElementSize();
                if (at <= 0 || dim <= 0 || each <= 0 || each > VALUE_MAX / dim) continue;
                const int size = each * dim;
                std::string plain;
                plain.reserve(name.size());
                for (const wchar_t c : name) plain.push_back(c < 0x80 ? static_cast<char>(c) : '?');
                slot->props.push_back({p, at, size, dim, std::move(plain)});
            }
        }
        return slot;
    }

    inline void release(Watched& w)
    {
        const bool there = w.info && w.info->cls.get() != nullptr;
        for (size_t i = 0; i < w.kept.size(); ++i)
        {
            if (!w.kept[i]) continue;
            if (there)
            {
                w.info->props[i].p->DestroyValue(w.kept[i]);
                FMemory::Free(w.kept[i]);
            }
            w.kept[i] = nullptr;
        }
        w.kept.clear();
    }

    inline void drop(int64_t tag)
    {
        auto& s = state();
        const auto it = s.watched.find(tag);
        if (it == s.watched.end()) return;
        release(it->second);
        const auto t = s.tagOf.find(it->second.address);
        if (t != s.tagOf.end() && t->second == tag) s.tagOf.erase(t);
        s.watched.erase(it);
    }

    inline void add_name(std::string& out, const std::string& name)
    {
        if (!out.empty()) out += ';';
        out += name;
    }

    // The game's comparison looks at one element; its copy, make and destroy at
    // all of a fixed array's.
    inline bool same(const Prop& p, const unsigned char* a, const unsigned char* b)
    {
        const int each = p.size / p.dim;
        for (int i = 0; i < p.dim; ++i)
            if (!p.p->Identical(a + i * each, b + i * each, 0)) return false;
        return true;
    }

    // The names that differ, the state now kept. False: the actor is gone.
    inline bool look(Watched& w, std::string& out)
    {
        UObject* o = w.actor.get();
        if (!o || !w.info || !w.info->cls.get()) return false;
        const auto* mem = reinterpret_cast<const unsigned char*>(o);
        for (size_t i = 0; i < w.kept.size(); ++i)
        {
            const Prop& p = w.info->props[i];
            ++state().compared;
            if (same(p, mem + p.at, w.kept[i])) continue;
            p.p->CopyCompleteValue(w.kept[i], mem + p.at);
            add_name(out, p.name);
        }
        return true;
    }

    inline int ignore(const RC::Lua& lua)
    {
        auto& s = state();
        s.ignore.clear();
        s.classes.clear();
        if (lua.is_string())
        {
            const std::string text(lua.get_string());
            for (size_t from = 0; from < text.size();)
            {
                size_t to = text.find(';', from);
                if (to == std::string::npos) to = text.size();
                if (to > from) s.ignore.emplace(text.begin() + static_cast<std::ptrdiff_t>(from), text.begin() + static_cast<std::ptrdiff_t>(to));
                from = to + 1;
            }
        }
        lua.set_integer(static_cast<int64_t>(s.ignore.size()));
        return 1;
    }

    inline int watch(const RC::Lua& lua)
    {
        auto& s = state();
        const int64_t address = lua.is_integer() ? lua.get_integer() : 0;
        const int64_t tag = lua.is_integer() ? lua.get_integer() : 0;
        coopsync::objects::Weak weak;
        if (address >= 0x10000 && tag > 0) weak.hold(reinterpret_cast<const UObject*>(address));
        UObject* o = weak.get();
        if (!o || o != reinterpret_cast<UObject*>(address))
        {
            lua.set_nil();
            return 1;
        }
        if (const auto t = s.tagOf.find(address); t != s.tagOf.end()) drop(t->second);
        drop(tag);
        const auto info = info_of(o);
        if (!info || info->props.empty())
        {
            lua.set_integer(0);
            return 1;
        }
        Watched w;
        w.actor = weak;
        w.address = address;
        w.info = info;
        w.kept.reserve(info->props.size());
        const auto* mem = reinterpret_cast<const unsigned char*>(o);
        for (const Prop& p : info->props)
        {
            auto* v = static_cast<unsigned char*>(FMemory::Malloc(static_cast<size_t>(p.size), 16));
            std::memset(v, 0, static_cast<size_t>(p.size));
            p.p->InitializeValue(v);
            p.p->CopyCompleteValue(v, mem + p.at);
            w.kept.push_back(v);
        }
        s.tagOf[address] = tag;
        s.watched.emplace(tag, std::move(w));
        lua.set_integer(static_cast<int64_t>(info->props.size()));
        return 1;
    }

    inline int names(const RC::Lua& lua)
    {
        auto& s = state();
        const auto it = s.watched.find(lua.is_integer() ? lua.get_integer() : 0);
        if (it == s.watched.end())
        {
            lua.set_nil();
            return 1;
        }
        std::string out;
        for (const Prop& p : it->second.info->props) add_name(out, p.name);
        lua.set_string(out.data(), out.size());
        return 1;
    }

    inline int look_one(const RC::Lua& lua)
    {
        auto& s = state();
        const int64_t tag = lua.is_integer() ? lua.get_integer() : 0;
        const auto it = s.watched.find(tag);
        std::string out;
        if (it == s.watched.end() || !look(it->second, out))
        {
            drop(tag);
            lua.set_nil();
            return 1;
        }
        lua.set_string(out.data(), out.size());
        return 1;
    }

    inline int scan(const RC::Lua& lua)
    {
        auto& s = state();
        const int64_t budget = lua.is_integer() ? lua.get_integer() : 100;
        const auto until = std::chrono::steady_clock::now() + std::chrono::microseconds(budget);
        int told = 0;
        for (size_t left = s.watched.size(); left > 0 && told < TOLD_MAX; --left)
        {
            auto it = s.watched.upper_bound(s.cursor);
            if (it == s.watched.end()) it = s.watched.begin();
            const int64_t tag = it->first;
            s.cursor = tag;
            std::string out;
            const bool there = look(it->second, out);
            if (!there) drop(tag);
            if (!there || !out.empty())
            {
                lua.set_integer(tag);
                if (there) lua.set_string(out.data(), out.size());
                else lua.set_nil();
                ++told;
            }
            if (std::chrono::steady_clock::now() >= until) break;
        }
        return told * 2;
    }

    inline int drop_one(const RC::Lua& lua)
    {
        drop(lua.is_integer() ? lua.get_integer() : 0);
        return 0;
    }

    inline int count(const RC::Lua& lua)
    {
        lua.set_integer(static_cast<int64_t>(state().watched.size()));
        lua.set_integer(static_cast<int64_t>(state().compared));
        return 2;
    }

    inline void reset()
    {
        auto& s = state();
        for (auto& [tag, w] : s.watched) release(w);
        s = State{};
    }

    inline void register_all(const RC::Lua& lua)
    {
        lua.register_function("CoopNativeSettingsIgnore", &ignore);
        lua.register_function("CoopNativeSettingsWatch", &watch);
        lua.register_function("CoopNativeSettingsNames", &names);
        lua.register_function("CoopNativeSettingsLook", &look_one);
        lua.register_function("CoopNativeSettingsScan", &scan);
        lua.register_function("CoopNativeSettingsDrop", &drop_one);
        lua.register_function("CoopNativeSettingsCount", &count);
    }
} // namespace coopsync::settings
