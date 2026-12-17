//! Compiles bgfx's Android video path into the provider fixture's
//! libgame.so (labelle-bgfx#315): a game that opens a video pulls in the
//! MediaCodec decoder, the YUV matrix hand-off from labelle-android and the
//! GPU-YUV player, none of which the plain scene references. It never runs in
//! CI (the job only cross-builds); `intro.mp4` need not exist.
pub const game_states = .{"playing"};

pub fn State(comptime EcsBackend: type) type {
    _ = EcsBackend;
    return struct {};
}

var handle: u32 = 0;

pub fn tick(game: anytype, _: anytype, _: anytype, dt: f32) void {
    if (!game.videoSupported()) return;
    if (handle == 0) handle = game.openVideo("intro.mp4");
    if (handle == 0) return;
    game.updateVideo(handle, dt);
    game.drawVideo(handle, 0, 0, 320, 180);
    if (!game.videoPlaying(handle)) {
        game.closeVideo(handle);
        handle = 0;
    }
}
