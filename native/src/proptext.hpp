// A value of the game as text and back, by the game's own conversion
// (FProperty::ExportText / ImportText, the form of its config files and of the
// editor's copy and paste). Structs, maps, sets, texts and assets within each
// other all go in one line, whatever a later update adds to them; nothing about
// them is written down here or in Lua.
//
//   CoopNativeTextGet(object, "A.B") -> text; nil, why
//       The property B of the struct A of the object (or just "A").
//   CoopNativeTextSet(object, "A.B", text) -> true; nil, why
//       Read into a value of its own first: text the game does not take
//       changes nothing.
//   CoopNativeTextCall(object, "Function", text, ...) -> true [, text, ...]; nil, why
//       The function called with its inputs given as text in their order (nil:
//       the type's own default), what it gives out and returns handed back as
//       text. UE4SS' Lua cannot hand a map within a struct to a function.
//   CoopNativeTextWatch(object, "A.B", tag) -> true; nil, why
//   CoopNativeTextChanged(tag) -> true when it differs from the value kept (the
//       one now is kept then), false when not; nil when the object is gone
//   CoopNativeTextDrop(tag)
//
// Runs inside the Lua call on the game thread. Values are made, copied and
// taken apart by the property itself, in memory of the game's allocator.
#pragma once

#include <cstdint>
#include <cstring>
#include <map>
#include <string>
#include <vector>

#include "objects.hpp"
#include "ue4ss_abi.hpp"

namespace coopsync::proptext
{
    using namespace RC::Unreal;

    constexpr uint64_t CPF_ConstParm = 0x2, CPF_Parm = 0x80, CPF_OutParm = 0x100, CPF_ReturnParm = 0x400; // ObjectMacros.h
    constexpr uint64_t CASTCLASS_FStructProperty = 0x100000;
    constexpr int VALUE_MAX = 1 << 20;

    inline std::wstring widen(const std::string_view s)
    {
        std::wstring out;
        out.reserve(s.size());
        for (size_t i = 0; i < s.size();)
        {
            const auto c = static_cast<unsigned char>(s[i]);
            const int n = c < 0x80 ? 1 : (c >> 5) == 6 ? 2 : (c >> 4) == 14 ? 3 : (c >> 3) == 30 ? 4 : 0;
            if (n == 0 || i + static_cast<size_t>(n) > s.size())
            {
                out.push_back(L'?');
                ++i;
                continue;
            }
            uint32_t u = n == 1 ? c : c & (0x7Fu >> n);
            for (int k = 1; k < n; ++k) u = (u << 6) | (static_cast<unsigned char>(s[i + static_cast<size_t>(k)]) & 0x3F);
            if (u >= 0x10000)
            {
                out.push_back(static_cast<wchar_t>(0xD800 + ((u - 0x10000) >> 10)));
                out.push_back(static_cast<wchar_t>(0xDC00 + ((u - 0x10000) & 0x3FF)));
            }
            else out.push_back(static_cast<wchar_t>(u));
            i += static_cast<size_t>(n);
        }
        return out;
    }

    inline std::string narrow(const wchar_t* w, size_t n)
    {
        std::string out;
        out.reserve(n);
        for (size_t i = 0; i < n; ++i)
        {
            uint32_t u = w[i];
            if (u >= 0xD800 && u < 0xDC00 && i + 1 < n && w[i + 1] >= 0xDC00 && w[i + 1] < 0xE000)
                u = 0x10000 + ((u - 0xD800) << 10) + (static_cast<uint32_t>(w[++i]) - 0xDC00);
            if (u < 0x80) out.push_back(static_cast<char>(u));
            else if (u < 0x800)
            {
                out.push_back(static_cast<char>(0xC0 | (u >> 6)));
                out.push_back(static_cast<char>(0x80 | (u & 0x3F)));
            }
            else if (u < 0x10000)
            {
                out.push_back(static_cast<char>(0xE0 | (u >> 12)));
                out.push_back(static_cast<char>(0x80 | ((u >> 6) & 0x3F)));
                out.push_back(static_cast<char>(0x80 | (u & 0x3F)));
            }
            else
            {
                out.push_back(static_cast<char>(0xF0 | (u >> 18)));
                out.push_back(static_cast<char>(0x80 | ((u >> 12) & 0x3F)));
                out.push_back(static_cast<char>(0x80 | ((u >> 6) & 0x3F)));
                out.push_back(static_cast<char>(0x80 | (u & 0x3F)));
            }
        }
        return out;
    }

