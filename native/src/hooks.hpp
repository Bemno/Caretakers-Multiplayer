// The game's own calls, heard in the DLL (docs/native-plan.md, step 5): what
// the Lua mod learned only by looking again every so often.
//
//   CoopNativeHooks() -> true once the DLL is in UE4SS' hooks (ProcessEvent,
//                        script functions, EndPlay); false when UE4SS has
//                        none here. Everything below answers nothing then.
//
// An actor's end, as it happens:
//   CoopNativeWatchEnd(address, tag) -> true; the actor is watched until it
//                        ends play or CoopNativeUnwatchEnd(address)
//   CoopNativeEnded() -> tag, reason, text [, tag, reason, text ...]
//                        (at most 4 per call, oldest first; nothing: none)
//       reason: the engine's EEndPlayReason (0 Destroyed, 1 LevelTransition,
//               2 EndPlayInEditor, 3 RemovedFromWorld, 4 Quit)
//       text:   "<script calls running, innermost first> | <native callers>"
//               The script part needs CoopNativeTrace(1) or (2); the native
//               callers are return addresses by module, the same for the same
//               cause in one build of the game.
//
// Functions of the game, as they are called:
//   CoopNativeHookFn(function address, id) -> true (false: no room)
//   CoopNativeFnEvents() -> lost, id, object [, id, object ...]
//                        (at most 6 per call; after the function returned;
//                         an object gone meanwhile is left out)
//
// Native functions whose first parameter is a name (a sound's trigger). A
// blueprint calls those past ProcessEvent and the script functions above, so
// they are hooked one by one:
//   CoopNativeHookName(function address, id) -> true
//   CoopNativeNameEvents() -> lost, id, object, name [, id, object, name ...]
//                        (at most 6 per call, oldest first)
//
//   CoopNativeTrace(level) 0: off; 1: the ProcessEvent calls running are kept
//                        per thread; 2: script-to-script calls as well
//   CoopNativeRecord(on)  counts every function called while on
//   CoopNativeRecorded(most) -> text, one "count name" line per function
//                        called at most `most` times (to find the function a
//                        switch, a door or a machine calls when used)
//   CoopNativeHookStats() -> ProcessEvent calls, script calls, events, lost
//
// The callbacks run inside the game's calls, on whichever thread makes them:
// a few loads when nothing is asked for, no lock unless something is hit.
#pragma once

#include <atomic>
#include <cstdint>
#include <cstdio>
#include <cstring>
#include <deque>
#include <memory>
#include <mutex>
#include <string>
#include <unordered_map>
#include <vector>

#include <Windows.h>

#include "objects.hpp"
#include "ue4ss_abi.hpp"

namespace coopsync::hooks
{
    using namespace RC::Unreal;

    constexpr int STACK = 24;          // calls kept per thread
    constexpr int STACK_RESET = 4096;  // a count that high was not unwound: start over
    constexpr size_t FN_SLOTS = 1024;  // a power of two; at most half are used
    constexpr size_t RING = 2048;      // function events kept until Lua asks
    constexpr size_t ENDED_MAX = 512;
    constexpr size_t NAMES_MAX = 512;
    constexpr size_t RECORD_MAX = 50000;
    constexpr int NATIVE_FRAMES = 20;

    struct Frame
    {
        UObject* obj;
        UFunction* fn;
    };

    struct Stack
    {
        Frame f[STACK];
        int depth = 0; // may pass STACK: counted, not kept
        uint32_t gen = 0;
    };

    struct FnSlot
    {
        std::atomic<uintptr_t> fn{0};
        std::atomic<int32_t> id{0};
    };

    struct FnEvent
    {
        int32_t id = 0;
        coopsync::objects::Weak obj;
    };

    struct NameEvent
    {
        int32_t id = 0;
        coopsync::objects::Weak obj;
        std::string name;
    };

    // A hook on one native function, in until the DLL goes.
    struct NameHook
    {
        coopsync::objects::Weak fn;
        int32_t handle = 0;
        std::atomic<int32_t> id{0}; // 0: not asked for since the Lua mod started again
    };

    struct Ended
    {
        int64_t tag;
        int reason;
        std::string text;
    };

    struct State
    {
        std::atomic<int> trace{0};
        std::atomic<uint32_t> gen{1};
        std::atomic<int> fnCount{0};
        std::atomic<bool> recording{false};
        std::atomic<size_t> watchCount{0};
        // The counters on a cache line of their own: they are written on
        // every call the game makes, also from its worker threads, and each
        // write would take the line with the values above (read on every
        // call) away from all other threads.
        alignas(64) std::atomic<uint64_t> peCalls{0}, scriptCalls{0}, events{0}, lost{0};
        alignas(64) FnSlot fns[FN_SLOTS];

