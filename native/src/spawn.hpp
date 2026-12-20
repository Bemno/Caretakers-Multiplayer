// An actor made in one step (docs/native-plan.md, step 3): the game's own
// deferred spawn, with the actor's settings changed before it begins play.
//
//   CoopNativeSpawn(statics, context, class, x, y, z, pitch, yaw, roll, settings)
//       -> the actor (UE4SS' own UObject), or nil and a reason
//     statics:  address of /Script/Engine.Default__GameplayStatics
//     context:  address of an object of the world to spawn in
//     class:    address of the actor's class
//     settings: "Name:u8=3;Name:f32=0" - properties of the new actor, set
//               after it is constructed and before its components start and
//               BeginPlay runs. u8: a byte or an enum of one byte (never a
//               bool: those may share their byte); f32: a float. When one
//               property is missing or of another size, none is set: the
//               actor is made as the game sets it, and the second answer
//               is "settings".
//
// A copy summoned with the console command began play where the player
// stood, with its AI and life span as the game sets them, and Lua changed it
// half a second later: by then the game had already ended some copies
// (2026-12-14, 76 of 116 at two guests). Here the copy begins play at its
// place with its settings in.
//
// The parameter blocks are read by name from the game's own two functions at
// first use; anything not as expected (a size, a missing name) and the spawn
// is refused: the caller then does what it did before.
#pragma once

#include <array>
#include <cmath>
#include <cstdint>
#include <cstdlib>
#include <cstring>
#include <string>
#include <vector>

#include "objects.hpp"
#include "ue4ss_abi.hpp"

namespace coopsync::spawn
{
    using namespace RC::Unreal;

    constexpr size_t PARMS_MAX = 512;
    constexpr int TRANSFORM = 0x60; // FTransform: a quaternion, then translation and scale at 0x20 and 0x40
    constexpr unsigned char ALWAYS_SPAWN = 1;       // ESpawnActorCollisionHandlingMethod::AlwaysSpawn
    constexpr unsigned char MULTIPLY_WITH_ROOT = 1; // ESpawnActorScaleMethod, the game's own default

    struct Layout
    {
        coopsync::objects::Weak fn;
        bool ok = false;
        int size = 0;
        int context = -1, cls = -1, transform = -1, collision = -1, owner = -1, scale = -1, actor = -1, result = -1;
    };

    struct State
    {
        coopsync::objects::Weak statics;
        Layout begin, finish;
    };

    inline State& state()
    {
        static State s;
        return s;
    }

    inline bool read(UObject* statics, const wchar_t* name, Layout& out)
    {
        out = Layout{};
        UFunction* fn = statics->GetFunctionByNameInChain(name);
        if (!fn) return false;
        out.fn.hold(fn);
        out.size = fn->GetParmsSize();
        if (out.size <= 0 || out.size > static_cast<int>(PARMS_MAX)) return false;
        bool sizes = true;
        for (FField* f = fn->GetChildProperties(); f; f = coopsync_access::Fields::next(f))
        {
            auto* p = static_cast<FProperty*>(f);
            const auto n = f->GetName();
            const int at = p->GetOffset_Internal(), size = p->GetElementSize();
            if (at < 0 || at + size > out.size) return false;
            if (n == L"WorldContextObject") out.context = at, sizes = sizes && size == 8;
            else if (n == L"ActorClass") out.cls = at, sizes = sizes && size == 8;
            else if (n == L"SpawnTransform") out.transform = at, sizes = sizes && size == TRANSFORM;
            else if (n == L"CollisionHandlingOverride") out.collision = at, sizes = sizes && size == 1;
            else if (n == L"Owner") out.owner = at, sizes = sizes && size == 8;
            else if (n == L"TransformScaleMethod") out.scale = at, sizes = sizes && size == 1;
            else if (n == L"Actor") out.actor = at, sizes = sizes && size == 8;
            else if (n == L"ReturnValue") out.result = at, sizes = sizes && size == 8;
            else return false; // a parameter this code does not know
        }
        out.ok = sizes && out.transform >= 0 && out.result >= 0;
        return out.ok;
    }

