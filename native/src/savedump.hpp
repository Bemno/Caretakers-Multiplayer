// Read-only walk of a UVoyageSaveGame in memory (docs/guest-inventory-in-save.md,
// step 1): for the player character's record, which component blobs it has and
// how large they are, and which records hang on the character (Owner). Nothing
// is written. Offsets from the CXXHeaderDump of Voyage (UE 5.8); the walk checks
// every count and pointer it reads and stops with a reason instead of guessing.
//
// The caller (main.cpp) runs it under SEH: a pointer that is not readable ends
// the dump with "read fault", never the game.
#pragma once

#include <cstdarg>
#include <cstdint>
#include <cstdio>
#include <cstring>
#include <string>
#include <unordered_map>
#include <unordered_set>
#include <vector>

namespace savedump
{
    // UE 5.8, x64.
    struct TArrayRaw
    {
        const uint8_t* data;
        int32_t num;
        int32_t max;
    };
    static_assert(sizeof(TArrayRaw) == 16);

    // TSet / TMap: a TSparseArray (TArray of elements, TBitArray with 4 inline
    // words), the hash, its size. 0x50 bytes, as in the dump.
    struct TSetRaw
    {
        TArrayRaw elements;          // 0x00
        uint32_t inlineBits[4];      // 0x10 TBitArray inline words
        const uint32_t* heapBits;    // 0x20 TBitArray secondary (heap) words
        int32_t numBits;             // 0x28
        int32_t maxBits;             // 0x2C
        int32_t firstFree;           // 0x30
        int32_t numFree;             // 0x34
        uint8_t hash[16];            // 0x38
        int32_t hashSize;            // 0x48
        int32_t pad;                 // 0x4C
    };
    static_assert(sizeof(TSetRaw) == 0x50);

    constexpr size_t SAVE_GAME_PROGRESS = 0x40;       // TMap<FString, FGameProgress>
    constexpr size_t PROGRESS_SIZE = 0x6A0;
    constexpr size_t PROGRESS_ACTION_BAR = 0x138;     // TMap<int32, FVoyageItemSerialize>
    constexpr size_t PROGRESS_ACTORS = 0x228;         // TMap<FName, FPersistentWorldActorList>
    constexpr size_t PROGRESS_SUBSYSTEMS = 0x278;     // TMap<TSubclassOf<USubsystem>, FPersistentSubsystem>
    constexpr size_t UOBJECT_NAME = 0x18;             // UObjectBase::NamePrivate (FName: index, number)
    constexpr size_t ACTOR_SIZE = 0x2B0;
    constexpr size_t ACTOR_ID = 0x000;
    constexpr size_t ACTOR_CLASS = 0x080;             // TSubclassOf<AActor>
    constexpr size_t ACTOR_NAME = 0x088;              // FName
    constexpr int TOP = 12;
    constexpr size_t ACTOR_ATTACH_PARENT = 0x008;     // TOptional<TSoftObjectPtr<USceneComponent>>: 0x28, set flag at 0x28
    constexpr size_t ACTOR_ATTACH_TRANSFORM = 0x038;  // TOptional<FVoyagePackedTransform>: 0x28, set flag at 0x28
    constexpr size_t ACTOR_FLAGS = 0x078;             // FVoyageFlags (4 bytes)
    constexpr size_t ACTOR_TRANSFORM = 0x0E0;         // FVoyagePackedTransform (0x28, layout not known: printed raw)
    constexpr size_t ACTOR_OWNER = 0x0B8;             // TSoftObjectPtr: weak ptr 8, path 32
    constexpr size_t ACTOR_COMPONENTS = 0x1F8;        // TMap<uint32, FPersistentWorldComponentData>
    constexpr size_t ACTOR_BYTES = 0x298;             // TArray<uint8>

