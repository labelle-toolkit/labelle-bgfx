//! Generic game-owned fragment shaders. All calls run on the render thread.
const std = @import("std");
const heap = @import("heap.zig");
const core = @import("labelle-core");
const sm = core.shader_material;
const bgfx = @import("zbgfx").bgfx;
const program_status = @import("zbgfx").program_status;
const embedded = @import("../shaders.zig");
const texture = @import("texture.zig");
const binary = @import("shader_binary.zig");
const programs = @import("programs.zig");
const Registry = @import("material_store.zig").Store(Driver);
var registry = Registry{ .allocator = heap.allocator, .driver = .{} };
var context_active = false;

pub fn contextStarted() void {
    context_active = true;
    // Diagnostics knobs, read once per context (labelle-bgfx#217). This is the
    // first context hook `window.zig` calls, before `gpuProfileContextStarted`,
    // so both consumers read the refreshed knob file.
    @import("device_knobs.zig").contextStarted();
    @import("material_diagnostics.zig").configure();
}
/// End of a presented frame, for the material diagnostics (#217).
pub fn frameEnd() void {
    @import("material_diagnostics.zig").frameEnd();
}
pub fn shutdown() void {
    registry.shutdown();
    context_active = false;
}
pub fn supported() bool {
    if (!context_active) return false;
    return switch (bgfx.getRendererType()) {
        .OpenGL, .OpenGLES, .Vulkan, .Metal => true,
        else => false,
    };
}
fn vertexBytes() []const u8 {
    return switch (bgfx.getRendererType()) {
        .OpenGL => &embedded.vs_sprite_glsl,
        .OpenGLES => &embedded.vs_sprite_essl,
        .Vulkan => &embedded.vs_sprite_spv,
        .Metal => &embedded.vs_sprite_mtl,
        else => &.{},
    };
}
pub fn create(desc: sm.Descriptor) sm.Error!sm.Id {
    if (!context_active) return error.Unsupported;
    const renderer = bgfx.getRendererType();
    const label = if (desc.label.len != 0) desc.label else "<unlabelled>";
    const bytes = switch (renderer) {
        .OpenGL => desc.shaders.glsl,
        .OpenGLES => desc.shaders.essl,
        .Vulkan => desc.shaders.spv,
        .Metal => desc.shaders.mtl,
        else => {
            // No vertex stage for this renderer either (`vertexBytes`).
            programs.logMissingVariant(label, renderer);
            return error.Unsupported;
        },
    };
    // The store still returns the error (`Unsupported` for empty bytes); this
    // just names which material and variant, instead of failing silently (#176).
    if (bytes.len == 0) programs.logMissingVariant(label, renderer);
    return registry.create(desc, bytes);
}
pub fn setParameter(id: sm.Id, name: []const u8, values: []const f32) sm.Error!void {
    return registry.setParameter(id, name, values);
}
pub fn setTexture(id: sm.Id, name: []const u8, value: core.BackendTextureId) sm.Error!void {
    return registry.setTexture(id, name, value);
}
pub fn destroy(id: sm.Id) void {
    registry.destroy(id);
}

/// Resolve everything before touching draw state. Missing textures, stale
/// instances and programs the GPU rejected select the caller's ordinary-sprite
/// fallback.
pub fn resolve(id: sm.Id) ?*Registry.Instance {
    if (!context_active) return null;
    const instance = registry.get(id) catch return null;
    if (programFailed(instance)) return null;
    for (instance.textures[0..instance.texture_count]) |t| if (!registry.driver.validTexture(t.id)) return null;
    return instance;
}

/// Serial of the last failed program warned about, per bgfx program handle
/// (bgfx allows 512 programs). The store's serial is never reused, so a
/// recycled handle that fails again warns again.
var warned_serial: [512]u32 = @splat(0);

/// Whether the GPU rejected this material's program (labelle-bgfx#171). On
/// GL/GLES bgfx compiles and links on the render thread, after `create` has
/// returned a handle, so a game shader that fails to compile there is only
/// known a frame or two later. The zbgfx fork reports it here instead of
/// aborting through `Fatal.InvalidShader` (`bgfx_callback.install` opts in).
/// Until then the status reads `.pending` and the material draws as usual (a
/// failed program draws nothing in those frames). Other renderers always
/// report `.ok`.
fn programFailed(instance: *const Registry.Instance) bool {
    const program = instance.program;
    if (program_status.get(.{ .idx = program.handle }) != .failed) return false;
    if (program.handle < warned_serial.len and warned_serial[program.handle] != program.serial) {
        warned_serial[program.handle] = program.serial;
        const label = instance.labelSlice();
        std.log.warn("material '{s}': the {s} shader failed to compile or link on the GPU; drawing it as a plain sprite (a Debug build with LABELLE_BGFX_TRACE=1 prints the compiler log)", .{
            if (label.len != 0) label else "<unlabelled>",
            @tagName(bgfx.getRendererType()),
        });
    }
    return true;
}

