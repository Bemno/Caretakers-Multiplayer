// A placed thing moved between games by the game's own save code
// (VoyagePersistentSubsystem), with no list of its kinds: what the game would
// write to the save for it is read here as bytes, sent, and given to the same
// thing made in the other game.
//
//   CoopNativeSaveBytes(subsystem, component)        -> bytes, or nil and a reason
//     subsystem: address of the world's VoyagePersistentSubsystem
//     component: address of the thing's VoyagePersistentActorComponent
//     The game's GetPersistentData (an FPersistentWorldActor, the save's
//     record of one actor) and then its GetPersistentDataAsByteArray. A thing
//     placed since the last save has none yet: the save's own SerializeActor
//     writes it first.
//
//   CoopNativeApplyProps(subsystem, actor, hex)      -> true/false, or nil and a reason
//     The record's saved properties (its ByteData: what the game's
//     SerializeSaveGameProperties wrote, a mounted cable's points and ends),
//     taken from the record's bytes, given to an actor made of the record's
//     class: the game's DeserializeSaveGameProperties. Done before the
//     restore below.
//
//   CoopNativeRestore(subsystem, actor, id)          -> true/false, or nil and a reason
//     The game's RestoreActorState with an empty record that carries only
//     id, the thing's save id in this game: the actor builds itself from the
//     properties given before (a mounted cable its sections and clamps). Not
//     the sender's record: that holds its place, parent and parts in the
//     sender's world. What worked live (2026-12-17) was this, an empty record:
//     the record reached the DLL only up to its first zero byte then.
//
// Tested live (user's game, 2026-12-17): a mounted cable made of its class at
// its place on the boat (SpawnRuntimeActorFromClass, from Lua), then these
// two, is the cable again, with its clamps, connected, and saved. Made from the
// record itself (SpawnRuntimeActorFromData) nothing ever appeared, and the
// restore without the properties built nothing: neither is used.
//
// A record goes into the DLL as hex (two lowercase digits a byte): UE4SS hands
// a Lua string over only up to its first zero byte (ue4ss_abi.hpp), and a
// record has many. Read live 2026-12-17: the properties of a fuel cable were
// not found in what came through. Out of the DLL bytes go as they are.
//
// The record holds maps and arrays: it is made by the struct's own
// InitializeStruct and taken apart by its DestroyStruct, and the byte arrays
// the game fills are freed with the game's FMemory. Every parameter block is
// read by name from the game's own functions at first use and checked against
// the record's size; anything not as expected and the call is refused: the
// Lua side then sends nothing.
// User 2026-12-17: the mounted power cable of Update 8 laid by a guest was
// never seen by the host. It is no cable of the kind power.lua knows
// (ModulesConnectCable); the next new kind should come over without a new mod.
#pragma once

#include <cstdint>
#include <cstdlib>
#include <cstring>
#include <cwchar>
#include <initializer_list>
#include <malloc.h>
#include <string>

#include "objects.hpp"
#include "ue4ss_abi.hpp"

namespace coopsync::persist
{
    using namespace RC::Unreal;

    constexpr int PARMS_MAX = 4096;
    constexpr size_t BYTES_MAX = 4 * 1024 * 1024; // a record larger than this is no single placed thing
    constexpr const wchar_t* RECORD_STRUCT = L"/Script/Voyage.PersistentWorldActor";

    // TArray as the engine lays it out.
    struct RawArray
    {
        unsigned char* data;
        int32_t num;
        int32_t max;
    };
    static_assert(sizeof(RawArray) == 16);

    struct Param
    {
        const wchar_t* name;
        int size; // 0: the record's size
        int at = -1;
    };

    struct Fn
    {
        coopsync::objects::Weak fn;
        bool tried = false, ok = false;
        int size = 0;
        Param p[5]{};
        int n = 0;
    };

    struct State
    {
        coopsync::objects::Weak sub, record;
        int recordSize = 0, idAt = -1;
        Fn get, toBytes, props, restore, serialize;
    };

    inline State& state()
    {
        static State s;
        return s;
    }

    inline int at(const Fn& f, const wchar_t* name)
    {
        for (int i = 0; i < f.n; ++i)
            if (std::wcscmp(f.p[i].name, name) == 0) return f.p[i].at;
        return -1;
    }

