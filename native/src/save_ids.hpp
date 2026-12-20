// The two save ids of a thing, apart from the game so that
// native/test/save_ids_test.cpp can test them.
//
// The mod knows a thing by its component's PersistentUniqueId, the same in
// every game. The game files its save record under another one,
// PersistentUniqueIdRuntime, and neither the record nor anything else that is
// there while the thing is not loaded names the first. The game makes the
// second when it registers the component (its code read 2026-12-19):
//
//   runtime id = unique id + hash(component name + thing name
//                [+ parent's name ...] + "PersistentLevel" + world name
//                + world package name)
//
// with the engine's old case-blind string hash (FCrc::Strihash_DEPRECATED).
// Right for all 2052 saved things loaded then. Asked by the first id alone, the
// game's records never knew any of 185 cables.
//
// A record has the thing's name, so a unique id is looked for the other way
// round: the difference to each record's id is the hash the name must give. The
// hash runs backwards too, so the long end, the same for all, is taken off
// with four table reads, then the name, and what is left must be the hash of a
// component's name.
#pragma once
#include <array>
#include <cstdint>
#include <string_view>
#include <vector>

namespace coopsync::persist
{
    class SaveIds
    {
      public:
        SaveIds()
        {
            for (uint32_t i = 0; i < 256; ++i)
            {
                uint32_t c = i << 24;
                for (int b = 0; b < 8; ++b) c = (c << 1) ^ ((c & 0x80000000u) ? 0x04C11DB7u : 0u);
                step_[i] = c;
                back_[c >> 24] = static_cast<uint8_t>(i); // every top byte once: it can be undone
            }
        }

        // What every name is followed by: level, world and the world's package.
        void world(const std::wstring_view end)
        {
            end0_ = undo(end, 0);
            uint32_t bit[32];
            for (int i = 0; i < 32; ++i) bit[i] = undo(end, 1u << i) ^ end0_;
            for (int part = 0; part < 4; ++part)
                for (uint32_t v = 0; v < 256; ++v)
                {
                    uint32_t x = 0;
                    for (int i = 0; i < 8; ++i)
                        if (v & (1u << i)) x ^= bit[part * 8 + i];
                    end_[part][v] = x;
                }
        }

        void component(const std::wstring_view name) { comps_.push_back(hash(name)); }
        bool ready() const { return !comps_.empty(); }

        // Is a record the one of this unique id? name: the thing's, from the record.
        bool same(uint64_t unique, uint64_t runtime, const std::wstring_view name) const
        {
            const uint64_t diff = runtime - unique;
            if (diff >> 32) return false;
            const auto d = static_cast<uint32_t>(diff);
            const uint32_t h = end_[0][d & 255] ^ end_[1][(d >> 8) & 255] ^ end_[2][(d >> 16) & 255] ^ end_[3][d >> 24] ^ end0_;
            // A part of another thing (a light on a forklift) is named after it,
            // "<parent>-584488375<part>": the parent's name comes after its own.
            size_t len[4] = {name.size()};
            int n = 1;
            while (n < 4 && (len[n] = parent(name.substr(0, len[n - 1]))) != 0) ++n;
            for (int deep = 0; deep < n; ++deep)
            {
                uint32_t x = h;
                for (int i = deep; i >= 0; --i) x = undo(name.substr(0, len[i]), x);
                for (const uint32_t c : comps_)
                    if (c == x) return true;
            }
            return false;
        }

        uint32_t hash(const std::wstring_view s) const
        {
            uint32_t h = 0;
            for (const wchar_t w : s)
            {
                const uint32_t c = upper(w);
                h = (h >> 8) ^ step_[(h ^ c) & 255];
                h = (h >> 8) ^ step_[(h ^ (c >> 8)) & 255];
            }
            return h;
        }

      private:
        static uint32_t upper(wchar_t w) { return w >= L'a' && w <= L'z' ? w - 32u : static_cast<uint32_t>(w) & 0xffffu; }
        static bool digit(wchar_t w) { return w >= L'0' && w <= L'9'; }

        // The length of the last "...-<digits>" with more of the name after it, else 0.
        static size_t parent(const std::wstring_view s)
        {
            for (size_t end = s.empty() ? 0 : s.size() - 1; end > 1; --end)
            {
                if (!digit(s[end - 1]) || digit(s[end])) continue;
                size_t i = end - 1;
                while (i > 0 && digit(s[i - 1])) --i;
                if (i > 0 && s[i - 1] == L'-') return end;
            }
            return 0;
        }

        // The hash there was before these letters.
        uint32_t undo(const std::wstring_view s, uint32_t h) const
        {
            for (size_t i = s.size(); i-- > 0;)
            {
                const uint32_t c = upper(s[i]);
                h = before(before(h, c >> 8), c & 255);
            }
            return h;
        }
        uint32_t before(uint32_t h, uint32_t c) const
        {
            const uint32_t i = back_[h >> 24];
            return ((h ^ step_[i]) << 8) | (i ^ c);
        }

        std::array<uint32_t, 256> step_{};
        std::array<uint8_t, 256> back_{};
        uint32_t end_[4][256]{};
        uint32_t end0_ = 0;
        std::vector<uint32_t> comps_;
    };
} // namespace coopsync::persist
