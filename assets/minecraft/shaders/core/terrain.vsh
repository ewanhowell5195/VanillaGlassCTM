#version 330
#extension GL_ARB_separate_shader_objects : require

#include <minecraft:fog.glsl>
#include <minecraft:globals.glsl>
#include <minecraft:projection.glsl>
#include <minecraft:sample_lightmap.glsl>
#include <minecraft:terrainglobals.glsl>
#include <minecraft:connected_glass.glsl>
#ifndef MULTIDRAW_TERRAIN
    #include <minecraft:chunksection.glsl>
#endif

#ifdef MULTIDRAW_TERRAIN
layout(location = 0) in ivec3 ChunkPosition;
layout(location = 1) in float ChunkVisibility;
layout(location = 2) in ivec2 BufferStartOffsets;
#endif

#ifndef OIT_ALPHA_ONLY
uniform sampler2D Sampler2;
#endif

uniform sampler2D Sampler0;
uniform usamplerBuffer TerrainVertexBuffer;

layout(location = 0) out float sphericalVertexDistance;
layout(location = 1) out float cylindricalVertexDistance;
layout(location = 2) out vec4 vertexColor;
layout(location = 3) out vec2 texCoord0;
layout(location = 4) out float chunkVisibility;
layout(location = 5) flat out vec4 cgSprite;
layout(location = 6) flat out uint cgEdges;

const float CG_EPS = 0.001;
const int CG_MAX_SCAN = 40;
const float CG_PROBE_SHADE = 0.8;
const float CG_PROBE_INSET = 0.000625;
const int CG_PROBE_RUN = 6;
const float CG_SIDE_EPS = 0.0001;

vec3 unpackPosition(int packed) {
    return vec3((packed & 0xFF) - 7, ((packed >> 8) & 0xFF) - 7, ((packed >> 16) & 0xFF) - 7) / 15.0f;
}

// unpackUnorm4x8 intrinsic requires OpenGL 4.0+, this "should" be lowered down to same gpu instructions as unpackUnorm4x8
vec4 unpackUnorm(uint packed) {
    return vec4((packed & 0xFFu), ((packed >> 8u) & 0xFFu), ((packed >> 16u) & 0xFFu), ((packed >> 24u) & 0xFFu)) / 255.0f;
}

struct VertexData {
    vec3 position;
    vec4 color;
    vec2 UV0;
    vec2 UV2;
};

VertexData decodeVertex(usamplerBuffer vertexBuffer, ivec2 vertexBufferOffsets, int vertexID) {
    int faceID = vertexID >> 2; // gl_VertexIndex / 4
    int cornerID = vertexID & 3; // gl_VertexIndex % 4

    int startOffset = vertexBufferOffsets.x + faceID * PER_FACE_INCREMENT;

    uvec4 packedData1 = texelFetch(vertexBuffer, startOffset);
    uvec4 packedData2 = texelFetch(vertexBuffer, startOffset + 1);

    int posPacked = int(packedData1.x);
    uint colorPacked = packedData1.y;
    int bakedQuadIndex = int(packedData2.y);

    uint brightnessPacked = packedData1.z;
    uint brightnessShiftVal = 8u * uint(cornerID);
    uint brightnessUint = (brightnessPacked >> brightnessShiftVal) & 0xFFu;
    float brightness = brightnessUint / 255.0;

    int lightCoordIndex = startOffset + 3 + (cornerID >> 1);
    uint lightCoord01 = packedData1.w;
    uint lightCoord23 = packedData2.r;
    uint lightCoordUint = ((cornerID >> 1) == 1) ? lightCoord23 : lightCoord01;

    uint shiftVal = 16u * (uint(cornerID) & 1u);
    lightCoordUint = (lightCoordUint >> shiftVal) & 0xFFFFu;
    vec2 UV2 = unpackUnorm(lightCoordUint).xy;

    int bakedQuadBufferIndex = vertexBufferOffsets.y + (bakedQuadIndex * PER_BAKED_FACE_INCREMENT) + cornerID * PER_BAKED_FACE_VERTEX_INCREMENT;
    vec4 bakedPackedData1 = uintBitsToFloat(texelFetch(vertexBuffer, bakedQuadBufferIndex));
    float uv0V = uintBitsToFloat(texelFetch(vertexBuffer, bakedQuadBufferIndex + 1).r);

    vec3 position = unpackPosition(posPacked) + vec3(bakedPackedData1.x, bakedPackedData1.y, bakedPackedData1.z);
    vec4 color = vec4(unpackUnorm(colorPacked).yzw * brightness, 1.0f) ;
    vec2 UV0 = vec2(bakedPackedData1.w, uv0V);

    return VertexData(position, color, UV0, UV2);
}