    // Element strides: TSetElement<TPair<K, V>> = pair, then HashNextId and
    // HashIndex (two int32), rounded up to the pair's alignment (8 here).
    constexpr size_t align8(size_t n) { return (n + 7) & ~size_t{7}; }
    constexpr size_t PROGRESS_STRIDE = align8(16 + PROGRESS_SIZE) + 8;     // FString key
    constexpr size_t LEVEL_STRIDE = align8(8 + 0x50) + 8;                  // FName key
    constexpr size_t ACTOR_STRIDE = align8(8 + ACTOR_SIZE) + 8;            // uint64 key, 8-aligned value
    // Should FPersistentWorldActor be 16-aligned, its value starts at 16 and
    // the element is rounded to 16. Which one holds is seen in the data: the
    // key (element + 0) equals the record's persistentId.
    constexpr size_t ACTOR_STRIDE_16 = ((16 + ACTOR_SIZE + 8) + 15) & ~size_t{15};
    constexpr size_t COMPONENT_STRIDE = align8(8 + 16) + 8;                // uint32 key, value at 8
    constexpr size_t SUBSYSTEM_STRIDE = align8(8 + 0x18) + 8;              // UClass* key, {TArray<uint8>, int32}

    constexpr int32_t SANE_MAX = 1 << 22;

    inline bool sane(const TArrayRaw& a)
    {
        return a.num >= 0 && a.max >= a.num && a.max <= SANE_MAX && (a.num == 0 || a.data != nullptr);
    }

    inline bool sane(const TSetRaw& s)
    {
        if (!sane(s.elements)) return false;
        if (s.numBits < 0 || s.numBits > SANE_MAX || s.maxBits < s.numBits) return false;
        if (!s.heapBits && s.numBits > 128) return false;   // more than the 4 inline words
        return s.numBits == s.elements.num;
    }

    inline bool allocated(const TSetRaw& s, int32_t i)
    {
        const uint32_t* words = s.heapBits ? s.heapBits : s.inlineBits;
        return (words[i >> 5] >> (i & 31)) & 1u;
    }

    // Calls fn(element) for each element in use; false when the set looks wrong.
    template <class Fn>
    bool each(const TSetRaw& s, size_t stride, Fn&& fn)
    {
        if (!sane(s)) return false;
        for (int32_t i = 0; i < s.elements.num; ++i)
        {
            if (allocated(s, i) && !fn(s.elements.data + static_cast<size_t>(i) * stride)) return true;
        }
        return true;
    }

    template <class T>
    T read(const uint8_t* p)
    {
        T v;
        std::memcpy(&v, p, sizeof(T));
        return v;
    }

    // An FString (TArray<wchar_t>) as plain ASCII, at most 160 characters.
    inline std::string text(const uint8_t* p)
    {
        const auto a = read<TArrayRaw>(p);
        if (!sane(a) || a.num == 0) return "";
        std::string out;
        const auto* w = reinterpret_cast<const wchar_t*>(a.data);
        for (int32_t i = 0; i < a.num && i < 160 && w[i]; ++i) out += (w[i] < 128) ? static_cast<char>(w[i]) : '?';
        return out;
    }

    inline void add(std::string& out, const char* fmt, ...)
    {
        char buf[512];
        va_list args;
        va_start(args, fmt);
        const int n = std::vsnprintf(buf, sizeof(buf), fmt, args);
        va_end(args);
        if (n > 0) out.append(buf, static_cast<size_t>(n < static_cast<int>(sizeof(buf)) ? n : sizeof(buf) - 1));
    }

    // The owner's sub path (FSoftObjectPath: FTopLevelAssetPath 16 bytes, then
    // the FString), e.g. "PersistentLevel.BP_FirstPersonCharacter_New_C_0".
    inline std::string ownerPath(const uint8_t* actor)
    {
        return text(actor + ACTOR_OWNER + 8 + 16);
    }

    // An FName as a token "{n:<index>:<number>}"; savedump.lua turns it into text.
    inline void name(std::string& out, const uint8_t* fname)
    {
        add(out, "{n:%u:%u}", read<uint32_t>(fname), read<uint32_t>(fname + 4));
    }

