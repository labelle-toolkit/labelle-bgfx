//! Real GPU regression: per-instance values, named reflection, texture ABA,
//! fallback and context recreation through the production entry points.
//!
//! `LABELLE_BGFX_RENDERER=opengl` (or `gles`) runs `glMain` instead: a game
//! material whose GLSL/ESSL fails to compile on the GPU must degrade to a plain
//! sprite rather than abort the game (labelle-bgfx#171). GL has no surfaceless
//! path, so that check renders into an invisible window and reads bgfx's
//! asynchronous screenshot back.
const std = @import("std");
const gfx = @import("gfx");
const window = @import("window");
const core = @import("labelle-core");
const bgfx = @import("zbgfx").bgfx;

const sm = core.shader_material;
fn descriptor() sm.Descriptor {
    return .{ .shaders = .{ .glsl = @embedFile("fixtures/shader_material/fs_flash_glsl.bin"), .essl = @embedFile("fixtures/shader_material/fs_flash_essl.bin"), .spv = @embedFile("fixtures/shader_material/fs_flash_spv.bin"), .mtl = @embedFile("fixtures/shader_material/fs_flash_mtl.bin") }, .parameters = &.{ .{ .name = "u_material_color", .defaults = &.{ 1, 0, 0, 1 } }, .{ .name = "u_material_params", .defaults = &.{ 1, 0, 0, 0 } } } };
}
/// `descriptor()` with GLSL/ESSL that fail to compile (`sabotaged_by_test`,
/// see the fixtures README) and the working SPIR-V/Metal flash shader.
fn brokenGlDescriptor() sm.Descriptor {
    var desc = descriptor();
    desc.label = "broken_gl";
    desc.shaders.glsl = @embedFile("fixtures/shader_material/fs_broken_glsl.bin");
    desc.shaders.essl = @embedFile("fixtures/shader_material/fs_broken_essl.bin");
    return desc;
}
fn expectError(comptime expected: anyerror, result: anytype) !void {
    if (result) |_| return error.ExpectedFailure else |err| if (err != expected) return err;
}
fn draw(texture: gfx.Texture, x: f32, y: f32, id: sm.Id) void {
    gfx.drawTextureProMaterial(texture, .{ .x = 0, .y = 0, .width = 1, .height = 1 }, .{ .x = x, .y = y, .width = 32, .height = 32 }, .{ .x = 0, .y = 0 }, 0, gfx.white, .{ .shader = id });
}
fn pixel(image: gfx.DecodedImage, x: usize, y: usize, expected: [3]u8) !void {
    const actual = image.pixels[(y * 128 + x) * 4 ..][0..3];
    for (actual, expected) |a, e| if (@abs(@as(i32, a) - @as(i32, e)) > 4) {
        std.debug.print("pixel ({d},{d}): got {any}, expected {any}\n", .{ x, y, actual, expected });
        return error.PixelMismatch;
    };
}
pub fn main() !void {
    try std.testing.expect(!gfx.shaderMaterialSupported());
    if (requestsGl()) return glMain();
    if (!window.initHeadless(128, 64)) return error.HeadlessInitFailed;
    var active = true;
    defer if (active) window.closeWindow();
    gfx.setScreenSize(128, 64);
    gfx.setDesignSize(128, 64);
    try std.testing.expect(gfx.shaderMaterialSupported());
    var pixels = [_]u8{ 255, 255, 255, 255 };
    const decoded = gfx.DecodedImage{ .pixels = &pixels, .width = 1, .height = 1 };
    const texture = try gfx.uploadTextureFiltered(decoded, .point);
    const a = try gfx.createShaderMaterial(descriptor());
    const b = try gfx.createShaderMaterial(descriptor());
    try gfx.setShaderParameter(b, "u_material_color", &.{ 0, 1, 0, 1 });
    var bad = descriptor();
    bad.parameters = &.{ .{ .name = "u_typo" }, .{ .name = "u_material_params" } };
    try expectError(error.InvalidDescriptor, gfx.createShaderMaterial(bad));
    bad = descriptor();
    bad.parameters = &.{ .{ .name = "u_material_color", .kind = .mat4 }, .{ .name = "u_material_params" } };
    try expectError(error.ParameterShapeMismatch, gfx.createShaderMaterial(bad));
    const dead = try gfx.createShaderMaterial(descriptor());
    gfx.destroyShaderMaterial(dead);
    const lut_a = try gfx.uploadTextureFiltered(decoded, .point);
    const palette = try gfx.createShaderMaterial(.{
        .shaders = .{ .glsl = @embedFile("fixtures/shader_material/fs_palette_glsl.bin"), .essl = @embedFile("fixtures/shader_material/fs_palette_essl.bin"), .spv = @embedFile("fixtures/shader_material/fs_palette_spv.bin"), .mtl = @embedFile("fixtures/shader_material/fs_palette_mtl.bin") },
        .parameters = &.{.{ .name = "u_material_params", .defaults = &.{ 0, 0, 1, 0 } }},
        .textures = &.{.{ .name = "s_lut", .texture = lut_a.id }},
    });
    gfx.unloadTexture(lut_a);
    var blue = [_]u8{ 0, 0, 255, 255 };
    const lut_b = try gfx.uploadTextureFiltered(.{ .pixels = &blue, .width = 1, .height = 1 }, .point);
    try std.testing.expectEqual(lut_a.id, lut_b.id);
    for (0..3) |_| {
        window.clearBackground(0, 0, 0, 255);
        window.beginFrame();
        draw(texture, 0, 0, a);
        draw(texture, 32, 0, b);
        draw(texture, 64, 0, dead);
        draw(texture, 96, 0, .none);
        draw(texture, 0, 32, palette); // invalidated LUT must fallback white, not blue
        draw(texture, 32, 32, b); // unrelated material survives texture unload
        // Painter's order across programs: a material draw lands on top of
        // the plain sprite submitted before it, and under the one after it
        // (bgfx's default view mode sorted by program, burying materials).
        draw(texture, 64, 32, .none);
        draw(texture, 64, 32, a);
        draw(texture, 96, 32, a);
        draw(texture, 96, 32, .none);
        window.endFrame();
    }
    if (!window.captureHeadless("shader_material_probe")) return error.CaptureFailed;
    const io = std.Io.Threaded.global_single_threaded.io();
    const bytes = try std.Io.Dir.cwd().readFileAlloc(io, "shader_material_probe.tga", std.heap.page_allocator, .limited(128 * 64 * 8));
    defer std.heap.page_allocator.free(bytes);
    defer std.Io.Dir.cwd().deleteFile(io, "shader_material_probe.tga") catch {};
    const image = try gfx.decodeImage(".tga", bytes, std.heap.page_allocator);
    defer std.heap.page_allocator.free(image.pixels);
    try pixel(image, 16, 16, .{ 255, 0, 0 });
    try pixel(image, 48, 16, .{ 0, 255, 0 });
    try pixel(image, 80, 16, .{ 255, 255, 255 });
    try pixel(image, 112, 16, .{ 255, 255, 255 });
    try pixel(image, 16, 48, .{ 255, 255, 255 });
    try pixel(image, 48, 48, .{ 0, 255, 0 });
    try pixel(image, 80, 48, .{ 255, 0, 0 }); // material over the earlier plain sprite
    try pixel(image, 112, 48, .{ 255, 255, 255 }); // later plain sprite over the material
    window.closeWindow();
    active = false;
    try std.testing.expect(!gfx.shaderMaterialSupported());
    try expectError(error.InvalidHandle, gfx.setShaderParameter(a, "u_material_color", &.{ 1, 1, 1, 1 }));
    if (!window.initHeadless(128, 64)) return error.HeadlessInitFailed;
    active = true;
    const replacement = try gfx.createShaderMaterial(descriptor());
    try std.testing.expect(replacement != a and replacement != b);
    gfx.destroyShaderMaterial(a); // stale destroy cannot kill replacement
    try gfx.setShaderParameter(replacement, "u_material_color", &.{ 0, 0, 1, 1 });
    // Only the GL variants of this one are broken (labelle-bgfx#171): every
    // other renderer must keep drawing it as the material.
    const broken = try gfx.createShaderMaterial(brokenGlDescriptor());
    const texture2 = try gfx.uploadTextureFiltered(decoded, .point);
    for (0..3) |_| {
        window.clearBackground(0, 0, 0, 255);
        window.beginFrame();
        draw(texture2, 0, 0, broken);
        window.endFrame();
    }
    if (!window.captureHeadless("shader_material_probe")) return error.CaptureFailed;
    const bytes2 = try std.Io.Dir.cwd().readFileAlloc(io, "shader_material_probe.tga", std.heap.page_allocator, .limited(128 * 64 * 8));
    defer std.heap.page_allocator.free(bytes2);
    const image2 = try gfx.decodeImage(".tga", bytes2, std.heap.page_allocator);
    defer std.heap.page_allocator.free(image2.pixels);
    try pixel(image2, 16, 16, .{ 255, 0, 0 });
    std.debug.print("PROBE_RESULT: SHADER_MATERIAL_OK\n", .{});
}