struct CgFace {
    int index;
    int count;
    vec3 own;
    ivec3 block;
    vec3 lo;
    vec3 hi;
    int n;
    float ns;
    int u;
    int v;
    vec4 sprite;
    int first;
};

int cgFaceTexel(int face) {
    return BufferStartOffsets.x + face * PER_FACE_INCREMENT;
}

int cgFaceQuad(int face) {
    return int(texelFetch(TerrainVertexBuffer, cgFaceTexel(face) + 1).y);
}

vec3 cgCorner(int quad, int corner) {
    return uintBitsToFloat(texelFetch(TerrainVertexBuffer, BufferStartOffsets.y + quad * PER_BAKED_FACE_INCREMENT + corner * PER_BAKED_FACE_VERTEX_INCREMENT).xyz);
}

vec2 cgCornerUV(int quad, int corner) {
    int texel = BufferStartOffsets.y + quad * PER_BAKED_FACE_INCREMENT + corner * PER_BAKED_FACE_VERTEX_INCREMENT;
    return vec2(uintBitsToFloat(texelFetch(TerrainVertexBuffer, texel).w), uintBitsToFloat(texelFetch(TerrainVertexBuffer, texel + 1).x));
}

bool cgProbeShape(vec3 c0, vec3 c2) {
    vec3 lo = min(c0, c2);
    vec3 hi = max(c0, c2);
    vec3 inset = abs(lo - CG_PROBE_INSET) + abs(hi - (1.0 - CG_PROBE_INSET));
    int n = hi.x - lo.x < CG_EPS ? 0 : hi.y - lo.y < CG_EPS ? 1 : hi.z - lo.z < CG_EPS ? 2 : -1;
    return n >= 0 && inset[(n + 1) % 3] < 0.0001 && inset[(n + 2) % 3] < 0.0001;
}

bool cgIsProbe(int quad) {
    return cgProbeShape(cgCorner(quad, 0), cgCorner(quad, 2));
}

int cgKey(ivec3 block) {
    return block.x + block.y * 16 + block.z * 256;
}

int cgBlockKey(uint packed) {
    return cgKey(ivec3(round(unpackPosition(int(packed)))));
}

int cgKeyAt(int face) {
    return cgBlockKey(texelFetch(TerrainVertexBuffer, cgFaceTexel(face)).x);
}

bool cgInSection(ivec3 block) {
    return all(greaterThanEqual(block, ivec3(0))) && all(lessThanEqual(block, ivec3(15)));
}

int cgFlatAxis(vec3 extent) {
    return extent.x < CG_EPS ? 0 : extent.y < CG_EPS ? 1 : extent.z < CG_EPS ? 2 : -1;
}

