#include <metal_stdlib>
using namespace metal;

// Compare with the last complete frame, not the older surface we can write.
// Always restore the part the destination missed while other slots rotated.
kernel void repair(texture2d<half, access::read> src [[texture(0)]],
                   texture2d<half, access::read> previous [[texture(1)]],
                   texture2d<half, access::write> dst [[texture(2)]],
                   device atomic_uint *bounds [[buffer(0)]],
                   constant uint4 &stale [[buffer(1)]],
                   constant uint &opaque [[buffer(2)]],
                   uint2 pos [[thread_position_in_grid]],
                   uint lane [[thread_index_in_simdgroup]]) {
    uint2 size(src.get_width(), src.get_height());
    uint2 start(pos.x, pos.y * 8);
    bool changed = false;
    for (uint y = 0; y < 8; ++y) {
        uint2 p = start + uint2(0, y);
        if (any(p >= size)) break;
        half4 pixel = src.read(p);
        if (opaque) pixel.a = 1;
        bool different = any(pixel != previous.read(p));
        changed |= different;
        if (different || (all(p >= stale.xy) && all(p < stale.zw)))
            dst.write(pixel, p);
    }
    // One update per changed SIMD group. All lanes are in the same row.
    if (simd_any(changed) && lane == 0) {
        atomic_fetch_min_explicit(bounds, start.x, memory_order_relaxed);
        atomic_fetch_min_explicit(bounds + 1, start.y, memory_order_relaxed);
        atomic_fetch_max_explicit(bounds + 2, min(start.x + 32, size.x), memory_order_relaxed);
        atomic_fetch_max_explicit(bounds + 3, min(start.y + 8, size.y), memory_order_relaxed);
    }
}
