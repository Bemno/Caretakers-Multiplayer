// The laying preview of a mounted cable, read in one game and drawn in the
// others (layview.lua). The mesh is read and made here, straight in the
// engine's arrays: no Lua table of hundreds of vectors either way.
//
//   CoopNativeTubeRead(mesh) -> sides, radius, points; false; or nil and a reason
//     mesh: address of a ProceduralMeshComponent. Its first section as the
//     game's laying preview lays it (tube_geo.hpp), taken back to one point a
//     ring: points are three float32 a point (x, y, z, little-endian), in the
//     component's own frame. false: the mesh has no section or an empty one
//     (no preview now).
//
//   CoopNativeTubeDraw(mesh, sides, radius, line) -> true, or nil and a reason
//     The tube along the points of line into the mesh's section 0, through the
//     engine's CreateMeshSection_LinearColor: line is "x,y,z;dx,dy,dz;..." in
//     whole centimetres, the first point as it is and each further one as the
//     step from the one before, in the component's own frame.
//
// Every layout (the component's ProcMeshSections, a section's vertex and index
// arrays, a vertex's Position, the parameters of CreateMeshSection_LinearColor)
// is read by name from the game's reflection at first use; anything not as
// expected and the call is refused with a reason.
#pragma once

#include <cstdint>
#include <cstdlib>
#include <cstring>
#include <string>
#include <string_view>
#include <unordered_map>
#include <vector>

#include "objects.hpp"
#include "tube_geo.hpp"
#include "ue4ss_abi.hpp"

namespace coopsync::tube
{
    using namespace RC::Unreal;

    constexpr const wchar_t* SECTION_STRUCT = L"/Script/ProceduralMeshComponent.ProcMeshSection";
    constexpr const wchar_t* VERTEX_STRUCT = L"/Script/ProceduralMeshComponent.ProcMeshVertex";
    constexpr int PARMS_MAX = 1024;
    
    struct RawArray
    {
        unsigned char* data;
        int32_t num;
        int32_t max;
    };
    static_assert(sizeof(RawArray) == 16);

    struct Create
    {
        coopsync::objects::Weak fn;
        bool ok = false;
        int size = 0;
        int section = -1, vertices = -1, triangles = -1, normals = -1, uv0 = -1, uv1 = -1, uv2 = -1, uv3 = -1, colors = -1,
            tangents = -1, collision = -1, srgb = -1;
    };

    struct State
    {
        bool tried = false, ok = false;
        int sectionSize = 0, vbAt = -1, ibAt = -1, vertexSize = 0, posAt = -1;
        std::unordered_map<UClass*, int> sectionsAt; // per component class: where ProcMeshSections is, -1 none
        std::unordered_map<UClass*, Create> create;
    };

    inline State& state()
    {
        static State s;
        return s;
    }

    inline int fail(const RC::Lua& lua, const char* why)
    {
        lua.set_nil();
        lua.set_string(why, std::strlen(why));
        return 2;
    }

    inline UObject* object(int64_t address)
    {
        if (address < 0x10000) return nullptr;
        coopsync::objects::Weak w;
        w.hold(reinterpret_cast<const UObject*>(address));
        UObject* o = w.get();
        return o == reinterpret_cast<UObject*>(address) ? o : nullptr;
    }

    // The section and vertex structs, read once.
    inline bool structs()
    {
        auto& s = state();
        if (s.tried) return s.ok;
        s.tried = true;
        auto* sec = static_cast<UStruct*>(FUObjectHashTables::StaticFindObjectByPath(nullptr, SECTION_STRUCT, false, true));
        auto* ver = static_cast<UStruct*>(FUObjectHashTables::StaticFindObjectByPath(nullptr, VERTEX_STRUCT, false, true));
        if (!sec || !ver) return false;
        s.sectionSize = sec->GetStructureSize();
        s.vertexSize = ver->GetStructureSize();
        for (FField* fd = sec->GetChildProperties(); fd; fd = coopsync_access::Fields::next(fd))
        {
            auto* p = static_cast<FProperty*>(fd);
            const auto name = fd->GetName();
            const int at = p->GetOffset_Internal(), size = p->GetElementSize();
            if (at < 0 || at + size > s.sectionSize) continue;
            if (name == L"ProcVertexBuffer" && size == 16) s.vbAt = at;
            else if (name == L"ProcIndexBuffer" && size == 16) s.ibAt = at;
        }
        for (FField* fd = ver->GetChildProperties(); fd; fd = coopsync_access::Fields::next(fd))
        {
            auto* p = static_cast<FProperty*>(fd);
            // Doubles (UE 5): a vector is 24 bytes.
            if (fd->GetName() == L"Position" && p->GetElementSize() == 24 && p->GetOffset_Internal() >= 0 &&
                p->GetOffset_Internal() + 24 <= s.vertexSize)
                s.posAt = p->GetOffset_Internal();
        }
        s.ok = s.vbAt >= 0 && s.ibAt >= 0 && s.posAt >= 0 && s.sectionSize > 0 && s.vertexSize >= 24;
        return s.ok;
    }