int cgSearch(CgFace f, int start, int key) {
    start = clamp(start, 0, f.count - 1);
    bool up = key > cgKeyAt(start);
    int lo = up ? start + 1 : 0;
    int hi = up ? f.count : start;
    int base = start;
    int step = up ? 1 : -1;
    for (int r = 0; r < 3; r++) {
        int ahead = 0;
        for (int j = 0; j < 7; j++) {
            int p = base + (step << j);
            bool less = cgKeyAt(clamp(p, 0, f.count - 1)) < key;
            ahead += int(p >= 0 && p < f.count && less == up);
        }
        if (ahead < 7) {
            int stop = base + (step << ahead);
            int last = ahead == 0 ? base : base + (step << max(ahead - 1, 0));
            lo = up ? last + 1 : max(stop, -1) + 1;
            hi = up ? min(stop, f.count) : last;
            break;
        }
        base += step << 6;
        lo = up ? base + 1 : lo;
        hi = up ? hi : base;
        step <<= 7;
    }
    for (int i = 0; i < 12 && lo < hi; i++) {
        int len = hi - lo;
        int below = 0;
        for (int j = 1; j < 8; j++) {
            below += int(cgKeyAt(lo + len * j / 8) < key);
        }
        int next = below == 0 ? lo : lo + len * below / 8 + 1;
        hi = below == 7 ? hi : lo + len * (below + 1) / 8;
        lo = next;
    }
    return lo;
}

int cgLowerBound(CgFace f, int key) {
    return key == cgKey(f.block) ? f.first : cgSearch(f, f.index, key);
}

bool cgSpriteCorners(vec4 sprite, out ivec2 lo, out ivec2 hi) {
    vec2 size = vec2(TextureSize);
    lo = ivec2(floor(sprite.xy * size + 0.5));
    hi = ivec2(floor(sprite.zw * size - 0.5));
    return all(greaterThanEqual(lo, ivec2(0))) && all(lessThan(hi, TextureSize)) && all(greaterThan(hi, lo));
}

bool cgMarked(vec4 sprite) {
    ivec2 lo;
    ivec2 hi;
    if (!cgSpriteCorners(sprite, lo, hi)) {
        return false;
    }
    float a = round(texelFetch(Sampler0, lo, 0).a * 255.0);
    float b = round(texelFetch(Sampler0, hi, 0).a * 255.0);
    return a == b && (a == 254.0 || a == 201.0 || a == 162.0);
}

bool cgQuadGeom(int quad, vec3 offset, int n, out vec3 glo, out vec3 ghi, out float ns, out vec2 p0, out mat2 plane, out bool probe) {
    vec3 c0 = cgCorner(quad, 0);
    vec3 c1 = cgCorner(quad, 1);
    vec3 c2 = cgCorner(quad, 2);
    probe = cgProbeShape(c0, c2);
    glo = min(c0, c2) + offset;
    ghi = max(c0, c2) + offset;
    ns = 0.0;
    int u = (n + 1) % 3;
    int v = (n + 2) % 3;
    p0 = vec2(c0[u], c0[v]);
    plane = mat2(vec2(c1[u], c1[v]) - p0, vec2(c2[u], c2[v]) - p0);
    if (probe || cgFlatAxis(ghi - glo) != n || abs(c1[n] - c0[n]) > CG_EPS) {
        return false;
    }
    float det = determinant(plane);
    if (abs(det) < CG_EPS * CG_EPS) {
        return false;
    }
    ns = sign(det);
    return true;
}

vec4 cgQuadSprite(int quad, vec2 p0, mat2 plane, out mat2 uvPerPlane) {
    vec2 t0 = cgCornerUV(quad, 0);
    uvPerPlane = mat2(cgCornerUV(quad, 1) - t0, cgCornerUV(quad, 2) - t0) * inverse(plane);
    vec2 a = t0 - uvPerPlane * p0;
    vec2 b = a + uvPerPlane * vec2(1.0);
    return vec4(min(a, b), max(a, b));
}

// the pane end and cap textures are copies of their glass texture with the same corner texels, so they connect as that glass
bool cgSameGlass(vec4 a, vec4 b, vec4 tolerance) {
    if (all(lessThan(abs(a - b), tolerance))) {
        return true;
    }
    ivec2 aLo;
    ivec2 aHi;
    ivec2 bLo;
    ivec2 bHi;
    return cgSpriteCorners(a, aLo, aHi) && cgSpriteCorners(b, bLo, bHi) && aHi - aLo == bHi - bLo && texelFetch(Sampler0, aLo, 0) == texelFetch(Sampler0, bLo, 0) && texelFetch(Sampler0, aHi, 0) == texelFetch(Sampler0, bHi, 0);
}