        std::mutex mu;
        std::unordered_map<const void*, int64_t> watched;
        std::deque<Ended> ended;
        std::vector<FnEvent> ring = std::vector<FnEvent>(RING);
        uint64_t head = 0, tail = 0; // events tail..head-1 wait for Lua
        std::unordered_map<UFunction*, uint32_t> counts;
        std::unordered_map<UFunction*, std::unique_ptr<NameHook>> nameHooks;
        std::deque<NameEvent> names;
        uint64_t namesLost = 0;
        std::vector<uint64_t> ids;
        bool tried = false, on = false;
    };

    inline State& state()
    {
        static State s;
        return s;
    }

    inline Stack& stack()
    {
        thread_local Stack t;
        return t;
    }

    // A counter written by the game thread nearly always: a plain add, not a
    // locked one (a lost count under two threads does not matter here).
    inline void bump(std::atomic<uint64_t>& c)
    {
        c.store(c.load(std::memory_order_relaxed) + 1, std::memory_order_relaxed);
    }

    inline size_t slot_of(uintptr_t fn)
    {
        return static_cast<size_t>((fn >> 4) * 0x9E3779B97F4A7C15ull >> 32) & (FN_SLOTS - 1);
    }

    inline int32_t id_of(State& s, UFunction* fn)
    {
        const auto key = reinterpret_cast<uintptr_t>(fn);
        for (size_t i = slot_of(key), n = 0; n < FN_SLOTS; i = (i + 1) & (FN_SLOTS - 1), ++n)
        {
            const uintptr_t at = s.fns[i].fn.load(std::memory_order_acquire);
            if (at == key) return s.fns[i].id.load(std::memory_order_relaxed);
            if (at == 0) return 0;
        }
        return 0;
    }

    inline void push(State& s, UObject* o, UFunction* fn)
    {
        Stack& t = stack();
        const uint32_t g = s.gen.load(std::memory_order_relaxed);
        if (t.gen != g || t.depth > STACK_RESET) t.depth = 0, t.gen = g;
        if (t.depth < STACK) t.f[t.depth] = Frame{o, fn};
        ++t.depth;
    }

    inline void pop(State& s, UFunction* fn)
    {
        Stack& t = stack();
        if (t.gen != s.gen.load(std::memory_order_relaxed) || t.depth <= 0) return;
        if (t.depth > STACK)
        {
            --t.depth;
            return;
        }
        // The call that ends is the innermost one; one that ended without its
        // callback (an exception) is unwound with it.
        for (int i = t.depth - 1; i >= 0; --i)
            if (t.f[i].fn == fn)
            {
                t.depth = i;
                return;
            }
    }

    // After the function returned: its event, and its count while recording.
    inline void called(State& s, UObject* o, UFunction* fn)
    {
        if (s.fnCount.load(std::memory_order_relaxed) > 0)
        {
            const int32_t id = id_of(s, fn);
            if (id != 0 && o)
            {
                // Before the lock: for an object that has no serial number
                // yet UE4SS asks the engine for one, through ProcessEvent,
                // which comes back into this function on the same thread;
                // with the recorder on it would take the lock a second time.
                coopsync::objects::Weak held;
                held.hold(o);
                std::lock_guard lock{s.mu};
                if (s.head - s.tail >= RING)
                {
                    ++s.tail;
                    bump(s.lost);
                }
                FnEvent& e = s.ring[s.head % RING];
                e.id = id;
                e.obj = held;
                ++s.head;
                bump(s.events);
            }
        }
        if (s.recording.load(std::memory_order_relaxed))
        {
            std::lock_guard lock{s.mu};
            if (s.counts.size() < RECORD_MAX || s.counts.count(fn)) ++s.counts[fn];
        }
    }

    inline std::string narrow(const std::wstring& w)
    {
        std::string out;
        out.reserve(w.size());
        for (const wchar_t c : w) out.push_back(c > 0 && c < 0x7F ? static_cast<char>(c) : '?');
        return out;
    }

    inline std::string name_of(UObject* o)
    {
        if (!o) return "?";
        try
        {
            return narrow(static_cast<UObjectBase*>(o)->GetNamePrivate().ToString());
        }
        catch (...)
        {
            return "?";
        }
    }