    // The function's parameters must be exactly these, of these sizes.
    inline bool read(UObject* sub, const wchar_t* fname, Fn& f, std::initializer_list<Param> want)
    {
        const auto& s = state();
        f = Fn{};
        f.tried = true;
        UFunction* fn = sub->GetFunctionByNameInChain(fname);
        if (!fn) return false;
        f.fn.hold(fn);
        f.size = fn->GetParmsSize();
        if (f.size <= 0 || f.size > PARMS_MAX) return false;
        for (const auto& w : want) f.p[f.n++] = w;
        int seen = 0;
        for (FField* fd = fn->GetChildProperties(); fd; fd = coopsync_access::Fields::next(fd))
        {
            auto* prop = static_cast<FProperty*>(fd);
            const auto name = fd->GetName();
            const int off = prop->GetOffset_Internal(), size = prop->GetElementSize();
            bool known = false;
            for (int i = 0; i < f.n; ++i)
            {
                if (name != f.p[i].name) continue;
                const int want_size = f.p[i].size == 0 ? s.recordSize : f.p[i].size;
                if (size != want_size || off < 0 || off + size > f.size || f.p[i].at >= 0) return false;
                f.p[i].at = off;
                known = true;
                ++seen;
            }
            if (!known) return false; // a parameter this code does not know
        }
        f.ok = seen == f.n;
        return f.ok;
    }

    // The record's struct and the save functions, read once per subsystem.
    inline const char* layouts(UObject* sub)
    {
        auto& s = state();
        if (s.sub.get() == sub && s.get.tried) return s.get.ok && s.toBytes.ok && s.props.ok && s.restore.ok ? nullptr : "the game's save functions are not as expected";
        s = State{};
        s.sub.hold(sub);
        auto* record = static_cast<UStruct*>(FUObjectHashTables::StaticFindObjectByPath(nullptr, RECORD_STRUCT, false, true));
        if (!record) return "the game's save record is not there";
        s.record.hold(record);
        s.recordSize = record->GetStructureSize();
        if (s.recordSize <= 8 || s.recordSize > PARMS_MAX / 2) return "the game's save record is not as expected";
        // The record's save id: a uint64 of that name.
        for (FField* fd = record->GetChildProperties(); fd; fd = coopsync_access::Fields::next(fd))
        {
            auto* prop = static_cast<FProperty*>(fd);
            const int off = prop->GetOffset_Internal(), size = prop->GetElementSize();
            if (off < 0 || off + size > s.recordSize) continue;
            if (fd->GetName() == L"persistentId" && size == 8) s.idAt = off;
        }
        read(sub, L"GetPersistentData", s.get, {{L"InComponent", 8}, {L"OutPersistentData", 0}, {L"ReturnValue", 1}});
        read(sub, L"GetPersistentDataAsByteArray", s.toBytes, {{L"PersistentData", 0}, {L"OutArray", 16}, {L"ReturnValue", 1}});
        read(sub, L"DeserializeSaveGameProperties", s.props, {{L"InObject", 8}, {L"InBuffer", 16}, {L"ReturnValue", 1}});
        read(sub, L"RestoreActorState", s.restore, {{L"Owner", 8}, {L"PersistentData", 0}, {L"ReturnValue", 1}});
        // InActor and a bool ReturnValue (read in the game, 2026-12-17: the
        // header dump shows no return type, and with only InActor asked for
        // the call was refused and no record written).
        read(sub, L"SerializeActor", s.serialize, {{L"InActor", 8}, {L"ReturnValue", 1}});
        if (!(s.get.ok && s.toBytes.ok && s.props.ok && s.restore.ok)) return "the game's save functions are not as expected";
        return nullptr;
    }

    // A parameter block with every struct in it made by its own InitializeStruct,
    // and taken apart again when it goes.
    class Block
    {
      public:
        explicit Block(int size) : size_(size)
        {
            mem_ = static_cast<unsigned char*>(_aligned_malloc(static_cast<size_t>(size), 16));
            if (mem_) std::memset(mem_, 0, static_cast<size_t>(size));
        }
        ~Block()
        {
            for (int i = 0; i < n_; ++i)
                if (made_[i].st) made_[i].st->DestroyStruct(mem_ + made_[i].at, 1);
            for (int i = 0; i < arrays_; ++i)
            {
                auto* a = reinterpret_cast<RawArray*>(mem_ + array_[i]);
                if (a->data) FMemory::Free(a->data);
                a->data = nullptr;
            }
            _aligned_free(mem_);
        }
        Block(const Block&) = delete;
        Block& operator=(const Block&) = delete;

        unsigned char* get() const { return mem_; }
        bool ok() const { return mem_ != nullptr; }
        void init(UStruct* st, int at)
        {
            st->InitializeStruct(mem_ + at, 1);
            made_[n_++] = {st, at};
        }
        // A byte array of this block: freed with the game's allocator.
        void array(int at) { array_[arrays_++] = at; }

      private:
        struct Made
        {
            UStruct* st;
            int at;
        };
        unsigned char* mem_ = nullptr;
        int size_ = 0;
        Made made_[4]{};
        int n_ = 0;
        int array_[2]{};
        int arrays_ = 0;
    };