pub fn bind(instance: *const Registry.Instance, sprite: bgfx.TextureHandle, rect: [4]f32) void {
    bgfx.setUniform(.{ .idx = instance.rect }, &rect, 1);
    bgfx.setTexture(0, .{ .idx = instance.sprite }, sprite, std.math.maxInt(u32));
    for (instance.parameters[0..instance.parameter_count]) |p| {
        bgfx.setUniform(.{ .idx = p.uniform }, @ptrCast(instance.values[p.offset..].ptr), p.count);
    }
    for (instance.textures[0..instance.texture_count], 1..) |t, stage| {
        const flags: u32 = @intCast(bgfx.SamplerFlags_UClamp | bgfx.SamplerFlags_VClamp |
            (if (t.sampler == .point) bgfx.SamplerFlags_MinPoint | bgfx.SamplerFlags_MagPoint else 0));
        bgfx.setTexture(@intCast(stage), .{ .idx = t.uniform }, texture.handleForId(t.id), flags);
    }
}
const Driver = struct {
    pub fn validTexture(_: Driver, id: core.BackendTextureId) bool {
        return id != .none and texture.handleForId(id).idx != 0xffff;
    }
    /// Validates the fragment shader against `desc` and returns it, still
    /// alive, for `program`, which links that same handle. Destroying it
    /// here and creating it again in `program` issued a second creation
    /// request for the same bytes, which bgfx's shader de-duplication can't
    /// merge once the first handle is gone, so the backend built (on GL,
    /// compiled) the fragment shader twice (labelle-bgfx#217). This does not
    /// wait for the compile: bgfx runs it when it processes the request on
    /// the render thread.
    pub fn validateShader(_: Driver, bytes: []const u8, desc: sm.Descriptor) sm.Error!u16 {
        const reflection = try binary.read(bytes);
        try binary.validate(reflection, desc);
        try binary.validateSlots(reflection, desc, switch (bgfx.getRendererType()) {
            .Vulkan => .spirv,
            .Metal => .metal,
            else => .named,
        });
        // Guard collisions with released programs even if their lazy creation
        // happens AFTER this material. Derive their schemas from embedded data.
        inline for (@typeInfo(embedded).@"struct".decl_names) |decl_name| {
            if (comptime std.mem.startsWith(u8, decl_name, "fs_") and std.mem.endsWith(u8, decl_name, "_glsl")) {
                const legacy = try binary.read(&@field(embedded, decl_name));
                for (legacy.bindings[0..legacy.len]) |a| for (reflection.bindings[0..reflection.len]) |b| {
                    if (std.mem.eql(u8, a.name, b.name) and (a.kind != b.kind or a.count != b.count)) return error.ParameterShapeMismatch;
                };
            }
        }
        const shader = try makeShader(bytes);
        errdefer bgfx.destroyShader(shader);
        var handles: [128]bgfx.UniformHandle = undefined;
        const count = bgfx.getShaderUniforms(shader, &handles, handles.len);
        if (count > handles.len) return error.InvalidShader;
        var actual = binary.Reflection{};
        var names: [128][256]u8 = undefined;
        for (handles[0..count], 0..) |handle, i| {
            var info: bgfx.UniformInfo = undefined;
            bgfx.getUniformInfo(handle, &info);
            names[i] = info.name;
            actual.bindings[i] = .{ .name = std.mem.sliceTo(&names[i], 0), .kind = @intCast(@backingInt(info.type)), .count = info.num };
            actual.len += 1;
        }
        try binary.validate(actual, desc);
        return shader.idx;
    }
    fn makeShader(bytes: []const u8) sm.Error!bgfx.ShaderHandle {
        const mem = bgfx.copy(bytes.ptr, @intCast(bytes.len));
        if (mem == null) return error.OutOfMemory;
        const handle = bgfx.createShader(mem);
        if (handle.idx == 0xffff) return error.InvalidShader;
        return handle;
    }
    /// Links `fragment` (from `validateShader`) with the sprite vertex
    /// stage. Takes ownership of `fragment`: it is released whether or not
    /// the link succeeds.
    pub fn program(_: Driver, fragment: u16) sm.Error!u16 {
        const fs: bgfx.ShaderHandle = .{ .idx = fragment };
        defer bgfx.destroyShader(fs);
        const vs = try makeShader(vertexBytes());
        defer bgfx.destroyShader(vs);
        // Explicit shader release on both success/failure; program retains its
        // own refs when destroyShaders=false.
        const handle = bgfx.createProgram(vs, fs, false);
        if (handle.idx == 0xffff) return error.ShaderLinkFailed;
        return handle.idx;
    }
    /// Releases a shader from `validateShader` that never reached `program`.
    pub fn destroyShader(_: Driver, shader: u16) void {
        bgfx.destroyShader(.{ .idx = shader });
    }
    pub fn uniform(_: Driver, name: [:0]const u8, kind: ?sm.Kind, count: u16) sm.Error!u16 {
        const handle = bgfx.createUniform(name.ptr, @fromBackingInt(@intCast(binary.kindOf(kind))), count);
        if (handle.idx == 0xffff) return error.UniformCreationFailed;
        return handle.idx;
    }
    pub fn destroyProgram(_: Driver, handle: u16) void {
        bgfx.destroyProgram(.{ .idx = handle });
    }
    pub fn destroyUniform(_: Driver, handle: u16) void {
        bgfx.destroyUniform(.{ .idx = handle });
    }
};

pub fn invalidateTexture(id: core.BackendTextureId) void {
    registry.invalidateTexture(id);
}