    inline int32_t blobTotal(const uint8_t* actor)
    {
        int32_t total = 0;
        each(read<TSetRaw>(actor + ACTOR_COMPONENTS), COMPONENT_STRIDE, [&](const uint8_t* e) {
            const auto bytes = read<TArrayRaw>(e + 8);
            if (sane(bytes)) total += bytes.num;
            return true;
        });
        const auto own = read<TArrayRaw>(actor + ACTOR_BYTES);
        return total + (sane(own) ? own.num : 0);
    }

    inline void components(std::string& out, const uint8_t* actor)
    {
        const auto comps = read<TSetRaw>(actor + ACTOR_COMPONENTS);
        int n = 0;
        add(out, " components");
        const bool ok = each(comps, COMPONENT_STRIDE, [&](const uint8_t* e) {
            const auto key = read<uint32_t>(e);
            const auto bytes = read<TArrayRaw>(e + 8);
            add(out, " %08x=%d", key, sane(bytes) ? bytes.num : -1);
            return ++n < 64;
        });
        if (!ok) add(out, " (map looks wrong)");
        const auto own = read<TArrayRaw>(actor + ACTOR_BYTES);
        add(out, "; actor bytes %d", sane(own) ? own.num : -1);
    }

    // save: the UVoyageSaveGame; player: the character's save id. Appends lines
    // to out as it goes, so a read fault keeps what came before it.
    inline void dump(const uint8_t* save, uint64_t player, std::string& out)
    {
        const auto progress = read<TSetRaw>(save + SAVE_GAME_PROGRESS);
        if (!sane(progress))
        {
            add(out, "GameProgress looks wrong (%d elements, %d bits)\n", progress.elements.num, progress.numBits);
            return;
        }
        each(progress, PROGRESS_STRIDE, [&](const uint8_t* e) {
            const auto key = text(e);
            const uint8_t* gp = e + 16;
            const auto bar = read<TSetRaw>(gp + PROGRESS_ACTION_BAR);
            const auto levels = read<TSetRaw>(gp + PROGRESS_ACTORS);
            int actors = 0, levelCount = 0, badLevels = 0;
            bool wide = false;
            std::string found, owned;
            const bool okL = each(levels, LEVEL_STRIDE, [&](const uint8_t* le) {
                ++levelCount;
                const auto list = read<TSetRaw>(le + 8);
                // Layout of the actor element, from the first one in use.
                size_t valueAt = 0, stride = 0;
                each(list, ACTOR_STRIDE, [&](const uint8_t* ae) {
                    const auto key = read<uint64_t>(ae);
                    if (read<uint64_t>(ae + 8) == key) valueAt = 8, stride = ACTOR_STRIDE;
                    else if (read<uint64_t>(ae + 16) == key) valueAt = 16, stride = ACTOR_STRIDE_16;
                    return false;
                });
                if (list.elements.num > list.numFree && valueAt == 0)
                {
                    ++badLevels;
                    return true;
                }
                if (valueAt == 16) wide = true;
                int mismatched = 0;
                each(list, stride, [&](const uint8_t* ae) {
                    ++actors;
                    const uint8_t* actor = ae + valueAt;
                    const auto id = read<uint64_t>(actor + ACTOR_ID);
                    if (id != read<uint64_t>(ae))
                    {
                        if (++mismatched > 3) return false;
                        return true;
                    }
                    if (id == player)
                    {
                        add(found, "  character %lld in level %d:", static_cast<long long>(id), levelCount);
                        components(found, actor);
                        add(found, "\n");
                    }
                    else if (ownerPath(actor).find("FirstPersonCharacter") != std::string::npos)
                    {
                        add(owned, "  on the character: %lld owner %s:", static_cast<long long>(id), ownerPath(actor).c_str());
                        components(owned, actor);
                        add(owned, "\n");
                    }
                    return true;
                });
                if (mismatched) ++badLevels;
                return true;
            });
            add(out, "progress '%s': %d levels, %d actors, action bar %d, actor value at %d%s%s\n", key.c_str(), levelCount,
                actors, sane(bar) ? bar.elements.num - bar.numFree : -1, wide ? 16 : 8, okL ? "" : " (levels look wrong)",
                badLevels ? " (some levels skipped: key and id differ)" : "");
            out += found.empty() ? "  character not found\n" : found;
            out += owned;

            const auto subs = read<TSetRaw>(gp + PROGRESS_SUBSYSTEMS);
            add(out, "  subsystems:");
            const bool okS = each(subs, SUBSYSTEM_STRIDE, [&](const uint8_t* se) {
                const auto* cls = read<const uint8_t*>(se);
                const auto bytes = read<TArrayRaw>(se + 8);
                add(out, " ");
                if (cls) name(out, cls + UOBJECT_NAME);
                else add(out, "null");
                add(out, "=%d", sane(bytes) ? bytes.num : -1);
                return true;
            });
            add(out, okS ? "\n" : " (map looks wrong)\n");

            // The largest records: the character's things are large.
            struct Big { int32_t bytes; uint64_t id; const uint8_t* level; const uint8_t* actor; };
            Big top[TOP] = {};
            each(levels, LEVEL_STRIDE, [&](const uint8_t* le) {
                const auto list = read<TSetRaw>(le + 8);
                size_t valueAt = 0, stride = 0;
                each(list, ACTOR_STRIDE, [&](const uint8_t* ae) {
                    const auto k = read<uint64_t>(ae);
                    if (read<uint64_t>(ae + 8) == k) valueAt = 8, stride = ACTOR_STRIDE;
                    else if (read<uint64_t>(ae + 16) == k) valueAt = 16, stride = ACTOR_STRIDE_16;
                    return false;
                });
                if (!valueAt) return true;
                each(list, stride, [&](const uint8_t* ae) {
                    const uint8_t* actor = ae + valueAt;
                    const Big b{blobTotal(actor), read<uint64_t>(actor + ACTOR_ID), le, actor};
                    for (int i = 0; i < TOP; ++i)
                    {
                        if (b.bytes > top[i].bytes)
                        {
                            for (int j = TOP - 1; j > i; --j) top[j] = top[j - 1];
                            top[i] = b;
                            break;
                        }
                    }
                    return true;
                });
                return true;
            });
            for (const auto& b : top)
            {
                if (!b.actor) break;
                add(out, "  big %lld in ", static_cast<long long>(b.id));
                name(out, b.level);
                add(out, " class ");
                const auto* cls = read<const uint8_t*>(b.actor + ACTOR_CLASS);
                if (cls) name(out, cls + UOBJECT_NAME);
                add(out, " name ");
                name(out, b.actor + ACTOR_NAME);
                add(out, " owner '%s' total %d:", ownerPath(b.actor).c_str(), b.bytes);
                components(out, b.actor);
                add(out, "\n");
            }
            return true;
        });
    }
    // Each actor record of the save's progresses: fn(level element, actor).
    template <class Fn>
    void eachActor(const uint8_t* save, Fn&& fn)
    {
        const auto progress = read<TSetRaw>(save + SAVE_GAME_PROGRESS);
        each(progress, PROGRESS_STRIDE, [&](const uint8_t* e) {
            const auto levels = read<TSetRaw>(e + 16 + PROGRESS_ACTORS);
            each(levels, LEVEL_STRIDE, [&](const uint8_t* le) {
                const auto list = read<TSetRaw>(le + 8);
                size_t valueAt = 0, stride = 0;
                each(list, ACTOR_STRIDE, [&](const uint8_t* ae) {
                    const auto k = read<uint64_t>(ae);
                    if (read<uint64_t>(ae + 8) == k) valueAt = 8, stride = ACTOR_STRIDE;
                    else if (read<uint64_t>(ae + 16) == k) valueAt = 16, stride = ACTOR_STRIDE_16;
                    return false;
                });
                if (!valueAt) return true;
                each(list, stride, [&](const uint8_t* ae) {
                    if (read<uint64_t>(ae + valueAt + ACTOR_ID) != read<uint64_t>(ae)) return true;
                    fn(le, ae + valueAt);
                    return true;
                });
                return true;
            });
            return true;
        });
    }