    inline bool layouts(UObject* statics)
    {
        auto& s = state();
        if (s.statics.get() == statics && s.begin.fn.get() && s.finish.fn.get()) return s.begin.ok && s.finish.ok;
        s.statics = coopsync::objects::Weak{};
        s.statics.hold(statics);
        const bool a = read(statics, L"BeginDeferredActorSpawnFromClass", s.begin);
        const bool b = read(statics, L"FinishSpawningActor", s.finish);
        s.begin.ok = a && s.begin.context >= 0 && s.begin.cls >= 0 && s.begin.collision >= 0;
        s.finish.ok = b && s.finish.actor >= 0;
        return s.begin.ok && s.finish.ok;
    }

    // FRotator (degrees) to FQuat, as the engine's FRotator::Quaternion.
    inline void quat(double pitch, double yaw, double roll, double out[4])
    {
        constexpr double HALF = 3.14159265358979323846 / 360.0;
        const double p = std::fmod(pitch, 360.0) * HALF, y = std::fmod(yaw, 360.0) * HALF, r = std::fmod(roll, 360.0) * HALF;
        const double sp = std::sin(p), cp = std::cos(p), sy = std::sin(y), cy = std::cos(y), sr = std::sin(r), cr = std::cos(r);
        out[0] = cr * sp * sy - sr * cp * cy;
        out[1] = -cr * sp * cy - sr * cp * sy;
        out[2] = cr * cp * sy - sr * sp * cy;
        out[3] = cr * cp * cy + sr * sp * sy;
    }

    inline void transform(unsigned char* at, const double v[6])
    {
        double t[12]{};
        quat(v[3], v[4], v[5], t);
        t[4] = v[0], t[5] = v[1], t[6] = v[2];
        t[8] = t[9] = t[10] = 1.0;
        std::memcpy(at, t, sizeof t);
    }

    struct Setting
    {
        std::wstring name;
        int size = 0;     // 1 or 4
        double value = 0;
        int offset = -1;
    };