bool cgMatch(CgFace f, ivec3 block, vec4 box, float minOverlap, int start, out int first, out vec4 matched) {
    int key = cgKey(block);
    first = cgSearch(f, start, key);
    matched = vec4(0.0);
    vec4 tolerance = vec4(0.5) / vec4(TextureSize.xyxy);
    vec3 glo;
    vec3 ghi;
    float ns;
    vec2 p0;
    mat2 plane;
    mat2 uvPerPlane;
    bool probe;
    for (int k = 0; k < CG_MAX_SCAN && first + k < f.count; k++) {
        int texel = cgFaceTexel(first + k);
        uint pos = texelFetch(TerrainVertexBuffer, texel).x;
        if (cgBlockKey(pos) != key) {
            return false;
        }
        int quad = int(texelFetch(TerrainVertexBuffer, texel + 1).y);
        if (cgQuadGeom(quad, unpackPosition(int(pos)) - f.own, f.n, glo, ghi, ns, p0, plane, probe) && ns == f.ns && abs(glo[f.n] - f.lo[f.n]) < CG_EPS && min(ghi[f.u], box.y) - max(glo[f.u], box.x) >= minOverlap && min(ghi[f.v], box.w) - max(glo[f.v], box.z) >= minOverlap) {
            matched = cgQuadSprite(quad, p0, plane, uvPerPlane);
            if (cgSameGlass(matched, f.sprite, tolerance)) {
                return true;
            }
        }
        if (probe) {
            k += CG_PROBE_RUN - 1;
        }
    }
    return false;
}

bool cgExposed(CgFace f, int w, float d, int e) {
    int key = cgKey(f.block);
    int first = cgLowerBound(f, key);
    float boundary = d > 0.0 ? 1.0 : 0.0;
    vec3 glo;
    vec3 ghi;
    float ns;
    vec2 p0;
    mat2 plane;
    bool probe;
    for (int k = 0; k < CG_MAX_SCAN && first + k < f.count; k++) {
        int texel = cgFaceTexel(first + k);
        if (cgBlockKey(texelFetch(TerrainVertexBuffer, texel).x) != key) {
            return false;
        }
        int quad = int(texelFetch(TerrainVertexBuffer, texel + 1).y);
        if (cgQuadGeom(quad, vec3(0.0), w, glo, ghi, ns, p0, plane, probe) && ns == d && abs(glo[w] - boundary) < CG_SIDE_EPS && min(ghi[e], f.hi[e]) - max(glo[e], f.lo[e]) > CG_EPS) {
            return true;
        }
        if (probe) {
            k += CG_PROBE_RUN - 1;
        }
    }
    return false;
}

bool cgHasFaces(CgFace f, ivec3 block) {
    int key = cgKey(block);
    int first = cgLowerBound(f, key);
    return first < f.count && cgKeyAt(first) == key;
}

bool cgHasSide(CgFace f, ivec3 block, int w, float d) {
    int key = cgKey(block);
    int first = cgLowerBound(f, key);
    float boundary = d > 0.0 ? 1.0 : 0.0;
    vec3 glo;
    vec3 ghi;
    float ns;
    vec2 p0;
    mat2 plane;
    bool probe;
    for (int k = 0; k < CG_MAX_SCAN && first + k < f.count; k++) {
        int texel = cgFaceTexel(first + k);
        if (cgBlockKey(texelFetch(TerrainVertexBuffer, texel).x) != key) {
            return false;
        }
        int quad = int(texelFetch(TerrainVertexBuffer, texel + 1).y);
        if (cgQuadGeom(quad, vec3(0.0), w, glo, ghi, ns, p0, plane, probe) && ns == d && abs(glo[w] - boundary) < CG_SIDE_EPS) {
            return true;
        }
        if (probe) {
            k += CG_PROBE_RUN - 1;
        }
    }
    return false;
}