    // "Owner:Function", as the game's paths end.
    inline std::string fn_name(UFunction* fn)
    {
        if (!fn) return "?";
        auto* b = reinterpret_cast<UObjectBase*>(fn);
        return name_of(b->GetOuterPrivate()) + ":" + name_of(reinterpret_cast<UObject*>(fn));
    }

    // The first parameter, a name, of a native function about to run. Called
    // through ProcessEvent it lies at the start of the frame's variables. A
    // blueprint's call hands over its own frame, with the script standing at
    // the parameter: a name written there (how blueprints give a trigger) or
    // a variable. Anything else (a call inside the call) is not read.
    inline bool name_param(UFunction* self, FFrame& frame, uint32_t (&out)[2])
    {
        const uint8_t* code = frame.Code();
        if (!code || frame.Node() == self)
        {
            if (!frame.Locals()) return false;
            std::memcpy(out, frame.Locals(), sizeof out);
            return true;
        }
        constexpr uint8_t LOCAL = 0x00, INSTANCE = 0x01, NAME = 0x21; // EExprToken
        if (*code == NAME)
        {
            // FScriptName: comparison index, display index, number.
            std::memcpy(&out[0], code + 1, 4);
            std::memcpy(&out[1], code + 9, 4);
            return true;
        }
        if (*code != LOCAL && *code != INSTANCE) return false;
        FProperty* p = nullptr;
        std::memcpy(&p, code + 1, sizeof p);
        const uint8_t* base = *code == LOCAL ? frame.Locals() : reinterpret_cast<const uint8_t*>(frame.Object());
        if (!p || !base) return false;
        std::memcpy(out, base + p->GetOffset_Internal(), sizeof out);
        return true;
    }

    inline void named(State& s, NameHook& hook, UFunction* self, UObject* o, FFrame& frame)
    {
        const int32_t id = hook.id.load(std::memory_order_relaxed);
        uint32_t raw[2]{};
        if (id == 0 || !o || !name_param(self, frame, raw)) return;
        NameEvent e;
        e.id = id;
        e.obj.hold(o); // before the lock, as in called()
        try
        {
            e.name = narrow(reinterpret_cast<FName*>(raw)->ToString());
        }
        catch (...)
        {
            return;
        }
        std::lock_guard lock{s.mu};
        if (s.names.size() >= NAMES_MAX)
        {
            s.names.pop_front();
            ++s.namesLost;
        }
        s.names.push_back(std::move(e));
    }

    // The return addresses above this call, each as module+offset.
    inline void native_callers(std::string& out)
    {
        void* frames[NATIVE_FRAMES];
        const USHORT n = CaptureStackBackTrace(1, NATIVE_FRAMES, frames, nullptr);
        HMODULE last = nullptr;
        char mod[64] = "?";
        for (USHORT i = 0; i < n; ++i)
        {
            HMODULE m = nullptr;
            if (!GetModuleHandleExW(GET_MODULE_HANDLE_EX_FLAG_FROM_ADDRESS | GET_MODULE_HANDLE_EX_FLAG_UNCHANGED_REFCOUNT,
                                    static_cast<LPCWSTR>(frames[i]), &m) || !m)
                continue;
            if (m != last)
            {
                last = m;
                wchar_t path[MAX_PATH];
                const DWORD len = GetModuleFileNameW(m, path, MAX_PATH);
                const wchar_t* base = path;
                for (DWORD k = 0; k < len; ++k)
                    if (path[k] == L'\\' || path[k] == L'/') base = path + k + 1;
                size_t k = 0;
                for (; base[k] && base[k] != L'.' && k + 1 < sizeof mod; ++k) mod[k] = base[k] < 0x7F ? static_cast<char>(base[k]) : '?';
                mod[k] = 0;
            }
            char one[96];
            std::snprintf(one, sizeof one, "%s%s+%llX", out.empty() ? "" : " ", mod,
                          static_cast<unsigned long long>(reinterpret_cast<uintptr_t>(frames[i]) - reinterpret_cast<uintptr_t>(m)));
            out += one;
        }
    }

