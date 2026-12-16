# Generic material GPU probe fixtures

These binaries are exact copies of the existing `fs_flash_*` and `fs_palette_*`
arrays in `src/shaders.zig`. Separate fixture files let the test supply borrowed
`@embedFile` binaries through the public game API without importing backend-private
shader modules into a second Zig module. They are test inputs, not another runtime
shader path.

Because they are exact copies, regenerate them by re-extracting the arrays from
`src/shaders.zig` after that file is regenerated — not by running shaderc twice.
That keeps the "exact copies" invariant true by construction. They are bgfx
binary v14 containers (API 175, #124); `shader_binary.read` accepts v12 and
v14 and rejects anything else at the magic.

Regenerate using the corresponding `src/shaders/fs_flash.sc` and `fs_palette.sc`
sources, `src/shaders/varying.def.sc`, and the pinned zbgfx shaderc. Profiles are
`linux/330` (glsl — was `120` until the bgfx API 161 bump, labelle-bgfx#119), `android/300_es` (essl), `linux/spirv` (spv), and `osx/metal` (mtl).
Use the command documented in the root README's shader regeneration section.

## Broken GL fixtures (labelle-bgfx#171)

`fs_broken_glsl.bin` and `fs_broken_essl.bin` are `fs_flash_glsl.bin` and
`fs_flash_essl.bin` with the 18 bytes `vec4 _23 = texture` replaced by
`sabotaged_by_test;`. The replacement has the same length, so the container's
size field and reflection stay valid and only the GL compile fails. Rebuild
them the same way after the flash fixtures change:

```sh
python3 -c "
for v in ('glsl', 'essl'):
    b = open(f'fs_flash_{v}.bin', 'rb').read()
    assert b.count(b'vec4 _23 = texture') == 1
    open(f'fs_broken_{v}.bin', 'wb').write(b.replace(b'vec4 _23 = texture', b'sabotaged_by_test;'))
"
```