// probes are the last 6 elements of block/connected_glass.json and block/template_glass_pane_post.json: one face each in direction index order, inset 0.01 from the block edges
bool cgProbe(CgFace f, ivec3 block, int w, float d, out ivec4 deficit) {
    deficit = ivec4(0);
    int index = w == 1 ? (d > 0.0 ? 1 : 0) : w == 2 ? (d > 0.0 ? 3 : 2) : (d > 0.0 ? 5 : 4);
    int key = cgKey(block);
    int first = cgLowerBound(f, key);
    for (int k = 0; k < 8 && first + k + CG_PROBE_RUN <= f.count; k++) {
        int texel = cgFaceTexel(first + k);
        if (cgBlockKey(texelFetch(TerrainVertexBuffer, texel).x) != key) {
            return false;
        }
        if (!cgIsProbe(int(texelFetch(TerrainVertexBuffer, texel + 1).y))) {
            continue;
        }
        uint shades = texelFetch(TerrainVertexBuffer, cgFaceTexel(first + k + index)).z;
        for (int c = 0; c < 4; c++) {
            deficit[c] = int(round((1.0 - float((shades >> uint(8 * c)) & 0xFFu) / 255.0 / CG_PROBE_SHADE) * 5.0));
        }
        return true;
    }
    return false;
}

bool cgSolidBeyond(CgFace f, ivec3 block, int w, float d) {
    ivec4 beyond;
    ivec4 behind;
    if (!cgProbe(f, block, w, d, beyond) || !cgProbe(f, block, w, -d, behind) || min(min(beyond.x, beyond.y), min(beyond.z, beyond.w)) < 1) {
        return false;
    }
    int base = behind.x + behind.y + behind.z + behind.w;
    ivec3 back = block;
    back[w] -= int(d);
    if (cgInSection(back) && !cgHasSide(f, block, w, -d) && !cgHasFaces(f, back)) {
        base -= 4;
    }
    return beyond.x + beyond.y + beyond.z + beyond.w - base >= 3;
}

bool cgConnected(CgFace f, int a, float d, out int first, out vec4 matched) {
    int w = a == 0 ? f.u : f.v;
    int e = a == 0 ? f.v : f.u;
    ivec3 block = f.block;
    block[w] += int(d);
    first = -1;
    matched = f.sprite;
    if (!cgInSection(block)) {
        return !cgExposed(f, w, d, e) && !cgSolidBeyond(f, f.block, w, d);
    }
    vec2 touch = vec2(d > 0.0 ? 1.0 : 0.0) + vec2(-2.0, 2.0) * CG_EPS;
    vec4 box = a == 0 ? vec4(touch, f.lo[e], f.hi[e]) : vec4(f.lo[e], f.hi[e], touch);
    return cgMatch(f, block, box, CG_EPS, f.index, first, matched);
}

bool cgDiagonal(CgFace f, int au, float du, int av, float dv, int hintU, int hintV) {
    int wu = au == 0 ? f.u : f.v;
    int wv = av == 0 ? f.u : f.v;
    ivec3 block = f.block;
    block[wu] += int(du);
    block[wv] += int(dv);
    if (!cgInSection(block)) {
        for (int s = 0; s < 2; s++) {
            ivec3 edge = f.block;
            edge[s == 0 ? wu : wv] += int(s == 0 ? du : dv);
            if (!cgInSection(edge)) {
                continue;
            }
            int across = s == 0 ? wv : wu;
            float step = s == 0 ? dv : du;
            return !cgHasSide(f, edge, across, step) && !cgSolidBeyond(f, edge, across, step);
        }
        return true;
    }
    vec2 point;
    point[au] = du > 0.0 ? 1.0 : 0.0;
    point[av] = dv > 0.0 ? 1.0 : 0.0;
    ivec3 stride = ivec3(1, 16, 256);
    int start = hintV >= 0 && (stride[wu] < stride[wv] || hintU < 0) ? hintV : hintU >= 0 ? hintU : f.index;
    int first;
    vec4 matched;
    return cgMatch(f, block, point.xxyy, -CG_EPS, start, first, matched);
}

