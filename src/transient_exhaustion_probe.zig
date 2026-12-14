//! Transient-buffer probe (labelle-assembler#648, re-scoped for bgfx API 175
//! in labelle-bgfx#124).
//!
//! #648 was a fixed per-frame transient arena: an over-subscribed batch made
//! `allocTransientVertexBuffer` assert (Debug) or truncate (release). The fix
//! chunks every triangle submit against `getAvailTransientVertexBuffer` and
//! drops + counts whatever does not fit.
//!
//! bgfx API 175 replaced that arena with one that grows on demand
//! (`Init.limits.minTransientVbSize` is a minimum; one allocation is capped at
//! 1 GiB). A batch that used to exhaust the arena now has to be drawn in full,
//! so this probe drives the same production paths with a batch TWICE the old
//! fixed capacity and asserts on a real device that:
//!
//!   1. **bgfx reports room for all of it** (the arena really grows). If it
//!      does not, the pin has gone back to a fixed arena and this probe's
//!      premise is wrong: it fails rather than pass vacuously.
//!   2. **The process survives** the oversized submit (the original #648 trap).
//!   3. **Nothing is dropped**: `drop_events`, `dropped_vertices` and `warned`
//!      stay at zero through the flat path, the textured path and every
//!      material effect.
//!   4. **It was drawn in full**: bgfx's frame stats count every triangle.
//!
//! The drop-recording path itself (short allocation -> suffix dropped, counted,
//! warned once) can no longer be reached on a device without a ~1 GiB batch,
//! so it is covered deterministically by the `drainTriangles` unit tests in
//! `gfx/transient_budget.zig`, which run the same loop the submit paths use
//! against a faked short allocation.
//!
//! Run with:  zig build transient-exhaustion-probe
//!
//! Prints a `PROBE_RESULT:` line and sets the exit code:
//!   0 = TRANSIENT_GROWTH_OK
//!   2 = HEADLESS_INIT_FAILED      (no Vulkan/Metal device)
//!   3 = ARENA_DID_NOT_GROW        (bgfx reports less room than the batch)
//!   4 = DROP_RECORDED             (geometry was dropped)
//!   5 = NOT_DRAWN_IN_FULL         (bgfx drew fewer triangles than submitted)

const std = @import("std");
const bgfx = @import("zbgfx").bgfx;
const gfx = @import("gfx");
const Material = @import("labelle-core").backend_contract.Material;

const W: u16 = 64;
const H: u16 = 64;

/// The transient vertex capacity this probe measured on the old fixed arena
/// (bgfx API 161, default 6 MiB, this backend's vertex layout), and how far
/// past it the batch goes. Twice the old capacity is ~12 MiB of vertices:
/// far past where #648 used to trip, far below the 1 GiB allocation cap.
const OLD_FIXED_CAPACITY: usize = 314572;
const OVERSHOOT_FACTOR: usize = 2;

