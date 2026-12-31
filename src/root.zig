const std = @import("std");
const emacs = @import("emacs");
const repo = @import("repo.zig");
const status_diff = @import("status_diff.zig");
const history = @import("history.zig");
const refs = @import("refs.zig");
const remote = @import("remote.zig");

pub const c = @import("git2");

pub var global_threaded: std.Io.Threaded = undefined;
pub var global_group: std.Io.Group = .init;

pub fn globalIo() std.Io {
    return global_threaded.io();
}

pub fn dupeZ(alloc: std.mem.Allocator, s: []const u8) ![:0]u8 {
    const buf = try alloc.allocSentinel(u8, s.len, 0);
    @memcpy(buf, s);
    return buf;
}

comptime {
    emacs.moduleInit(@This());
}

fn zgitVersion(env: emacs.Env) !emacs.Value {
    var major: c_int = 0;
    var minor: c_int = 0;
    var rev: c_int = 0;
    _ = c.git_libgit2_version(&major, &minor, &rev);

    var buf: [64]u8 = undefined;
    const text = try std.fmt.bufPrint(&buf, "emacs-zgit 0.1.0 (libgit2 {d}.{d}.{d})", .{ major, minor, rev });
    return env.makeString(text);
}

pub fn init(env: emacs.Env) c_int {
    if (c.git_libgit2_init() < 0) return 1;

    global_threaded = std.Io.Threaded.init(std.heap.c_allocator, .{});

    env.makeFunction("zgit-version", zgitVersion, .{
        .doc_string = "Return emacs-zgit and linked libgit2 version.",
    }) catch return 3;

    repo.register(env) catch return 4;
    status_diff.register(env) catch return 5;
    history.register(env) catch return 6;
    refs.register(env) catch return 7;
    remote.register(env) catch return 8;

    const feat_sym = env.intern("zgit-native");
    _ = env.funcall("provide", &.{feat_sym}) catch return 9;
    return 0;
}