uint cgFindNotch(CgFace f, uint endEdges, int axis[2], float dir[2], mat2 uvPerPlane) {
    int key = cgKey(f.block);
    vec4 tolerance = vec4(0.5) / vec4(TextureSize.xyxy);
    vec3 glo;
    vec3 ghi;
    float ns;
    vec2 p0;
    mat2 plane;
    mat2 uvp;
    bool probe;
    int first;
    vec4 matched;
    for (int i = 0; i < 4; i++) {
        if ((endEdges & (1u << uint(i))) == 0u) {
            continue;
        }
        int k = i >> 1;
        int a = axis[k];
        float d = (i & 1) == 0 ? -dir[k] : dir[k];
        int w = a == 0 ? f.u : f.v;
        int b = 1 - a;
        int e = b == 0 ? f.u : f.v;
        ivec3 block = f.block;
        block[w] += int(d);
        float line = d > 0.0 ? f.hi[w] : f.lo[w];
        for (int s = 0; s < 2; s++) {
            float se = s == 0 ? -1.0 : 1.0;
            float p = se > 0.0 ? f.hi[e] : f.lo[e];
            if (p < CG_EPS || p > 1.0 - CG_EPS) {
                continue;
            }
            vec2 span = vec2(0.0);
            for (int j = 0; j < CG_MAX_SCAN && f.first + j < f.count; j++) {
                int face = f.first + j;
                int texel = cgFaceTexel(face);
                if (cgBlockKey(texelFetch(TerrainVertexBuffer, texel).x) != key) {
                    break;
                }
                if (face == f.index) {
                    continue;
                }
                int quad = int(texelFetch(TerrainVertexBuffer, texel + 1).y);
                if (cgQuadGeom(quad, vec3(0.0), f.n, glo, ghi, ns, p0, plane, probe) && ns == f.ns && abs(glo[f.n] - f.lo[f.n]) < CG_EPS && abs((d > 0.0 ? ghi[w] : glo[w]) - line) < CG_EPS && abs((se > 0.0 ? glo[e] : ghi[e]) - p) < CG_EPS && cgSameGlass(cgQuadSprite(quad, p0, plane, uvp), f.sprite, tolerance)) {
                    span = vec2(glo[e], ghi[e]);
                    break;
                }
                if (probe) {
                    j += CG_PROBE_RUN - 1;
                }
            }
            if (span.y - span.x < CG_EPS) {
                continue;
            }
            vec2 touch = vec2(d > 0.0 ? 1.0 : 0.0) + vec2(-2.0, 2.0) * CG_EPS;
            vec4 box = a == 0 ? vec4(touch, span.x, span.y) : vec4(span.x, span.y, touch);
            if (cgMatch(f, block, box, CG_EPS, f.index, first, matched)) {
                continue;
            }
            int kk = 1 - k;
            float m = uvPerPlane[b][kk];
            float size = round((f.sprite.zw - f.sprite.xy)[kk] * float(TextureSize[kk]));
            uint pos = uint(round((m > 0.0 ? p : 1.0 - p) * size));
            return CG_NOTCH | (kk == 1 ? CG_NOTCH_V : 0u) | (se * m > 0.0 ? CG_NOTCH_HIGH : 0u) | (pos << CG_NOTCH_POS_SHIFT) | (uint(i) << CG_NOTCH_EDGE_SHIFT);
        }
    }
    return 0u;
}

uint cgFindEdges(CgFace f, mat2 uvPerPlane) {
    int axis[2];
    float dir[2];
    for (int k = 0; k < 2; k++) {
        axis[k] = abs(uvPerPlane[0][k]) >= abs(uvPerPlane[1][k]) ? 0 : 1;
        dir[k] = sign(uvPerPlane[axis[k]][k]);
    }
    vec4 tolerance = vec4(0.5) / vec4(TextureSize.xyxy);
    uint edges = 0u;
    uint endEdges = 0u;
    int firsts[4];
    for (int i = 0; i < 4; i++) {
        int k = i >> 1;
        vec4 matched;
        if (!cgConnected(f, axis[k], (i & 1) == 0 ? -dir[k] : dir[k], firsts[i], matched)) {
            edges |= 1u << uint(i);
        } else if (!all(lessThan(abs(matched - f.sprite), tolerance))) {
            endEdges |= 1u << uint(i);
        }
    }
    for (int c = 0; c < 4; c++) {
        int cu = c & 1;
        int cv = c >> 1;
        if ((edges & ((1u << uint(cu)) | (4u << uint(cv)))) != 0u) {
            continue;
        }
        if (!cgDiagonal(f, axis[0], cu == 0 ? -dir[0] : dir[0], axis[1], cv == 0 ? -dir[1] : dir[1], firsts[cu], firsts[2 + cv])) {
            edges |= 16u << uint(c);
        }
    }
    return edges | cgFindNotch(f, endEdges, axis, dir, uvPerPlane);
}