    // Where the game's import writes what it did not like. Every function of
    // the engine's FOutputDevice is answered with 0: their number and order
    // change between engine versions, and on x64 the caller cleans up.
    inline int g_complaints = 0;
    inline int64_t __stdcall quiet_call()
    {
        ++g_complaints;
        return 0;
    }
    struct Quiet
    {
        void* const* table;
        unsigned char room[56]{};
    };
    inline FOutputDevice* quiet()
    {
        static void* table[48];
        static Quiet q{nullptr};
        if (!q.table)
        {
            for (auto& f : table) f = reinterpret_cast<void*>(&quiet_call);
            q.table = table;
        }
        return reinterpret_cast<FOutputDevice*>(&q);
    }

    // A value of a property's type, its own memory.
    struct Value
    {
        const FProperty* p = nullptr;
        unsigned char* mem = nullptr;
        Value(FProperty* prop, int size) : p(prop)
        {
            mem = static_cast<unsigned char*>(FMemory::Malloc(static_cast<size_t>(size), 16));
            std::memset(mem, 0, static_cast<size_t>(size));
            p->InitializeValue(mem);
        }
        Value(const Value&) = delete;
        Value& operator=(const Value&) = delete;
        ~Value()
        {
            p->DestroyValue(mem);
            FMemory::Free(mem);
        }
    };

    inline std::string to_text(const FProperty* p, const void* value, UObject* owner)
    {
        FString s{};
        // Given as its own default every field is written, also those at zero:
        // a type whose default is not zero would read them back wrong.
        p->ExportTextItem_Direct(s, value, value, owner, 0, nullptr);
        std::string out;
        if (s.data && s.num > 0)
        {
            size_t n = static_cast<size_t>(s.num);
            if (s.data[n - 1] == 0) --n;
            out = narrow(s.data, n);
        }
        if (s.data) FMemory::Free(s.data);
        return out;
    }

    inline bool from_text(const FProperty* p, void* value, const std::string& text, UObject* owner)
    {
        const std::wstring w = widen(text);
        const wchar_t* end = p->ImportText_Direct(w.c_str(), value, owner, 0, quiet());
        if (!end) return false;
        // Left over: the game read a part of it only.
        while (*end == L' ') ++end;
        return *end == 0;
    }

    struct Found
    {
        UObject* o = nullptr;
        FProperty* p = nullptr;
        unsigned char* at = nullptr;
        const char* why = nullptr;
    };

    inline int size_of(FProperty* p)
    {
        const int dim = p->GetArrayDim(), each = p->GetElementSize();
        return dim == 1 && each > 0 && each <= VALUE_MAX ? each : 0;
    }

    inline UObject* object_at(int64_t address)
    {
        if (address < 0x10000) return nullptr;
        coopsync::objects::Weak weak;
        weak.hold(reinterpret_cast<const UObject*>(address));
        UObject* o = weak.get();
        return o == reinterpret_cast<UObject*>(address) ? o : nullptr;
    }