    inline int fail(const RC::Lua& lua, const char* why)
    {
        lua.set_nil();
        lua.set_string(why, std::strlen(why));
        return 2;
    }

    // Bytes from Lua's hex, or false for anything that is not hex.
    inline bool unhex(const std::string_view text, std::string& out)
    {
        out.clear();
        if (text.size() % 2 != 0 || text.size() / 2 > BYTES_MAX) return false;
        auto digit = [](char c) -> int {
            if (c >= '0' && c <= '9') return c - '0';
            if (c >= 'a' && c <= 'f') return c - 'a' + 10;
            return -1;
        };
        out.resize(text.size() / 2);
        for (size_t i = 0; i < out.size(); ++i)
        {
            const int hi = digit(text[2 * i]), lo = digit(text[2 * i + 1]);
            if (hi < 0 || lo < 0) return false;
            out[i] = static_cast<char>(hi * 16 + lo);
        }
        return true;
    }

    // An address from Lua that is an object the game lists now, else null.
    inline UObject* object(int64_t address)
    {
        if (address < 0x10000) return nullptr;
        coopsync::objects::Weak w;
        w.hold(reinterpret_cast<const UObject*>(address));
        UObject* o = w.get();
        return o == reinterpret_cast<UObject*>(address) ? o : nullptr;
    }

    inline bool flag(const Block& b, int at) { return at >= 0 && b.get()[at] != 0; }

    // A record moved from one block to another. Unreal's containers may be
    // moved as plain bytes (the engine itself moves them so inside its
    // arrays); the empty record made at the target is taken apart first, and
    // the source is left a new empty one for its own block to take apart.
    inline void move(UStruct* record, unsigned char* to, unsigned char* from)
    {
        const auto size = static_cast<size_t>(state().recordSize);
        record->DestroyStruct(to, 1);
        std::memcpy(to, from, size);
        std::memset(from, 0, size);
        record->InitializeStruct(from, 1);
    }

    inline int save_bytes(const RC::Lua& lua)
    {
        const int64_t a = lua.is_integer() ? lua.get_integer() : 0;
        const int64_t c = lua.is_integer() ? lua.get_integer() : 0;
        UObject* sub = object(a);
        UObject* comp = object(c);
        if (!sub || !comp) return fail(lua, "an object is gone");
        if (const char* why = layouts(sub)) return fail(lua, why);
        auto& s = state();
        auto* record = static_cast<UStruct*>(s.record.get());
        auto* fGet = static_cast<UFunction*>(s.get.fn.get());
        auto* fBytes = static_cast<UFunction*>(s.toBytes.fn.get());
        if (!record || !fGet || !fBytes) return fail(lua, "the game's save functions are gone");

        Block get(s.get.size);
        if (!get.ok()) return fail(lua, "no memory");
        std::memcpy(get.get() + at(s.get, L"InComponent"), &comp, 8);
        get.init(record, at(s.get, L"OutPersistentData"));
        sub->ProcessEvent(fGet, get.get());
        // A thing placed since the last save has no record until the next
        // save writes it (a mounted cable just built: none two minutes later,
        // user's game 2026-12-17). The save's own call writes it now (0 ms).
        if (!flag(get, at(s.get, L"ReturnValue")) && s.serialize.ok)
        {
            auto* fSer = static_cast<UFunction*>(s.serialize.fn.get());
            UObject* owner = comp->GetOuterPrivate();
            if (fSer && owner && object(reinterpret_cast<int64_t>(owner)) == owner)
            {
                Block ser(s.serialize.size);
                if (ser.ok())
                {
                    std::memcpy(ser.get() + at(s.serialize, L"InActor"), &owner, 8);
                    sub->ProcessEvent(fSer, ser.get());
                    record->DestroyStruct(get.get() + at(s.get, L"OutPersistentData"), 1);
                    record->InitializeStruct(get.get() + at(s.get, L"OutPersistentData"), 1);
                    get.get()[at(s.get, L"ReturnValue")] = 0;
                    sub->ProcessEvent(fGet, get.get());
                }
            }
        }
        if (!flag(get, at(s.get, L"ReturnValue")))
            return fail(lua, s.serialize.ok ? "the game has no record for it" : "the game has no record for it (SerializeActor not as expected)");

        Block bytes(s.toBytes.size);
        if (!bytes.ok()) return fail(lua, "no memory");
        const int recAt = at(s.toBytes, L"PersistentData"), outAt = at(s.toBytes, L"OutArray");
        bytes.init(record, recAt);
        bytes.array(outAt);
        move(record, bytes.get() + recAt, get.get() + at(s.get, L"OutPersistentData"));
        sub->ProcessEvent(fBytes, bytes.get());
        if (!flag(bytes, at(s.toBytes, L"ReturnValue"))) return fail(lua, "the game could not write the record");
        const auto* arr = reinterpret_cast<const RawArray*>(bytes.get() + outAt);
        if (!arr->data || arr->num <= 0 || static_cast<size_t>(arr->num) > BYTES_MAX) return fail(lua, "the record is empty or too large");
        lua.set_string(reinterpret_cast<const char*>(arr->data), static_cast<size_t>(arr->num));
        return 1;
    }