bool cgHasCap(CgFace f, ivec3 block, float boundary, float gap, vec3 lo, vec3 hi) {
    int key = cgKey(block);
    int first = cgLowerBound(f, key);
    for (int k = 0; k < CG_MAX_SCAN && first + k < f.count; k++) {
        int texel = cgFaceTexel(first + k);
        if (cgBlockKey(texelFetch(TerrainVertexBuffer, texel).x) != key) {
            return false;
        }
        int quad = int(texelFetch(TerrainVertexBuffer, texel + 1).y);
        vec3 c0 = cgCorner(quad, 0);
        vec3 c2 = cgCorner(quad, 2);
        bool probe = cgProbeShape(c0, c2);
        if (abs(c2.y - c0.y) < CG_SIDE_EPS && abs(c0.y - boundary) < gap && all(lessThan(abs(min(c0, c2).xz - lo.xz) + abs(max(c0, c2).xz - hi.xz), vec2(CG_EPS)))) {
            return true;
        }
        if (probe) {
            k += CG_PROBE_RUN - 1;
        }
    }
    return false;
}

// the unculled caps in block/template_glass_pane_*.json sit 0.01 model units inside the block, between CG_SIDE_EPS and CG_EPS
bool cgHiddenCap(int face) {
    int quad = cgFaceQuad(face);
    vec3 c0 = cgCorner(quad, 0);
    vec3 c2 = cgCorner(quad, 2);
    float boundary = c0.y > 0.5 ? 1.0 : 0.0;
    float gap = abs(c0.y - boundary);
    if (abs(c2.y - c0.y) > CG_SIDE_EPS || gap < CG_SIDE_EPS || gap > CG_EPS) {
        return false;
    }
    vec3 own = unpackPosition(int(texelFetch(TerrainVertexBuffer, cgFaceTexel(face)).x));
    CgFace f = CgFace(face, (BufferStartOffsets.y - BufferStartOffsets.x) / PER_FACE_INCREMENT, own, ivec3(round(own)), min(c0, c2), max(c0, c2), 1, 0.0, 2, 0, vec4(0.0), 0);
    f.first = cgSearch(f, face, cgKey(f.block));
    if (cgHasCap(f, f.block, boundary, CG_SIDE_EPS, f.lo, f.hi)) {
        return true;
    }
    ivec3 next = f.block;
    next.y += boundary > 0.5 ? 1 : -1;
    return !cgInSection(next) || cgHasCap(f, next, 1.0 - boundary, CG_EPS, f.lo, f.hi);
}