    inline Found find(int64_t address, const std::string& path)
    {
        Found f;
        f.o = object_at(address);
        if (!f.o)
        {
            f.why = "no object";
            return f;
        }
        const std::wstring w = widen(path);
        size_t from = 0, to = w.find(L'.');
        f.p = f.o->GetPropertyByNameInChain(w.substr(0, to).c_str());
        f.at = reinterpret_cast<unsigned char*>(f.o);
        while (f.p)
        {
            f.at += f.p->GetOffset_Internal();
            if (size_of(f.p) == 0)
            {
                f.p = nullptr;
                f.why = "a fixed array";
                return f;
            }
            if (to == std::wstring::npos) return f;
            from = to + 1;
            to = w.find(L'.', from);
            const std::wstring name = w.substr(from, to == std::wstring::npos ? to : to - from);
            auto* cls = coopsync_access::Fields::cls(f.p);
            if (!cls || (cls->GetCastFlags() & CASTCLASS_FStructProperty) == 0)
            {
                f.p = nullptr;
                f.why = "not a struct";
                return f;
            }
            UStruct* st = static_cast<FStructProperty*>(f.p)->GetStruct().ptr;
            f.p = nullptr;
            for (; st && !f.p; st = st->GetSuperStruct())
                for (FField* x = st->GetChildProperties(); x; x = coopsync_access::Fields::next(x))
                    if (x->GetName() == name)
                    {
                        f.p = static_cast<FProperty*>(x);
                        break;
                    }
        }
        f.why = "no such property";
        return f;
    }

    inline int refuse(const RC::Lua& lua, const std::string& why)
    {
        lua.set_nil();
        lua.set_string(why.data(), why.size());
        return 2;
    }

    inline std::string text_arg(const RC::Lua& lua) { return lua.is_string() ? std::string(lua.get_string()) : std::string(); }

    inline int get(const RC::Lua& lua)
    {
        const int64_t address = lua.is_integer() ? lua.get_integer() : 0;
        const Found f = find(address, text_arg(lua));
        if (!f.p) return refuse(lua, f.why);
        const std::string out = to_text(f.p, f.at, f.o);
        lua.set_string(out.data(), out.size());
        return 1;
    }

    inline int set(const RC::Lua& lua)
    {
        const int64_t address = lua.is_integer() ? lua.get_integer() : 0;
        const std::string path = text_arg(lua);
        if (!lua.is_string()) return refuse(lua, "no text");
        const std::string text = text_arg(lua);
        const Found f = find(address, path);
        if (!f.p) return refuse(lua, f.why);
        Value v(f.p, size_of(f.p));
        if (!from_text(f.p, v.mem, text, f.o)) return refuse(lua, "the game does not take the text");
        f.p->CopyCompleteValue(f.at, v.mem);
        lua.set_bool(true);
        return 1;
    }

    inline int call(const RC::Lua& lua)
    {
        const int64_t address = lua.is_integer() ? lua.get_integer() : 0;
        const std::string name = text_arg(lua);
        UObject* o = object_at(address);
        if (!o) return refuse(lua, "no object");
        UFunction* fn = o->GetFunctionByNameInChain(widen(name).c_str());
        if (!fn) return refuse(lua, "no function " + name);
        const size_t size = fn->GetParmsSize();

        struct Param
        {
            FProperty* p;
            int at;
            bool in;
        };
        std::vector<Param> params;
        for (FField* x = fn->GetChildProperties(); x; x = coopsync_access::Fields::next(x))
        {
            auto* p = static_cast<FProperty*>(x);
            if (!p->HasAnyPropertyFlags(CPF_Parm)) continue;
            const int at = p->GetOffset_Internal(), each = size_of(p);
            if (at < 0 || each == 0 || static_cast<size_t>(at) + static_cast<size_t>(each) > size) return refuse(lua, "a parameter of no known size");
            // "const X&" is marked as given out as well.
            const bool in = !p->HasAnyPropertyFlags(CPF_ReturnParm) && (!p->HasAnyPropertyFlags(CPF_OutParm) || p->HasAnyPropertyFlags(CPF_ConstParm));
            params.push_back({p, at, in});
        }
        std::vector<unsigned char> room(size + 32, 0);
        auto* mem = room.data() + (16 - reinterpret_cast<uintptr_t>(room.data()) % 16) % 16;
        for (const Param& p : params) p.p->InitializeValue(mem + p.at);
        std::string bad;
        for (const Param& p : params)
        {
            if (!p.in) continue;
            if (lua.is_string())
            {
                if (!from_text(p.p, mem + p.at, text_arg(lua), o) && bad.empty())
                {
                    const std::wstring n = p.p->FField::GetName();
                    bad = "the game does not take the text for " + narrow(n.data(), n.size());
                }
            }
            else if (lua.get_stack_size() > 0) lua.discard_value();
        }
        std::vector<std::string> outs;
        if (bad.empty())
        {
            o->ProcessEvent(fn, mem);
            for (const Param& p : params)
                if (!p.in) outs.push_back(to_text(p.p, mem + p.at, o));
        }
        for (const Param& p : params) p.p->DestroyValue(mem + p.at);
        if (!bad.empty()) return refuse(lua, bad);
        lua.set_bool(true);
        for (const auto& s : outs) lua.set_string(s.data(), s.size());
        return 1 + static_cast<int>(outs.size());
    }