    // "Name:u8=3;Name:f32=0"; false when it is not that.
    inline bool parse(std::string_view text, std::vector<Setting>& out)
    {
        size_t i = 0;
        while (i < text.size())
        {
            size_t end = text.find(';', i);
            if (end == std::string_view::npos) end = text.size();
            const std::string_view one = text.substr(i, end - i);
            i = end + 1;
            if (one.empty()) continue;
            const size_t colon = one.find(':'), eq = one.find('=');
            if (colon == std::string_view::npos || eq == std::string_view::npos || colon == 0 || eq < colon) return false;
            Setting s;
            for (const char c : one.substr(0, colon))
            {
                const bool ok = (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '_';
                if (!ok) return false;
                s.name.push_back(static_cast<wchar_t>(c));
            }
            const std::string_view kind = one.substr(colon + 1, eq - colon - 1);
            if (kind == "u8") s.size = 1;
            else if (kind == "f32") s.size = 4;
            else return false;
            const std::string value(one.substr(eq + 1));
            char* stop = nullptr;
            s.value = std::strtod(value.c_str(), &stop);
            if (stop == value.c_str() || *stop) return false;
            if (s.size == 1 && (s.value < 0 || s.value > 255 || s.value != std::floor(s.value))) return false;
            out.push_back(std::move(s));
        }
        return true;
    }

    inline int fail(const RC::Lua& lua, const char* why)
    {
        lua.set_nil();
        lua.set_string(why, std::strlen(why));
        return 2;
    }

    inline int spawn(const RC::Lua& lua)
    {
        int64_t address[3];
        for (int64_t& a : address) a = lua.is_integer() ? lua.get_integer() : 0;
        double v[6]{};
        for (double& x : v) x = lua.is_number() ? lua.get_number() : 0.0;
        const std::string text = lua.is_string() ? std::string(lua.get_string()) : std::string();
        for (const double x : v)
            if (!std::isfinite(x)) return fail(lua, "a place that is not a number");

        // Each address must be an object the game lists now.
        UObject* objs[3];
        for (int i = 0; i < 3; ++i)
        {
            if (address[i] < 0x10000) return fail(lua, "an address is missing");
            coopsync::objects::Weak w;
            w.hold(reinterpret_cast<const UObject*>(address[i]));
            objs[i] = w.get();
            if (objs[i] != reinterpret_cast<UObject*>(address[i])) return fail(lua, "an object is gone");
        }
        UObject* statics = objs[0];
        if (!layouts(statics)) return fail(lua, "the game's spawn functions are not as expected");
        std::vector<Setting> settings;
        if (!parse(text, settings)) return fail(lua, "settings not understood");

        auto& s = state();
        auto* begin = static_cast<UFunction*>(s.begin.fn.get());
        auto* finish = static_cast<UFunction*>(s.finish.fn.get());
        if (!begin || !finish) return fail(lua, "the game's spawn functions are gone");

        // On the stack: the game may call into Lua, and Lua here again.
        alignas(16) std::array<unsigned char, PARMS_MAX> p;
        std::memset(p.data(), 0, static_cast<size_t>(s.begin.size));
        std::memcpy(p.data() + s.begin.context, &objs[1], 8);
        std::memcpy(p.data() + s.begin.cls, &objs[2], 8);
        transform(p.data() + s.begin.transform, v);
        p[static_cast<size_t>(s.begin.collision)] = ALWAYS_SPAWN;
        if (s.begin.scale >= 0) p[static_cast<size_t>(s.begin.scale)] = MULTIPLY_WITH_ROOT;
        statics->ProcessEvent(begin, p.data());
        UObject* actor = nullptr;
        std::memcpy(&actor, p.data() + s.begin.result, 8);
        if (!actor) return fail(lua, "the game made no actor");

        // The settings: all checked first, then all written. The actor is
        // finished either way: one left unfinished would stay in the world.
        bool fits = true;
        try
        {
            for (auto& set : settings)
            {
                FProperty* prop = actor->GetPropertyByNameInChain(set.name.c_str());
                if (!prop || prop->GetElementSize() != set.size || prop->GetOffset_Internal() <= 0) fits = false;
                else set.offset = prop->GetOffset_Internal();
            }
        }
        catch (...)
        {
            // Still finished below: thrown out of here the actor stayed begun.
            fits = false;
        }
        if (fits)
            for (const auto& set : settings)
            {
                auto* at = reinterpret_cast<unsigned char*>(actor) + set.offset;
                if (set.size == 1) *at = static_cast<unsigned char>(set.value);
                else
                {
                    const float f = static_cast<float>(set.value);
                    std::memcpy(at, &f, 4);
                }
            }

        std::memset(p.data(), 0, static_cast<size_t>(s.finish.size));
        std::memcpy(p.data() + s.finish.actor, &actor, 8);
        transform(p.data() + s.finish.transform, v);
        if (s.finish.scale >= 0) p[static_cast<size_t>(s.finish.scale)] = MULTIPLY_WITH_ROOT;
        coopsync::objects::Weak made;
        made.hold(actor);
        statics->ProcessEvent(finish, p.data());
        actor = made.get();
        if (!actor) return fail(lua, "the actor was gone when it had begun play");
        RC::LuaType::auto_construct_object(lua, actor);
        if (fits) lua.set_nil();
        else lua.set_string("settings", 8); // made, but as the game sets it
        return 2;
    }

    inline void reset()
    {
        state() = State{};
    }

    inline void register_all(const RC::Lua& lua)
    {
        lua.register_function("CoopNativeSpawn", &spawn);
    }
} // namespace coopsync::spawn
