// The tube of the game's laying preview for a mounted cable (Update 8), as
// plain numbers: no Unreal here, so native/test/tube_test.cpp checks it alone.
//
// Read live 2026-12-17 (user's game): while a player lays a mounted cable the
// game draws its route as one section of a ProceduralMeshComponent on the
// player's character: rings of sides + 1 vertices (10 sides, the last vertex
// of a ring on the first again for the seam), ring after ring along the route,
// about 6 cm round; two triangles a side between two rings, in this order:
// (a, a + 1, a + ring), (a + ring, a + 1, a + ring + 1). No caps. 45 rings for
// a short route, 81 for one over 50 m.
//
// centers() takes such a mesh back to its middle line (one point a ring) and
// its radius; build() makes the same mesh from a middle line, with the rings
// turned the way the game turns them (clockwise looking along the route), so
// the same faces are seen from outside.
#pragma once

#include <cmath>
#include <cstdint>
#include <string_view>
#include <vector>

namespace coopsync::tube::geo
{
    constexpr int SIDES_MIN = 3, SIDES_MAX = 64;
    constexpr int RINGS_MAX = 4096;
    constexpr size_t LINE_MAX = 256 * 1024;

    struct V3
    {
        double x = 0, y = 0, z = 0;
    };

    inline V3 sub(V3 a, V3 b) { return {a.x - b.x, a.y - b.y, a.z - b.z}; }
    inline V3 add(V3 a, V3 b) { return {a.x + b.x, a.y + b.y, a.z + b.z}; }
    inline V3 mul(V3 a, double k) { return {a.x * k, a.y * k, a.z * k}; }
    inline double dot(V3 a, V3 b) { return a.x * b.x + a.y * b.y + a.z * b.z; }
    inline V3 cross(V3 a, V3 b) { return {a.y * b.z - a.z * b.y, a.z * b.x - a.x * b.z, a.x * b.y - a.y * b.x}; }
    inline double len(V3 a) { return std::sqrt(dot(a, a)); }
    inline bool unit(V3& a)
    {
        const double l = len(a);
        if (!(l > 1e-9)) return false;
        a = mul(a, 1.0 / l);
        return true;
    }

    // The sides of a tube of vcount vertices and icount indices laid out as the
    // game lays them, or 0 when it is no such tube. idx: the first indices
    // (at least 6 of them when icount allows).
    inline int sides_of(int vcount, int icount, const int32_t* idx)
    {
        for (int s = SIDES_MIN; s <= SIDES_MAX; ++s)
        {
            const int ring = s + 1;
            if (vcount % ring != 0) continue;
            const int rings = vcount / ring;
            if (rings < 2 || rings > RINGS_MAX) continue;
            if (static_cast<int64_t>(icount) != static_cast<int64_t>(rings - 1) * s * 6) continue;
            if (idx[0] == 0 && idx[1] == 1 && idx[2] == ring && idx[3] == ring && idx[4] == 1 && idx[5] == ring + 1) return s;
        }
        return 0;
    }

    // One point a ring (the middle of its sides vertices, the seam vertex left
    // out) and the mean distance of the vertices from it.
    // pos(i) gives vertex i.
    template <class Pos>
    inline void centers(int vcount, int sides, Pos pos, std::vector<V3>& out, double& radius)
    {
        out.clear();
        const int ring = sides + 1, rings = vcount / ring;
        double rsum = 0;
        int rn = 0;
        for (int r = 0; r < rings; ++r)
        {
            V3 c;
            for (int k = 0; k < sides; ++k) c = add(c, pos(r * ring + k));
            c = mul(c, 1.0 / sides);
            out.push_back(c);
            for (int k = 0; k < sides; ++k)
            {
                rsum += len(sub(pos(r * ring + k), c));
                ++rn;
            }
        }
        radius = rn ? rsum / rn : 0;
    }

    struct Mesh
    {
        std::vector<V3> pos, normal;
        std::vector<double> uv; // u, v per vertex
        std::vector<int32_t> tri;
    };