extern "c" fn getenv(name: [*:0]const u8) ?[*:0]const u8;

fn requestsGl() bool {
    const raw = std.mem.span(getenv("LABELLE_BGFX_RENDERER") orelse return false);
    for ([_][]const u8{ "opengl", "gl", "opengles", "gles" }) |name| {
        if (std.ascii.eqlIgnoreCase(raw, name)) return true;
    }
    return false;
}

/// GL/GLES only (labelle-bgfx#171). A material whose fragment shader fails to
/// compile on the GPU used to abort the game through bgfx's
/// `Fatal.InvalidShader`. It must instead draw as the plain sprite, while a
/// working material next to it still draws as itself.
fn glMain() !void {
    const tga_path = "shader_material_probe_gl.tga";
    std.Io.Dir.cwd().deleteFile(std.Io.Threaded.global_single_threaded.io(), tga_path) catch {};
    window.setConfigFlags(.{ .window_hidden = true });
    window.initWindow(128, 64, "shader_material_probe");
    if (window.shouldQuit()) return error.WindowInitFailed;
    defer window.closeWindow();
    const renderer = bgfx.getRendererType();
    std.debug.print("PROBE: GL path, renderer={s} backbuffer={d}x{d}\n", .{ @tagName(renderer), window.width(), window.height() });
    if (renderer != .OpenGL and renderer != .OpenGLES) return error.NotGlRenderer;
    // Map the design canvas onto the real backbuffer (state.zig otherwise
    // assumes 800x600 and squashes the 128x64 canvas vertically), so the
    // fraction-of-backbuffer sampling below hits the intended cells.
    gfx.setScreenSize(window.width(), window.height());
    gfx.setDesignSize(128, 64);
    try std.testing.expect(gfx.shaderMaterialSupported());
    var pixels = [_]u8{ 255, 255, 255, 255 };
    const texture = try gfx.uploadTextureFiltered(.{ .pixels = &pixels, .width = 1, .height = 1 }, .point);
    const good = try gfx.createShaderMaterial(descriptor());
    // `create` succeeds: bgfx only compiles on the render thread, later.
    const broken = try gfx.createShaderMaterial(brokenGlDescriptor());
    // The compile result is known a frame or two after `create`; draw well
    // past that, then queue the capture.
    for (0..8) |i| {
        window.clearBackground(0, 0, 0, 255);
        window.beginFrame();
        draw(texture, 0, 0, good);
        draw(texture, 32, 0, broken);
        if (i == 7) window.takeScreenshot("shader_material_probe_gl");
        window.endFrame();
    }
    // bgfx writes the screenshot asynchronously, from the render thread.
    const io = std.Io.Threaded.global_single_threaded.io();
    defer std.Io.Dir.cwd().deleteFile(io, tga_path) catch {};
    var bytes: ?[]u8 = null;
    for (0..32) |_| {
        window.clearBackground(0, 0, 0, 255);
        window.beginFrame();
        window.endFrame();
        const b = std.Io.Dir.cwd().readFileAlloc(io, tga_path, std.heap.page_allocator, .limited(18 + 512 * 512 * 4)) catch continue;
        if (b.len >= 18 and b.len >= 18 + @as(usize, std.mem.readInt(u16, b[12..14], .little)) * std.mem.readInt(u16, b[14..16], .little) * 4) {
            bytes = b;
            break;
        }
        std.heap.page_allocator.free(b);
    }
    const tga = bytes orelse return error.ScreenshotMissing;
    defer std.heap.page_allocator.free(tga);
    // `bgfx_callback.screenShot` writes a top-down 32-bpp BGRA TGA at the
    // backbuffer's (possibly HiDPI) size: sample by fraction of it.
    const w: usize = std.mem.readInt(u16, tga[12..14], .little);
    const h: usize = std.mem.readInt(u16, tga[14..16], .little);
    const cells = [_]struct { x: f32, rgb: [3]u8, what: []const u8 }{
        .{ .x = 16, .rgb = .{ 255, 0, 0 }, .what = "working material" },
        .{ .x = 48, .rgb = .{ 255, 255, 255 }, .what = "broken material (plain sprite fallback)" },
        .{ .x = 80, .rgb = .{ 0, 0, 0 }, .what = "clear colour" },
    };
    for (cells) |c| {
        const x: usize = @intFromFloat(@as(f32, @floatFromInt(w)) * c.x / 128.0);
        const y: usize = h / 4;
        const off = 18 + (y * w + x) * 4;
        const rgb = [3]u8{ tga[off + 2], tga[off + 1], tga[off] };
        for (rgb, c.rgb) |a, e| if (@abs(@as(i32, a) - @as(i32, e)) > 4) {
            std.debug.print("{s} at ({d},{d}): got {any}, expected {any}\n", .{ c.what, x, y, rgb, c.rgb });
            return error.PixelMismatch;
        };
    }
    std.debug.print("PROBE_RESULT: SHADER_MATERIAL_GL_FALLBACK_OK\n", .{});
}
