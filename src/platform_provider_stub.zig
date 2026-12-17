//! What the bgfx Android modules import as `platform_provider` until the
//! assembler injects the game's platform provider module (labelle-bgfx#303,
//! labelle-assembler#996 contract v1). A compile that reaches this file had no
//! provider injected.
comptime {
    @compileError(
        "labelle-bgfx: no Android platform provider was injected as `platform_provider`. " ++
            "Add labelle-android >= 0.11.0 to the project's .plugins and build with " ++
            "labelle-assembler >= 0.144.0 (platform provider contract v1).",
    );
}
