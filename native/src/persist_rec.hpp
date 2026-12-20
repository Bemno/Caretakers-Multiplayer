// The saved properties inside a save record (persist.hpp), apart from the
// game so that native/test/persist_rec_test.cpp can test them.
#pragma once
#include <algorithm>
#include <cstdint>
#include <cstring>
#include <string_view>

namespace coopsync::persist
{
    // Where the saved properties sit in the record's bytes; its reader leaves
    // them out of the struct (tested 2026-12-17: ByteData came back empty), so
    // they are taken from the bytes.
    // The record as tagged properties (seen 2026-12-17, 21:03: every guest
    // refused the host's mounted cables, "no saved properties"): the field
    // ByteData, an ArrayProperty of ByteProperty, written as its name, its
    // type names, then the size (int32), one flag byte, the count (int32,
    // the size less 4) and the bytes. The first such size and count after the
    // name, with the bytes inside the record. Components write a ByteData of
    // their own before the actor's (a signal chip: six, its program in the
    // last, 2026-12-17): the actor's is the last one. When that one does not
    // read, none is taken (a component's would be applied to the actor).
    inline size_t props_tagged(const std::string_view rec, size_t& count)
    {
        static constexpr std::string_view name{"\x09\x00\x00\x00" "ByteData" "\x00", 13};
        const size_t n = rec.rfind(name);
        if (n == std::string_view::npos) return std::string_view::npos;
        const size_t from = n + name.size();
        const size_t last = std::min(rec.size(), from + 128);
        for (size_t p = from; p + 9 <= last; ++p)
        {
            int32_t size = 0, num = 0;
            std::memcpy(&size, rec.data() + p, 4);
            std::memcpy(&num, rec.data() + p + 5, 4);
            if (num > 0 && size == num + 4 && p + 9 + static_cast<size_t>(num) <= rec.size())
            {
                count = static_cast<size_t>(num);
                return p + 9;
            }
        }
        return std::string_view::npos;
    }

    // The older record: the properties last, as a byte array (int32 count,
    // then the bytes), followed only by the record's uint16 version. The
    // longest array that ends there, or npos.
    inline size_t props_at(const std::string_view rec, size_t& count)
    {
        count = 0;
        if (const size_t t = props_tagged(rec, count); t != std::string_view::npos) return t;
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
}
