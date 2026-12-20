#include <metal_stdlib>
using namespace metal;

constant uint boundsThreads = 128;
constant uint verticesPerThread = 8;

struct DepthUniforms {
    float4 rotation; // sin(yaw), cos(yaw), sin(pitch), cos(pitch)
    float2 targetSize;
    float scale;
    uint vertexCount;
    uint partialOffset;
    uint padding0;
    uint padding1;
    uint padding2;
};

struct DepthBounds {
    float3 lower;
    float3 upper;
};

struct DepthProjection {
    float4 x;
    float4 y;
    float4 depth;
};

inline float3 rotateDepthVertex(float3 point, float4 rotation) {
    const float x = point.x * rotation.y + point.z * rotation.x;
    const float z = -point.x * rotation.x + point.z * rotation.y;
    return float3(x, point.y * rotation.w - z * rotation.z, point.y * rotation.z + z * rotation.w);
}

inline DepthBounds emptyDepthBounds() {
    return {float3(FLT_MAX), float3(-FLT_MAX)};
}

inline void reduceDepthBounds(threadgroup DepthBounds *bounds, uint lane) {
    threadgroup_barrier(mem_flags::mem_threadgroup);
    for (uint stride = boundsThreads / 2; stride > 0; stride /= 2) {
        if (lane < stride) {
            bounds[lane].lower = min(bounds[lane].lower, bounds[lane + stride].lower);
            bounds[lane].upper = max(bounds[lane].upper, bounds[lane + stride].upper);
        }
        threadgroup_barrier(mem_flags::mem_threadgroup);
    }
}

kernel void depthBoundsPartial(
    const device packed_float3 *vertices [[buffer(0)]],
    constant DepthUniforms &uniforms [[buffer(1)]],
    device DepthBounds *partial [[buffer(2)]],
    uint group [[threadgroup_position_in_grid]],
    uint lane [[thread_index_in_threadgroup]]
) {
    DepthBounds result = emptyDepthBounds();
    const uint start = group * boundsThreads * verticesPerThread + lane;
    for (uint offset = 0; offset < boundsThreads * verticesPerThread; offset += boundsThreads) {
        const uint index = start + offset;
        if (index < uniforms.vertexCount) {
            const float3 point = rotateDepthVertex(float3(vertices[index]), uniforms.rotation);
            result.lower = min(result.lower, point);
            result.upper = max(result.upper, point);
        }
    }

    threadgroup DepthBounds bounds[boundsThreads];
    bounds[lane] = result;
    reduceDepthBounds(bounds, lane);
    if (lane == 0) {
        partial[uniforms.partialOffset + group] = bounds[0];
    }
}

kernel void depthBoundsFinal(
    const device DepthBounds *partial [[buffer(0)]],
    constant uint &count [[buffer(1)]],
    device DepthProjection &projection [[buffer(2)]],
    constant DepthUniforms &uniforms [[buffer(3)]],
    uint lane [[thread_index_in_threadgroup]]
) {
    DepthBounds result = emptyDepthBounds();
    for (uint index = lane; index < count; index += boundsThreads) {
        result.lower = min(result.lower, partial[index].lower);
        result.upper = max(result.upper, partial[index].upper);
    }

    threadgroup DepthBounds bounds[boundsThreads];
    bounds[lane] = result;
    reduceDepthBounds(bounds, lane);
    if (lane != 0) {
        return;
    }

    const float3 span = bounds[0].upper - bounds[0].lower;
    if (span.x <= 0 || span.y <= 0) {
        projection = {float4(0, 0, 0, 2), float4(0, 0, 0, 2), float4(0)};
        return;
    }

    const float3 center = bounds[0].lower + span * 0.5;
    const float magnification = uniforms.scale * min(uniforms.targetSize.x / span.x,
                                                       uniforms.targetSize.y / span.y);
    const float2 fit = magnification * 2 / uniforms.targetSize;
    const float sy = uniforms.rotation.x, cy = uniforms.rotation.y;
    const float sp = uniforms.rotation.z, cp = uniforms.rotation.w;

    // Build the orthographic transform once for all vertices in the frame.
    projection.x = float4(float3(cy, 0, sy) * fit.x, -center.x * fit.x);
    projection.y = float4(float3(sy * sp, cp, -cy * sp) * fit.y, -center.y * fit.y);
    if (span.z <= max(span.x, span.y) * 1e-12f) {
        projection.depth = float4(0, 0, 0, 1);
    } else {
        const float normalizedDepth = 0.76f / span.z;
        projection.depth = float4(float3(-sy * cp, sp, cy * cp) * normalizedDepth,
                                  0.62f - center.z * normalizedDepth);
    }
}

struct DepthVertex {
    float4 position [[position]];
};

vertex DepthVertex depthVertex(
    const device packed_float3 *vertices [[buffer(0)]],
    constant DepthProjection &projection [[buffer(2)]],
    uint index [[vertex_id]]
) {
    const float4 point = float4(float3(vertices[index]), 1);
    const float z = clamp(dot(projection.depth, point), 0.24f, 1.0f);
    return {float4(dot(projection.x, point), dot(projection.y, point), z, 1)};
}

fragment float depthFragment(DepthVertex input [[stage_in]]) {
    return input.position.z;
}
