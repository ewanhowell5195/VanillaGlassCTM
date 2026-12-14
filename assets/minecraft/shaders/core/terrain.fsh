#version 330
#extension GL_ARB_separate_shader_objects : require

#include <minecraft:fog.glsl>
#include <minecraft:globals.glsl>
#include <minecraft:texture_sampling.glsl>
#include <minecraft:oit.glsl>
#include <minecraft:terrainglobals.glsl>
#include <minecraft:connected_glass.glsl>
#ifndef MULTIDRAW_TERRAIN
    #include <minecraft:chunksection.glsl>
#endif

uniform sampler2D Sampler0;
#ifdef IMPROVED_FOG
uniform sampler2D SkySampler;
#ifdef CLOUDS_IN_FOG
uniform sampler2D CloudsSampler;
uniform sampler2D CloudsDepthSampler;
#endif
#endif

#ifdef CHECK_WATER_MASK
uniform sampler2D WaterMaskSampler;
#endif

layout(location = 0) in float sphericalVertexDistance;
layout(location = 1) in float cylindricalVertexDistance;
layout(location = 2) in vec4 vertexColor;
layout(location = 3) in vec2 texCoord0;
layout(location = 4) in float chunkVisibility;
layout(location = 5) flat in vec4 cgSprite;
layout(location = 6) flat in uint cgEdges;

#ifndef OIT_ALPHA_ONLY
layout(location = 0) out vec4 fragColor;
#endif

const float ENVIRONMENTAL_BACKGROUND_BLEND_START = 0.9;

vec4 cgFetch(vec2 p, ivec2 origin, ivec2 size, int ring) {
    ivec2 q = clamp(ivec2(floor(p)), ivec2(0), size - 1);
    bool keep = false;
    if ((cgEdges & CG_NOTCH) != 0u) {
        int axis = (cgEdges & CG_NOTCH_V) != 0u ? 1 : 0;
        int pos = int((cgEdges >> CG_NOTCH_POS_SHIFT) & 0xFFFu);
        bool high = (cgEdges & CG_NOTCH_HIGH) != 0u;
        int edge = int(cgEdges >> CG_NOTCH_EDGE_SHIFT) & 3;
        int start = high ? pos - ring : pos;
        int across = q[1 - axis];
        bool inEdge = (edge & 1) == 0 ? across < ring : across >= size[1 - axis] - ring;
        if (inEdge && q[axis] >= start && q[axis] < start + ring) {
            q[axis] += high ? size[axis] - pos : -pos;
            keep = true;
        }
    }
    bvec4 strip = bvec4(q.x < ring, q.x >= size.x - ring, q.y < ring, q.y >= size.y - ring);
    for (int i = 0; i < 4; i++) {
        keep = keep || (strip[i] && (cgEdges & (1u << uint(i))) != 0u) || ((cgEdges & (16u << uint(i))) != 0u && strip[i & 1] && strip[2 + (i >> 1)]);
    }
    if (!keep) {
        q += ring * ivec2(int(strip.x) - int(strip.y), int(strip.z) - int(strip.w));
    }
    return texelFetch(Sampler0, origin + q, 0);
}

vec4 cgSample(vec2 du, vec2 dv) {
    vec2 texels = vec2(TextureSize);
    ivec2 origin = ivec2(round(cgSprite.xy * texels));
    ivec2 size = ivec2(round((cgSprite.zw - cgSprite.xy) * texels));
    int ring = max(1, size.x / 16);
    vec2 p = texCoord0 * texels - vec2(origin);
    vec2 pu = du * texels;
    vec2 pv = dv * texels;
    vec2 texelScreenSize = sqrt(pu * pu + pv * pv);
    float footprint = max(texelScreenSize.x, texelScreenSize.y);
    float blend = smoothstep(1.0, 2.0, footprint);
    vec4 nearColor = vec4(0.0);
    vec4 farColor = vec4(0.0);
    if (blend < 1.0) {
        vec2 center = round(p) - 0.5;
        vec2 s = center + clamp((p - center - 0.5) / texelScreenSize + 0.5, 0.0, 1.0) - 0.5;
        vec2 base = floor(s) + 0.5;
        vec2 w = s + 0.5 - base;
        vec4 top = mix(cgFetch(base, origin, size, ring), cgFetch(base + vec2(1.0, 0.0), origin, size, ring), w.x);
        vec4 bottom = mix(cgFetch(base + vec2(0.0, 1.0), origin, size, ring), cgFetch(base + vec2(1.0), origin, size, ring), w.x);
        nearColor = mix(top, bottom, w.y);
    }
    if (blend > 0.0) {
        ivec2 count = ivec2(clamp(ceil(vec2(length(pu), length(pv))), vec2(2.0), vec2(8.0)));
        for (int i = 0; i < count.x; i++) {
            for (int j = 0; j < count.y; j++) {
                vec2 o = (vec2(i, j) + 0.5) / vec2(count) - 0.5;
                farColor += cgFetch(p + pu * o.x + pv * o.y, origin, size, ring);
            }
        }
        farColor /= float(count.x * count.y);
    }
    return mix(nearColor, farColor, blend);
}