    // Where the saved properties sit in the record's bytes. The game writes
    // them last, as a byte array (int32 count, then the bytes), followed only
    // by the record's uint16 version; its reader leaves them out of the
    // struct (tested 2026-12-17: ByteData came back empty), so they are taken
    // from the bytes. The longest array that ends there, or npos.
    inline size_t props_at(const std::string_view rec, size_t& count)
    {
        count = 0;
        if (rec.size() < 2 + 4 + 1) return std::string_view::npos;
        const size_t end = rec.size() - 2;
        for (size_t n = end - 4; n >= 1; --n)
        {
            int32_t len = 0;
            std::memcpy(&len, rec.data() + end - n - 4, 4);
            if (len == static_cast<int32_t>(n))
            {
                count = n;
                return end - n;
            }
        }
        return std::string_view::npos;
    }

    inline int apply_props(const RC::Lua& lua)
    {
        const int64_t a = lua.is_integer() ? lua.get_integer() : 0;
        const int64_t o = lua.is_integer() ? lua.get_integer() : 0;
        const std::string text = lua.is_string() ? std::string(lua.get_string()) : std::string();
        std::string bytes;
        if (!unhex(text, bytes)) return fail(lua, "the record is not hex");
        UObject* sub = object(a);
        UObject* actor = object(o);
        if (!sub || !actor) return fail(lua, "an object is gone");
        if (const char* why = layouts(sub)) return fail(lua, why);
        auto& s = state();
        auto* fProps = static_cast<UFunction*>(s.props.fn.get());
        if (!fProps) return fail(lua, "the game's save functions are gone");
        if (bytes.empty() || bytes.size() > BYTES_MAX) return fail(lua, "the record is empty or too large");
        size_t count = 0;
        const size_t at_ = props_at(bytes, count);
        if (at_ == std::string_view::npos) return fail(lua, "the record has no saved properties");

        // The call only reads the array: it points into our copy of the bytes.
        Block call(s.props.size);
        if (!call.ok()) return fail(lua, "no memory");
        RawArray arr{const_cast<unsigned char*>(reinterpret_cast<const unsigned char*>(bytes.data() + at_)),
                     static_cast<int32_t>(count), static_cast<int32_t>(count)};
        std::memcpy(call.get() + at(s.props, L"InObject"), &actor, 8);
        std::memcpy(call.get() + at(s.props, L"InBuffer"), &arr, sizeof(RawArray));
        sub->ProcessEvent(fProps, call.get());
        lua.set_bool(flag(call, at(s.props, L"ReturnValue")));
        return 1;
    }

    inline int restore(const RC::Lua& lua)
    {
        const int64_t a = lua.is_integer() ? lua.get_integer() : 0;
        const int64_t o = lua.is_integer() ? lua.get_integer() : 0;
        const int64_t id = lua.is_integer() ? lua.get_integer() : 0;
        UObject* sub = object(a);
        UObject* actor = object(o);
        if (id == 0) return fail(lua, "no save id");
        if (!sub || !actor) return fail(lua, "an object is gone");
        if (const char* why = layouts(sub)) return fail(lua, why);
        auto& s = state();
        auto* record = static_cast<UStruct*>(s.record.get());
        auto* fRestore = static_cast<UFunction*>(s.restore.fn.get());
        if (!record || !fRestore || s.idAt < 0) return fail(lua, "the game's save functions are gone");

        Block b(s.restore.size);
        if (!b.ok()) return fail(lua, "no memory");
        const int recAt = at(s.restore, L"PersistentData");
        b.init(record, recAt);
        std::memcpy(b.get() + recAt + s.idAt, &id, 8);
        std::memcpy(b.get() + at(s.restore, L"Owner"), &actor, 8);
        sub->ProcessEvent(fRestore, b.get());
        lua.set_bool(flag(b, at(s.restore, L"ReturnValue")));
        return 1;
    }

    inline void reset()
    {
        state() = State{};
    }

    inline void register_all(const RC::Lua& lua)
    {
        lua.register_function("CoopNativeSaveBytes", &save_bytes);
        lua.register_function("CoopNativeApplyProps", &apply_props);
        lua.register_function("CoopNativeRestore", &restore);
    }
} // namespace coopsync::persist