    inline void ended(State& s, AActor* a, int reason)
    {
        if (s.watchCount.load(std::memory_order_relaxed) == 0 || !a) return;
        int64_t tag;
        {
            std::lock_guard lock{s.mu};
            const auto it = s.watched.find(a);
            if (it == s.watched.end()) return;
            tag = it->second;
            s.watched.erase(it);
            s.watchCount = s.watched.size();
        }
        // Only for a watched actor, and outside the lock: names are read from the game.
        std::string text;
        const Stack& t = stack();
        if (t.gen == s.gen.load(std::memory_order_relaxed))
            for (int i = (t.depth < STACK ? t.depth : STACK) - 1; i >= 0; --i)
            {
                if (!text.empty()) text += " < ";
                UObject* o = t.f[i].obj;
                text += (o ? name_of(reinterpret_cast<UObject*>(static_cast<UObjectBase*>(o)->GetClassPrivate())) : std::string("?")) + "." +
                        fn_name(t.f[i].fn);
            }
        if (text.empty()) text = s.trace.load() > 0 ? "no script call running" : "script calls not kept";
        text += " | ";
        std::string native;
        native_callers(native);
        text += native;
        std::lock_guard lock{s.mu};
        if (s.ended.size() >= ENDED_MAX) s.ended.pop_front();
        s.ended.push_back(Ended{tag, reason, std::move(text)});
    }

    inline bool start()
    {
        auto& s = state();
        if (s.tried) return s.on;
        s.tried = true;
        try
        {
            if (!RC::UE4SSRuntime::IsProcessEventAvailable()) return false;
            using Data = Hook::TCallbackIterationData<void>;
            s.ids.push_back(Hook::RegisterProcessEventPreCallback(
                [](Data&, UObject* o, UFunction* fn, void*) {
                    auto& st = state();
                    bump(st.peCalls);
                    if (st.trace.load(std::memory_order_relaxed) >= 1) push(st, o, fn);
                },
                Hook::FCallbackOptions{}));
            s.ids.push_back(Hook::RegisterProcessEventPostCallback(
                [](Data&, UObject* o, UFunction* fn, void*) {
                    auto& st = state();
                    if (st.trace.load(std::memory_order_relaxed) >= 1) pop(st, fn);
                    called(st, o, fn);
                },
                Hook::FCallbackOptions{}));
            s.ids.push_back(Hook::RegisterProcessLocalScriptFunctionPreCallback(
                [](Data&, UObject* o, FFrame& frame, void*) {
                    auto& st = state();
                    bump(st.scriptCalls);
                    if (st.trace.load(std::memory_order_relaxed) >= 2) push(st, o, frame.Node());
                },
                Hook::FCallbackOptions{}));
            s.ids.push_back(Hook::RegisterProcessLocalScriptFunctionPostCallback(
                [](Data&, UObject* o, FFrame& frame, void*) {
                    auto& st = state();
                    const bool wanted = st.fnCount.load(std::memory_order_relaxed) > 0 || st.recording.load(std::memory_order_relaxed);
                    const bool traced = st.trace.load(std::memory_order_relaxed) >= 2;
                    if (!wanted && !traced) return;
                    UFunction* fn = frame.Node();
                    if (traced) pop(st, fn);
                    if (wanted) called(st, o, fn);
                },
                Hook::FCallbackOptions{}));
            s.ids.push_back(Hook::RegisterEndPlayPreCallback(
                [](Data&, AActor* a, EEndPlayReason reason) { ended(state(), a, static_cast<int>(reason) & 0xFF); },
                Hook::FCallbackOptions{}));
            s.on = true;
        }
        catch (...)
        {
            s.on = false;
        }
        return s.on;
    }

    // Before the DLL goes: the game would call into freed code.
    inline void stop()
    {
        auto& s = state();
        for (const uint64_t id : s.ids)
        {
            try { Hook::UnregisterCallback(id); }
            catch (...) {}
        }
        s.ids.clear();
        for (auto& [fn, hook] : s.nameHooks)
        {
            hook->id = 0;
            if (hook->fn.get() != reinterpret_cast<UObject*>(fn)) continue;
            try { fn->UnregisterHook(hook->handle); }
            catch (...) {}
        }
        s.nameHooks.clear();
        s.on = false;
        s.tried = false;
    }

    // A new start of the Lua mod: what it asked for was for the one before.
    inline void reset()
    {
        auto& s = state();
        if (!s.on) s.tried = false; // UE4SS may have its hooks by now
        s.trace = 0;
        s.gen.fetch_add(1);
        s.recording = false;
        std::lock_guard lock{s.mu};
        s.fnCount = 0;
        for (auto& f : s.fns) f.fn = 0, f.id = 0;
        s.watched.clear();
        s.watchCount = 0;
        s.ended.clear();
        s.head = s.tail = 0;
        s.counts.clear();
        for (auto& [fn, hook] : s.nameHooks) hook->id = 0;
        s.names.clear();
        s.namesLost = 0;
    }