#ifdef IMPROVED_FOG
vec3 sampleBackgroundColor(ivec2 pixelCoords) {
    vec3 skyColor = texelFetch(SkySampler, pixelCoords, 0).rgb;
    #ifdef CLOUDS_IN_FOG
    vec4 cloudColor = texelFetch(CloudsSampler, pixelCoords, 0);
    float cloudDepth = texelFetch(CloudsDepthSampler, pixelCoords, 0).r;
    float cloudsBehind = step(cloudDepth, gl_FragCoord.z);
    return mix(skyColor, cloudColor.rgb / (cloudColor.a > 0.0 ? cloudColor.a : 1.0), cloudColor.a * cloudsBehind);
    #else
    return skyColor;
    #endif
}
#endif

#ifndef OIT_ALPHA_ONLY
vec4 calculateFinalColor(vec4 color) {
    float environmentalValue = linear_fog_value(sphericalVertexDistance, FogEnvironmentalStart, FogEnvironmentalEnd);
    float renderDistanceValue = linear_fog_value(cylindricalVertexDistance, FogRenderDistanceStart, FogRenderDistanceEnd);

    float environmentalBackgroundValue = smoothstep(ENVIRONMENTAL_BACKGROUND_BLEND_START, 1.0, environmentalValue);

    float fogValue = max(environmentalValue, renderDistanceValue);

    float backgroundFogValue = max(environmentalBackgroundValue, renderDistanceValue);

    if (backgroundFogValue > 0.0 || chunkVisibility < 1.0) {
        #ifdef IMPROVED_FOG
        vec3 backgroundColor = sampleBackgroundColor(ivec2(gl_FragCoord.xy));
        vec3 targetColor = mix(FogColor.rgb, backgroundColor, backgroundFogValue);
        #else
        vec3 backgroundColor = FogColor.rgb;
        vec3 targetColor = backgroundColor;
        #endif
        vec3 foggedColor = mix(color.rgb, targetColor, fogValue);
        vec3 foggedFadedColor = mix(backgroundColor, foggedColor, chunkVisibility);
        color = vec4(foggedFadedColor, color.a);
    } else {
        color.rgb = mix(color.rgb, FogColor.rgb, fogValue);
    }
    #ifdef OIT_ACCUMULATE
    color = sampleColorForAccumulation(color);
    #endif

    return color;
}
#endif

void main() {
    vec2 du = dFdx(texCoord0);
    vec2 dv = dFdy(texCoord0);
    vec4 color = ((cgEdges & CG_ACTIVE) != 0u ? cgSample(du, dv) : UseRgss == 1 ? sampleRGSS(Sampler0, texCoord0, 1.0f / TextureSize) : sampleNearest(Sampler0, texCoord0, 1.0f / TextureSize)) * vertexColor;
    #ifdef ALPHA_CUTOUT
    if (color.a < ALPHA_CUTOUT) {
        discard;
    }
    #endif

    #ifdef CHECK_WATER_MASK
    float waterMaskDepth = texelFetch(WaterMaskSampler, ivec2(gl_FragCoord.xy), 0).r;
    if (gl_FragCoord.z <= waterMaskDepth) {
        discard;
    }
    #endif

    #ifdef OIT_DEPTH_BOUNDS
    // this pass draws glass unconnected, so its frames must not count as opaque or the OIT cull hides what is behind connected seams
    if (cgSprite != vec4(0.0)) {
        color.a = min(color.a, OIT_FULLY_OPAQUE_ALPHA);
    }
    #endif

    #ifdef OIT_ALPHA_ONLY
    executeAlphaOnlyPhase(gl_FragCoord.z, color.a);
    #else
    fragColor = calculateFinalColor(color);
    #endif
}