    inline uint32_t classIndex(const uint8_t* actor)
    {
        const auto* cls = read<const uint8_t*>(actor + ACTOR_CLASS);
        return cls ? read<uint32_t>(cls + UOBJECT_NAME) : 0;
    }

    // How many records each class has: "{n:..}=count" per line.
    inline void classes(const uint8_t* save, std::string& out)
    {
        std::unordered_map<uint32_t, int> count;
        eachActor(save, [&](const uint8_t*, const uint8_t* actor) { ++count[classIndex(actor)]; });
        for (const auto& [index, n] : count) add(out, "{n:%u:0}=%d\n", index, n);
    }

    // The records of the given classes: where they are, what they hang on.
    // The transform's layout is not known: its 0x28 bytes as ten floats and as
    // five doubles, one of which reads as a place in the world.
    inline void records(const uint8_t* save, const std::unordered_set<uint32_t>& wanted, std::string& out)
    {
        int lines = 0;
        eachActor(save, [&](const uint8_t* level, const uint8_t* actor) {
            if (lines >= 400 || !wanted.count(classIndex(actor))) return;
            ++lines;
            const uint8_t* t = actor + ACTOR_TRANSFORM;
            add(out, "%lld ", static_cast<long long>(read<uint64_t>(actor + ACTOR_ID)));
            const auto* cls = read<const uint8_t*>(actor + ACTOR_CLASS);
            if (cls) name(out, cls + UOBJECT_NAME);
            else add(out, "{n:0:0}");
            add(out, " ");
            name(out, actor + ACTOR_NAME);
            add(out, " in ");
            name(out, level);
            add(out, " flags %08x", read<uint32_t>(actor + ACTOR_FLAGS));
            if (read<uint8_t>(actor + ACTOR_ATTACH_PARENT + 0x28))
                add(out, " attached to '%s'", text(actor + ACTOR_ATTACH_PARENT + 8 + 16).c_str());
            if (read<uint8_t>(actor + ACTOR_ATTACH_TRANSFORM + 0x28))
            {
                // Raw: the same place on the boat reads the same in every save.
                add(out, " at x");
                for (int i = 0; i < 0x28; ++i) add(out, "%02x", read<uint8_t>(actor + ACTOR_ATTACH_TRANSFORM + i));
            }
            add(out, " | f");
            for (int i = 0; i < 10; ++i) add(out, " %.1f", static_cast<double>(read<float>(t + 4 * i)));
            add(out, " | d");
            for (int i = 0; i < 5; ++i) add(out, " %.1f", read<double>(t + 8 * i));
            add(out, " | bytes %d\n", blobTotal(actor));
        });
        if (lines >= 400) add(out, "(stopped at 400)\n");
    }
    // The raw blobs of the given records, as hex (at most 4096 bytes each):
    // for comparing one record between two saves.
    inline void blobs(const uint8_t* save, const std::unordered_set<uint64_t>& ids, std::string& out)
    {
        static const char* HEX = "0123456789abcdef";
        auto hex = [&](const TArrayRaw& a) {
            if (!sane(a)) { add(out, "?"); return; }
            for (int32_t i = 0; i < a.num && i < 4096; ++i)
            {
                out += HEX[a.data[i] >> 4];
                out += HEX[a.data[i] & 15];
            }
        };
        eachActor(save, [&](const uint8_t*, const uint8_t* actor) {
            const auto id = read<uint64_t>(actor + ACTOR_ID);
            if (!ids.count(id)) return;
            each(read<TSetRaw>(actor + ACTOR_COMPONENTS), COMPONENT_STRIDE, [&](const uint8_t* e) {
                add(out, "blob %lld %08x ", static_cast<long long>(id), read<uint32_t>(e));
                hex(read<TArrayRaw>(e + 8));
                add(out, "\n");
                return true;
            });
            add(out, "blob %lld own ", static_cast<long long>(id));
            hex(read<TArrayRaw>(actor + ACTOR_BYTES));
            add(out, "\n");
        });
    }
} // namespace savedump