pub fn main() !void {
    var gpa: std.heap.SafeAllocator = .init(std.heap.smp_allocator, .{});
    defer _ = gpa.deinit();
    const allocator = gpa.allocator();

    var init: bgfx.Init = undefined;
    bgfx.initCtor(&init);
    init.type = if (@import("builtin").target.os.tag == .macos) .Metal else .Vulkan; // Vulkan/Metal support headless; OpenGL does not
    init.swapChain.width = 0;
    init.swapChain.height = 0;
    init.reset = bgfx.ResetFlags_None;
    init.swapChain.ndt = null;
    init.swapChain.nwh = null;
    init.platformData.context = null;

    if (!bgfx.init(&init)) {
        std.debug.print("PROBE_RESULT: HEADLESS_INIT_FAILED\n", .{});
        std.process.exit(2);
    }
    std.debug.print("PROBE: headless init OK — renderer={s}\n", .{@tagName(bgfx.getRendererType())});

    const rt = bgfx.createTexture2D(W, H, false, 1, .RGBA8, bgfx.TextureFlags_Rt, null, 0);
    var handles = [_]bgfx.TextureHandle{rt};
    const fb = bgfx.createFrameBufferFromHandles(1, &handles, false);
    bgfx.setViewFrameBuffer(0, fb);
    bgfx.setViewRect(0, 0, 0, W, H, 0.0, 1.0);
    bgfx.setViewClear(0, bgfx.ClearFlags_Color | bgfx.ClearFlags_Depth, 0x000000ff, 1.0, 0);
    bgfx.touch(0);
    _ = bgfx.frame(0);

    // Warm the shader/layout state up on a trivial batch so the big frame
    // measures the arena and not first-use initialization.
    gfx.submitFlatTriangles(&triangle(0.0));
    _ = bgfx.frame(0);

    const want_raw = OLD_FIXED_CAPACITY * OVERSHOOT_FACTOR;
    const want = want_raw - (want_raw % 3);
    const want_u32: u32 = @intCast(want);

    const capacity = gfx.availTransientVertices(want_u32);
    std.debug.print("PROBE: transient vertex room for a {d}-vertex batch = {d}\n", .{ want, capacity });
    if (capacity < want_u32) {
        std.debug.print(
            "PROBE_RESULT: ARENA_DID_NOT_GROW (room {d} < batch {d}; fixed arena again? see the drop tests)\n",
            .{ capacity, want },
        );
        std.process.exit(3);
    }

    const verts = try allocator.alloc(@TypeOf(triangle(0.0)[0]), want);
    defer allocator.free(verts);
    for (0..want / 3) |t| {
        const tri = triangle(@as(f32, @floatFromInt(t % 32)) * 0.01);
        verts[t * 3 + 0] = tri[0];
        verts[t * 3 + 1] = tri[1];
        verts[t * 3 + 2] = tri[2];
    }

    // Flat path.
    std.debug.print("PROBE: submitting {d} vertices ({d}x the old fixed arena)\n", .{ want, OVERSHOOT_FACTOR });
    gfx.submitFlatTriangles(verts);
    _ = bgfx.frame(0);
    std.debug.print("PROBE: survived the oversized submit (no assert)\n", .{});
    try expectNoDrops("flat");
    try expectDrawn("flat", want / 3);

    // Textured path, same batch.
    const white = [4]u8{ 255, 255, 255, 255 };
    const texture = bgfx.createTexture2D(1, 1, false, 1, .RGBA8, 0, bgfx.copy(&white, 4), 0);
    gfx.submitTexturedTriangles(verts, texture);
    _ = bgfx.frame(0);
    try expectNoDrops("textured");
    try expectDrawn("textured", want / 3);

    // Material dispatch, including a valid LUT so palette_swap cannot silently
    // fall back to the textured path. Each effect draws one quad in the same
    // frame as an oversized flat batch, and none of it may be dropped.
    const pixels = try allocator.dupe(u8, &white);
    defer allocator.free(pixels);
    const sprite = try gfx.uploadTexture(.{ .pixels = pixels, .width = 1, .height = 1 });

    inline for (.{ .flash, .palette_swap, .dissolve, .outline }) |effect| {
        const material: Material = .{ .effect = effect, .uniforms = .{
            .aux_texture = sprite.id.toInt(),
            .aux_count = 1,
        } };
        const rect = gfx.Rectangle{ .x = 0, .y = 0, .width = 1, .height = 1 };
        const origin = gfx.Vector2{ .x = 0, .y = 0 };
        gfx.submitFlatTriangles(verts);
        gfx.drawTextureProMaterial(sprite, rect, rect, origin, 0, gfx.white, material);
        _ = bgfx.frame(0);
        try expectNoDrops(@tagName(effect));
        try expectDrawn(@tagName(effect), want / 3 + 2);
        std.debug.print("PROBE: {s} rendered after an oversized batch, nothing dropped\n", .{@tagName(effect)});
    }

    std.debug.print("PROBE_RESULT: TRANSIENT_GROWTH_OK\n", .{});
    bgfx.destroyTexture(texture);
    gfx.unloadTexture(sprite);
    gfx.shutdownPrograms();
    bgfx.destroyFrameBuffer(fb);
    bgfx.destroyTexture(rt);
    _ = bgfx.frame(0);
    bgfx.shutdown();
}

fn expectNoDrops(what: []const u8) !void {
    const stats = gfx.transientDropStats();
    std.debug.print(
        "PROBE: {s}: drop_events={d} dropped_vertices={d} warned={}\n",
        .{ what, stats.drop_events, stats.dropped_vertices, stats.warned },
    );
    if (stats.drop_events != 0 or stats.dropped_vertices != 0 or stats.warned) {
        std.debug.print("PROBE_RESULT: DROP_RECORDED ({s})\n", .{what});
        std.process.exit(4);
    }
}

/// Reads bgfx's per-frame primitive count for the batch frame. bgfx renders a
/// frame on the NEXT `bgfx.frame` call (the API thread runs one frame ahead),
/// so one empty frame is pushed first; its stats then describe the batch.
fn expectDrawn(what: []const u8, triangles: usize) !void {
    _ = bgfx.frame(0);
    const drawn = bgfx.getStats().*.numPrims[0]; // Topology::TriList
    std.debug.print("PROBE: {s}: bgfx drew {d} triangles (need >= {d})\n", .{ what, drawn, triangles });
    if (drawn < triangles) {
        std.debug.print("PROBE_RESULT: NOT_DRAWN_IN_FULL ({s}: {d} < {d} triangles)\n", .{ what, drawn, triangles });
        std.process.exit(5);
    }
}

fn triangle(off: f32) [3]gfx.PosTexColorVertex {
    return .{
        .{ .x = -0.5 + off, .y = -0.5, .u = 0, .v = 0, .abgr = 0xff0000ff },
        .{ .x = 0.5 + off, .y = -0.5, .u = 1, .v = 0, .abgr = 0xff00ff00 },
        .{ .x = 0.0 + off, .y = 0.5, .u = 0.5, .v = 1, .abgr = 0xffff0000 },
    };
}