    // Where the component's ProcMeshSections array is, or -1.
    inline int sections_at(UObject* mesh)
    {
        auto& s = state();
        UClass* cls = mesh->GetClassPrivate();
        if (!cls) return -1;
        auto it = s.sectionsAt.find(cls);
        if (it != s.sectionsAt.end()) return it->second;
        int at = -1;
        if (FProperty* p = mesh->GetPropertyByNameInChain(L"ProcMeshSections"))
            if (p->GetElementSize() == 16 && p->GetOffset_Internal() > 0) at = p->GetOffset_Internal();
        s.sectionsAt[cls] = at;
        return at;
    }

    inline const char* check(UObject* mesh, int& at)
    {
        if (!structs()) return "the game's procedural mesh is not as expected";
        at = sections_at(mesh);
        if (at < 0) return "not a procedural mesh";
        return nullptr;
    }

    inline int read(const RC::Lua& lua)
    {
        const int64_t a = lua.is_integer() ? lua.get_integer() : 0;
        UObject* mesh = object(a);
        if (!mesh) return fail(lua, "an object is gone");
        int at = -1;
        if (const char* why = check(mesh, at)) return fail(lua, why);
        const auto& s = state();
        const auto* secs = reinterpret_cast<const RawArray*>(reinterpret_cast<unsigned char*>(mesh) + at);
        if (secs->num < 1 || !secs->data)
        {
            lua.set_bool(false);
            return 1;
        }
        const unsigned char* sec = secs->data;
        const auto* vb = reinterpret_cast<const RawArray*>(sec + s.vbAt);
        const auto* ib = reinterpret_cast<const RawArray*>(sec + s.ibAt);
        if (vb->num < 1 || !vb->data || ib->num < 6 || !ib->data)
        {
            lua.set_bool(false);
            return 1;
        }
        const int sides = geo::sides_of(vb->num, ib->num, reinterpret_cast<const int32_t*>(ib->data));
        if (sides == 0) return fail(lua, "not a preview tube");
        const unsigned char* base = vb->data;
        const int stride = s.vertexSize, posAt = s.posAt;
        auto pos = [base, stride, posAt](int i) {
            geo::V3 v;
            std::memcpy(&v.x, base + static_cast<size_t>(i) * stride + posAt, 24);
            return v;
        };
        std::vector<geo::V3> pts;
        double radius = 0;
        geo::centers(vb->num, sides, pos, pts, radius);
        std::string out(pts.size() * 12, '\0');
        for (size_t i = 0; i < pts.size(); ++i)
        {
            const float f[3] = {static_cast<float>(pts[i].x), static_cast<float>(pts[i].y), static_cast<float>(pts[i].z)};
            std::memcpy(out.data() + i * 12, f, 12);
        }
        lua.set_integer(sides);
        lua.set_number(radius);
        lua.set_string(out.data(), out.size());
        return 3;
    }