    inline int lua_hooks(const RC::Lua& lua)
    {
        lua.set_bool(start());
        return 1;
    }

    inline int watch_end(const RC::Lua& lua)
    {
        auto& s = state();
        const int64_t address = lua.is_integer() ? lua.get_integer() : 0;
        const int64_t tag = lua.is_integer() ? lua.get_integer() : 0;
        if (!s.on || address < 0x10000)
        {
            lua.set_bool(false);
            return 1;
        }
        std::lock_guard lock{s.mu};
        s.watched[reinterpret_cast<const void*>(address)] = tag;
        s.watchCount = s.watched.size();
        lua.set_bool(true);
        return 1;
    }

    inline int unwatch_end(const RC::Lua& lua)
    {
        auto& s = state();
        const int64_t address = lua.is_integer() ? lua.get_integer() : 0;
        // With the tag: only that watch. An actor that ended unheard leaves
        // its entry, a new actor at the same address takes it over, and the
        // old one's late unwatch must not end the new one's watch.
        const bool tagged = lua.is_integer();
        const int64_t tag = tagged ? lua.get_integer() : 0;
        std::lock_guard lock{s.mu};
        const auto it = s.watched.find(reinterpret_cast<const void*>(address));
        if (it != s.watched.end() && (!tagged || it->second == tag)) s.watched.erase(it);
        s.watchCount = s.watched.size();
        return 0;
    }

    inline int lua_ended(const RC::Lua& lua)
    {
        auto& s = state();
        std::vector<Ended> got;
        {
            std::lock_guard lock{s.mu};
            while (!s.ended.empty() && got.size() < 4)
            {
                got.push_back(std::move(s.ended.front()));
                s.ended.pop_front();
            }
        }
        for (const auto& e : got)
        {
            lua.set_integer(e.tag);
            lua.set_integer(e.reason);
            lua.set_string(e.text.data(), e.text.size());
        }
        return static_cast<int>(got.size()) * 3;
    }

    inline int hook_fn(const RC::Lua& lua)
    {
        auto& s = state();
        const int64_t address = lua.is_integer() ? lua.get_integer() : 0;
        const int64_t id = lua.is_integer() ? lua.get_integer() : 0;
        bool ok = false;
        if (s.on && address >= 0x10000 && id > 0 && id <= 0x7FFFFFFF)
        {
            std::lock_guard lock{s.mu};
            const auto key = static_cast<uintptr_t>(address);
            for (size_t i = slot_of(key), n = 0; n < FN_SLOTS; i = (i + 1) & (FN_SLOTS - 1), ++n)
            {
                const uintptr_t at = s.fns[i].fn.load();
                if (at == key)
                {
                    s.fns[i].id = static_cast<int32_t>(id);
                    ok = true;
                    break;
                }
                if (at == 0)
                {
                    if (s.fnCount.load() >= static_cast<int>(FN_SLOTS / 2)) break;
                    // The id first: a reader that sees the function sees its id.
                    s.fns[i].id = static_cast<int32_t>(id);
                    s.fns[i].fn.store(key, std::memory_order_release);
                    s.fnCount.fetch_add(1);
                    ok = true;
                    break;
                }
            }
        }
        lua.set_bool(ok);
        return 1;
    }

    inline int fn_events(const RC::Lua& lua)
    {
        auto& s = state();
        int32_t ids[6];
        UObject* objs[6];
        int n = 0;
        uint64_t lost;
        {
            std::lock_guard lock{s.mu};
            while (s.tail < s.head && n < 6)
            {
                FnEvent& e = s.ring[s.tail % RING];
                ++s.tail;
                UObject* o = e.obj.get();
                if (!o) continue;
                ids[n] = e.id;
                objs[n] = o;
                ++n;
            }
            lost = s.lost.exchange(0);
        }
        lua.set_integer(static_cast<int64_t>(lost));
        for (int i = 0; i < n; ++i)
        {
            lua.set_integer(ids[i]);
            RC::LuaType::auto_construct_object(lua, objs[i]);
        }
        return 1 + n * 2;
    }