void cgSetup(int vertexID, vec3 shift) {
    cgSprite = vec4(0.0);
    cgEdges = 0u;
    int cornerID = vertexID & 3;
    // corners 1 and 3 are never the provoking vertex of the 0-1-2 / 2-3-0 triangles, so their flat outputs are unused
    if ((cornerID & 1) == 1) {
        return;
    }
    int face = vertexID >> 2;
    int quad = cgFaceQuad(face);
    vec3 c0 = cgCorner(quad, 0);
    vec3 c1 = cgCorner(quad, 1);
    vec3 c2 = cgCorner(quad, 2);
    int n = cgFlatAxis(abs(c2 - c0));
    if (n < 0) {
        return;
    }
    vec3 own = unpackPosition(int(texelFetch(TerrainVertexBuffer, cgFaceTexel(face)).x));
    vec3 camera = -transpose(mat3(ModelViewMat)) * ModelViewMat[3].xyz;
    if (dot(cross(c1 - c0, c2 - c0), camera - (c0 + own + shift)) <= 0.0) {
        return;
    }
    mat4 clip = ProjMat * ModelViewMat;
    vec4 q0 = clip * vec4(c0 + own + shift, 1.0);
    vec4 q1 = clip * vec4(c1 + own + shift, 1.0);
    vec4 q2 = clip * vec4(c2 + own + shift, 1.0);
    vec4 q3 = clip * vec4(c0 + c2 - c1 + own + shift, 1.0);
    vec2 below = vec2(lessThan(q0.xy, -q0.ww)) * vec2(lessThan(q1.xy, -q1.ww)) * vec2(lessThan(q2.xy, -q2.ww)) * vec2(lessThan(q3.xy, -q3.ww));
    vec2 above = vec2(greaterThan(q0.xy, q0.ww)) * vec2(greaterThan(q1.xy, q1.ww)) * vec2(greaterThan(q2.xy, q2.ww)) * vec2(greaterThan(q3.xy, q3.ww));
    if (any(greaterThan(below + above, vec2(0.0)))) {
        return;
    }
    vec3 lo;
    vec3 hi;
    float ns;
    vec2 p0;
    mat2 plane;
    mat2 uvPerPlane;
    bool probe;
    if (!cgQuadGeom(quad, vec3(0.0), n, lo, hi, ns, p0, plane, probe)) {
        return;
    }
    vec4 sprite = cgQuadSprite(quad, p0, plane, uvPerPlane);
    if (!cgMarked(sprite)) {
        return;
    }
    #ifdef OIT_DEPTH_BOUNDS
    cgSprite = sprite;
    return;
    #endif
    CgFace f = CgFace(face, (BufferStartOffsets.y - BufferStartOffsets.x) / PER_FACE_INCREMENT, own, ivec3(round(own)), lo, hi, n, ns, (n + 1) % 3, (n + 2) % 3, sprite, 0);
    f.first = cgSearch(f, face, cgKey(f.block));
    cgSprite = sprite;
    cgEdges = CG_ACTIVE | cgFindEdges(f, uvPerPlane);
}

void main() {
    VertexData vertexData = decodeVertex(TerrainVertexBuffer, BufferStartOffsets, gl_VertexIndex);

    vec3 pos = vertexData.position + (ChunkPosition - CameraBlockPos) + CameraOffset;
    // every glass, probe and cap face uses a translucent sprite, so the solid pipeline (the only one without ALPHA_CUTOUT) never draws one
    #ifdef ALPHA_CUTOUT
    if (cgIsProbe(cgFaceQuad(gl_VertexIndex >> 2))) {
        gl_Position = vec4(2.0, 2.0, 2.0, 1.0);
        cgSprite = vec4(0.0);
        cgEdges = 0u;
    } else {
        gl_Position = cgHiddenCap(gl_VertexIndex >> 2) ? vec4(2.0, 2.0, 2.0, 1.0) : ProjMat * ModelViewMat * vec4(pos, 1.0);
        cgSetup(gl_VertexIndex, pos - vertexData.position);
    }
    #else
    gl_Position = ProjMat * ModelViewMat * vec4(pos, 1.0);
    cgSprite = vec4(0.0);
    cgEdges = 0u;
    #endif

    sphericalVertexDistance = fog_spherical_distance(pos);
    cylindricalVertexDistance = fog_cylindrical_distance(pos);
    #ifndef OIT_ALPHA_ONLY
    vertexColor = vertexData.color * sample_lightmap(Sampler2, vertexData.UV2);
    #else
    vertexColor = vertexData.color;
    #endif
    texCoord0 = vertexData.UV0;

    const float chunkFullyVisibleRange = 16.0;
    float dist = length(pos);
    chunkVisibility = mix(1.0, ChunkVisibility, clamp((dist - chunkFullyVisibleRange) / chunkFullyVisibleRange, 0.0, 1.0));
}