    inline Create* create_for(UObject* mesh)
    {
        auto& s = state();
        UClass* cls = mesh->GetClassPrivate();
        if (!cls) return nullptr;
        auto& c = s.create[cls];
        if (c.fn.set && c.fn.get()) return c.ok ? &c : nullptr;
        c = Create{};
        UFunction* fn = mesh->GetFunctionByNameInChain(L"CreateMeshSection_LinearColor");
        if (!fn) return nullptr;
        c.fn.hold(fn);
        c.size = fn->GetParmsSize();
        if (c.size <= 0 || c.size > PARMS_MAX) return nullptr;
        struct Want
        {
            const wchar_t* name;
            int size;
            int* at;
        } want[] = {
            {L"SectionIndex", 4, &c.section}, {L"Vertices", 16, &c.vertices}, {L"Triangles", 16, &c.triangles},
            {L"Normals", 16, &c.normals},      {L"UV0", 16, &c.uv0},           {L"UV1", 16, &c.uv1},
            {L"UV2", 16, &c.uv2},              {L"UV3", 16, &c.uv3},           {L"VertexColors", 16, &c.colors},
            {L"Tangents", 16, &c.tangents},    {L"bCreateCollision", 1, &c.collision}, {L"bSRGBConversion", 1, &c.srgb},
        };
        for (FField* fd = fn->GetChildProperties(); fd; fd = coopsync_access::Fields::next(fd))
        {
            auto* p = static_cast<FProperty*>(fd);
            const auto name = fd->GetName();
            const int at = p->GetOffset_Internal(), size = p->GetElementSize();
            bool known = false;
            for (auto& w : want)
            {
                if (name != w.name) continue;
                if (size != w.size || at < 0 || at + size > c.size || *w.at >= 0) return nullptr;
                *w.at = at;
                known = true;
            }
            if (!known) return nullptr; // a parameter this code does not know
        }
        for (auto& w : want)
            if (*w.at < 0) return nullptr;
        c.ok = true;
        return &c;
    }

    template <class T>
    inline void put_array(unsigned char* block, int at, const std::vector<T>& v)
    {
        RawArray a{reinterpret_cast<unsigned char*>(const_cast<T*>(v.data())), static_cast<int32_t>(v.size()), static_cast<int32_t>(v.size())};
        if (v.empty()) a.data = nullptr;
        std::memcpy(block + at, &a, sizeof a);
    }

    inline int draw(const RC::Lua& lua)
    {
        const int64_t a = lua.is_integer() ? lua.get_integer() : 0;
        const int64_t sides = lua.is_integer() ? lua.get_integer() : 0;
        const double radius = lua.is_number() ? lua.get_number() : 0;
        const std::string line = lua.is_string() ? std::string(lua.get_string()) : std::string();
        UObject* mesh = object(a);
        if (!mesh) return fail(lua, "an object is gone");
        int at = -1;
        if (const char* why = check(mesh, at)) return fail(lua, why);
        std::vector<geo::V3> pts;
        if (!geo::parse(line, pts)) return fail(lua, "the points are not readable");
        if (radius > 100) return fail(lua, "the tube is too thick");
        geo::Mesh m;
        if (!geo::build(pts, static_cast<int>(sides), radius, m)) return fail(lua, "no tube along these points");
        Create* c = create_for(mesh);
        if (!c) return fail(lua, "the game's CreateMeshSection_LinearColor is not as expected");
        auto* fn = static_cast<UFunction*>(c->fn.get());
        if (!fn) return fail(lua, "the game's CreateMeshSection_LinearColor is gone");
        // The engine's vectors: three doubles; UVs two.
        static_assert(sizeof(geo::V3) == 24);
        std::vector<double> uv = m.uv;
        std::vector<unsigned char> block(static_cast<size_t>(c->size), 0);
        unsigned char* b = block.data();
        put_array(b, c->vertices, m.pos);
        put_array(b, c->triangles, m.tri);
        put_array(b, c->normals, m.normal);
        // UV0 as pairs of doubles (FVector2D): the vector's count is half the doubles.
        RawArray uvArr{reinterpret_cast<unsigned char*>(uv.data()), static_cast<int32_t>(uv.size() / 2), static_cast<int32_t>(uv.size() / 2)};
        std::memcpy(b + c->uv0, &uvArr, sizeof uvArr);
        // section 0, the other arrays empty, no collision, colours as they are
        // (none given).
        mesh->ProcessEvent(fn, b);
        // The arrays were the DLL's own memory: nothing of them is freed by the engine.
        lua.set_bool(true);
        return 1;
    }

    inline void reset() { state() = State{}; }

    inline void register_all(const RC::Lua& lua)
    {
        lua.register_function("CoopNativeTubeRead", &read);
        lua.register_function("CoopNativeTubeDraw", &draw);
    }
} // namespace coopsync::tube