    // The tube along pts. Each ring's frame is carried along from the last
    // (no twist); a point on top of the one before keeps the last direction.
    // false when there are fewer than 2 points or no direction at all.
    inline bool build(const std::vector<V3>& pts, int sides, double radius, Mesh& m)
    {
        m = Mesh{};
        const int rings = static_cast<int>(pts.size());
        if (rings < 2 || rings > RINGS_MAX || sides < SIDES_MIN || sides > SIDES_MAX || !(radius > 0)) return false;
        const int ring = sides + 1;
        std::vector<V3> tan(static_cast<size_t>(rings));
        V3 last;
        bool have = false;
        for (int i = 0; i < rings; ++i)
        {
            const V3 a = pts[static_cast<size_t>(i > 0 ? i - 1 : 0)];
            const V3 b = pts[static_cast<size_t>(i + 1 < rings ? i + 1 : rings - 1)];
            V3 t = sub(b, a);
            if (unit(t)) last = t, have = true;
            tan[static_cast<size_t>(i)] = last;
        }
        if (!have) return false;
        // Rings before the first direction take it too.
        for (int i = 0; i < rings && len(tan[static_cast<size_t>(i)]) < 0.5; ++i) tan[static_cast<size_t>(i)] = last;
        for (int i = 0; i < rings; ++i)
            if (len(tan[static_cast<size_t>(i)]) < 0.5) tan[static_cast<size_t>(i)] = tan[static_cast<size_t>(i - 1)];
        // A first normal across the route: from up, or from x when the route goes up.
        const V3 t0 = tan[0];
        V3 n = std::fabs(t0.z) < 0.9 ? V3{0, 0, 1} : V3{1, 0, 0};
        n = sub(n, mul(t0, dot(n, t0)));
        unit(n);
        const double pi2 = 6.283185307179586;
        m.pos.reserve(static_cast<size_t>(rings * ring));
        m.normal.reserve(static_cast<size_t>(rings * ring));
        m.uv.reserve(static_cast<size_t>(rings * ring * 2));
        for (int i = 0; i < rings; ++i)
        {
            const V3 t = tan[static_cast<size_t>(i)];
            V3 nn = sub(n, mul(t, dot(n, t)));
            if (unit(nn)) n = nn;
            const V3 b = cross(t, n);
            for (int k = 0; k <= sides; ++k)
            {
                const int kk = k == sides ? 0 : k; // the seam: on the first again
                const double ang = pi2 * kk / sides;
                // Minus b: clockwise looking along the route, as the game's rings.
                const V3 d = sub(mul(n, std::cos(ang)), mul(b, std::sin(ang)));
                m.pos.push_back(add(pts[static_cast<size_t>(i)], mul(d, radius)));
                m.normal.push_back(d);
                m.uv.push_back(static_cast<double>(k) / sides);
                m.uv.push_back(static_cast<double>(i));
            }
        }
        m.tri.reserve(static_cast<size_t>((rings - 1) * sides * 6));
        for (int i = 0; i + 1 < rings; ++i)
            for (int k = 0; k < sides; ++k)
            {
                const int32_t a = i * ring + k;
                m.tri.insert(m.tri.end(), {a, a + 1, a + ring, a + ring, a + 1, a + ring + 1});
            }
        return true;
    }
    // "x,y,z;dx,dy,dz;..." in whole numbers to points; false for anything else.
    inline bool parse(std::string_view line, std::vector<V3>& out)
    {
        out.clear();
        if (line.empty() || line.size() > LINE_MAX) return false;
        V3 at;
        size_t i = 0;
        while (i < line.size())
        {
            double v[3];
            for (int k = 0; k < 3; ++k)
            {
                bool neg = false;
                if (i < line.size() && line[i] == '-') neg = true, ++i;
                const size_t from = i;
                int64_t n = 0;
                while (i < line.size() && line[i] >= '0' && line[i] <= '9' && i - from < 9) n = n * 10 + (line[i++] - '0');
                if (i == from) return false;
                v[k] = static_cast<double>(neg ? -n : n);
                const char want = k < 2 ? ',' : ';';
                if (i < line.size())
                {
                    if (line[i] != want) return false;
                    ++i;
                }
                else if (k < 2) return false;
            }
            at = out.empty() ? V3{v[0], v[1], v[2]} : add(at, V3{v[0], v[1], v[2]});
            out.push_back(at);
            if (static_cast<int>(out.size()) > RINGS_MAX) return false;
        }
        return true;
    }

} // namespace coopsync::tube::geo