    inline int hook_name(const RC::Lua& lua)
    {
        auto& s = state();
        const int64_t address = lua.is_integer() ? lua.get_integer() : 0;
        const int64_t id = lua.is_integer() ? lua.get_integer() : 0;
        bool ok = false;
        if (s.on && address >= 0x10000 && id > 0 && id <= 0x7FFFFFFF)
        {
            auto* fn = reinterpret_cast<UFunction*>(address);
            const auto it = s.nameHooks.find(fn);
            if (it != s.nameHooks.end())
            {
                it->second->id = static_cast<int32_t>(id);
                ok = true;
            }
            else
            {
                auto hook = std::make_unique<NameHook>();
                NameHook* h = hook.get();
                h->fn.hold(reinterpret_cast<UObject*>(fn));
                h->id = static_cast<int32_t>(id);
                try
                {
                    h->handle = fn->RegisterPreHook(
                        [h, fn](UnrealScriptFunctionCallableContext& c, void*) { named(state(), *h, fn, c.Context, c.TheStack); }, nullptr);
                    s.nameHooks.emplace(fn, std::move(hook));
                    ok = true;
                }
                catch (...)
                {
                }
            }
        }
        lua.set_bool(ok);
        return 1;
    }

    inline int name_events(const RC::Lua& lua)
    {
        auto& s = state();
        std::vector<std::pair<NameEvent, UObject*>> got;
        uint64_t lost;
        {
            std::lock_guard lock{s.mu};
            while (!s.names.empty() && got.size() < 6)
            {
                if (UObject* o = s.names.front().obj.get()) got.emplace_back(std::move(s.names.front()), o);
                s.names.pop_front();
            }
            lost = s.namesLost;
            s.namesLost = 0;
        }
        lua.set_integer(static_cast<int64_t>(lost));
        for (const auto& [e, o] : got)
        {
            lua.set_integer(e.id);
            RC::LuaType::auto_construct_object(lua, o);
            lua.set_string(e.name.data(), e.name.size());
        }
        return 1 + static_cast<int>(got.size()) * 3;
    }

    inline int lua_trace(const RC::Lua& lua)
    {
        auto& s = state();
        const int64_t level = lua.is_integer() ? lua.get_integer() : 0;
        s.trace = level < 0 ? 0 : level > 2 ? 2 : static_cast<int>(level);
        s.gen.fetch_add(1);
        return 0;
    }

    inline int lua_record(const RC::Lua& lua)
    {
        auto& s = state();
        const bool on = lua.get_bool();
        std::lock_guard lock{s.mu};
        if (on) s.counts.clear();
        s.recording = on && s.on;
        return 0;
    }

    inline int lua_recorded(const RC::Lua& lua)
    {
        auto& s = state();
        const int64_t most = lua.is_integer() ? lua.get_integer() : 3;
        std::vector<std::pair<UFunction*, uint32_t>> rare;
        {
            std::lock_guard lock{s.mu};
            for (const auto& [fn, n] : s.counts)
                if (static_cast<int64_t>(n) <= most) rare.emplace_back(fn, n);
        }
        std::string out;
        for (const auto& [fn, n] : rare)
        {
            // Only functions that still live: the name is read from the object.
            coopsync::objects::Weak w;
            w.hold(reinterpret_cast<UObject*>(fn));
            if (w.get() != reinterpret_cast<UObject*>(fn)) continue;
            out += std::to_string(n) + " " + fn_name(fn) + "\n";
            if (out.size() > 60000) break;
        }
        lua.set_string(out.data(), out.size());
        return 1;
    }

    inline int lua_stats(const RC::Lua& lua)
    {
        auto& s = state();
        lua.set_integer(static_cast<int64_t>(s.peCalls.load()));
        lua.set_integer(static_cast<int64_t>(s.scriptCalls.load()));
        lua.set_integer(static_cast<int64_t>(s.events.load()));
        lua.set_integer(static_cast<int64_t>(s.lost.load()));
        return 4;
    }

    inline void register_all(const RC::Lua& lua)
    {
        lua.register_function("CoopNativeHooks", &lua_hooks);
        lua.register_function("CoopNativeWatchEnd", &watch_end);
        lua.register_function("CoopNativeUnwatchEnd", &unwatch_end);
        lua.register_function("CoopNativeEnded", &lua_ended);
        lua.register_function("CoopNativeHookFn", &hook_fn);
        lua.register_function("CoopNativeFnEvents", &fn_events);
        lua.register_function("CoopNativeHookName", &hook_name);
        lua.register_function("CoopNativeNameEvents", &name_events);
        lua.register_function("CoopNativeTrace", &lua_trace);
        lua.register_function("CoopNativeRecord", &lua_record);
        lua.register_function("CoopNativeRecorded", &lua_recorded);
        lua.register_function("CoopNativeHookStats", &lua_stats);
    }
} // namespace coopsync::hooks