    struct Watched
    {
        coopsync::objects::Weak actor, cls;
        FProperty* p = nullptr;
        ptrdiff_t at = 0;
        unsigned char* kept = nullptr;
    };
    inline std::map<int64_t, Watched>& watched()
    {
        static std::map<int64_t, Watched> w;
        return w;
    }

    inline void drop(int64_t tag)
    {
        const auto it = watched().find(tag);
        if (it == watched().end()) return;
        // Its class gone, the property is too: the copy stays (settings.hpp).
        if (it->second.kept && it->second.cls.get())
        {
            it->second.p->DestroyValue(it->second.kept);
            FMemory::Free(it->second.kept);
        }
        watched().erase(it);
    }

    inline int watch(const RC::Lua& lua)
    {
        const int64_t address = lua.is_integer() ? lua.get_integer() : 0;
        const std::string path = text_arg(lua);
        const int64_t tag = lua.is_integer() ? lua.get_integer() : 0;
        if (tag <= 0) return refuse(lua, "no tag");
        const Found f = find(address, path);
        if (!f.p) return refuse(lua, f.why);
        drop(tag);
        Watched w;
        w.actor.hold(f.o);
        w.cls.hold(reinterpret_cast<const UObject*>(f.o->GetClassPrivate()));
        w.p = f.p;
        w.at = f.at - reinterpret_cast<unsigned char*>(f.o);
        const auto size = static_cast<size_t>(size_of(f.p));
        w.kept = static_cast<unsigned char*>(FMemory::Malloc(size, 16));
        std::memset(w.kept, 0, size);
        f.p->InitializeValue(w.kept);
        f.p->CopyCompleteValue(w.kept, f.at);
        watched().emplace(tag, w);
        lua.set_bool(true);
        return 1;
    }

    inline int changed(const RC::Lua& lua)
    {
        const int64_t tag = lua.is_integer() ? lua.get_integer() : 0;
        const auto it = watched().find(tag);
        UObject* o = it == watched().end() ? nullptr : it->second.actor.get();
        if (!o)
        {
            drop(tag);
            lua.set_nil();
            return 1;
        }
        Watched& w = it->second;
        const auto* now = reinterpret_cast<const unsigned char*>(o) + w.at;
        const bool same = w.p->Identical(now, w.kept, 0);
        if (!same) w.p->CopyCompleteValue(w.kept, now);
        lua.set_bool(!same);
        return 1;
    }

    inline int drop_one(const RC::Lua& lua)
    {
        drop(lua.is_integer() ? lua.get_integer() : 0);
        return 0;
    }

    inline void reset()
    {
        while (!watched().empty()) drop(watched().begin()->first);
    }

    inline void register_all(const RC::Lua& lua)
    {
        lua.register_function("CoopNativeTextGet", &get);
        lua.register_function("CoopNativeTextSet", &set);
        lua.register_function("CoopNativeTextCall", &call);
        lua.register_function("CoopNativeTextWatch", &watch);
        lua.register_function("CoopNativeTextChanged", &changed);
        lua.register_function("CoopNativeTextDrop", &drop_one);
    }
} // namespace coopsync::proptext
