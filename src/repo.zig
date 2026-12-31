const std = @import("std");
const emacs = @import("emacs");
const root = @import("root.zig");
const c = root.c;

pub fn checkGit(rc: c_int) !void {
    if (rc < 0) return error.Libgit2OperationFailed;
}

fn freeRepo(ptr: *c.git_repository) void {
    c.git_repository_free(ptr);
}

fn unwrapRepo(env: emacs.Env, val: emacs.Value) !*c.git_repository {
    return env.getUserPointer(c.git_repository, val) orelse error.InvalidRepositoryHandle;
}

/// (zgit-repo-open path) -> user-ptr<git_repository>
fn repoOpen(env: emacs.Env, path_val: emacs.Value) !emacs.Value {
    var arena = env.arena(std.heap.smp_allocator);
    defer arena.deinit();

    const path = try env.extractString(arena.allocator(), path_val);
    var repo: ?*c.git_repository = null;
    try checkGit(c.git_repository_open_ext(&repo, path.ptr, 0, null));
    return env.makeUserPointer(c.git_repository, repo.?, freeRepo);
}

/// (zgit-repo-init path bare-p) -> user-ptr<git_repository>
fn repoInit(env: emacs.Env, path_val: emacs.Value, bare: bool) !emacs.Value {
    var arena = env.arena(std.heap.smp_allocator);
    defer arena.deinit();

    const path = try env.extractString(arena.allocator(), path_val);
    var repo: ?*c.git_repository = null;
    try checkGit(c.git_repository_init(&repo, path.ptr, @intFromBool(bare)));
    return env.makeUserPointer(c.git_repository, repo.?, freeRepo);
}

/// (zgit-repo-info repo) -> plist
fn repoInfo(env: emacs.Env, repo_val: emacs.Value) !emacs.Value {
    const repo = try unwrapRepo(env, repo_val);

    const raw_wd = c.git_repository_workdir(repo);
    const workdir: []const u8 = if (raw_wd != null) std.mem.span(raw_wd) else "";
    const gitdir: []const u8 = std.mem.span(c.git_repository_path(repo));

    const state_str: []const u8 = switch (c.git_repository_state(repo)) {
        c.GIT_REPOSITORY_STATE_NONE => "clean",
        c.GIT_REPOSITORY_STATE_MERGE => "merge",
        c.GIT_REPOSITORY_STATE_REVERT, c.GIT_REPOSITORY_STATE_REVERT_SEQUENCE => "revert",
        c.GIT_REPOSITORY_STATE_CHERRYPICK, c.GIT_REPOSITORY_STATE_CHERRYPICK_SEQUENCE => "cherry-pick",
        c.GIT_REPOSITORY_STATE_BISECT => "bisect",
        c.GIT_REPOSITORY_STATE_REBASE, c.GIT_REPOSITORY_STATE_REBASE_INTERACTIVE, c.GIT_REPOSITORY_STATE_REBASE_MERGE => "rebase",
        else => "unknown",
    };

    return env.makePlist(.{
        .workdir = workdir,
        .gitdir = gitdir,
        .bare = c.git_repository_is_bare(repo) == 1,
        .shallow = c.git_repository_is_shallow(repo) == 1,
        .state = state_str,
    });
}

/// (zgit-repo-capabilities repo) -> plist
fn repoCapabilities(env: emacs.Env, repo_val: emacs.Value) !emacs.Value {
    const repo = try unwrapRepo(env, repo_val);

    var cfg: ?*c.git_config = null;
    try checkGit(c.git_repository_config(&cfg, repo));
    defer c.git_config_free(cfg);

    var promisor: c_int = 0;
    _ = c.git_config_get_bool(&promisor, cfg, "remote.origin.promisor");

    var lfs_buf: c.git_buf = .{ .ptr = null, .reserved = 0, .size = 0 };
    defer c.git_buf_dispose(&lfs_buf);
    const has_lfs = (c.git_config_get_string_buf(&lfs_buf, cfg, "filter.lfs.clean") == 0);

    const gitdir = std.mem.span(c.git_repository_path(repo));
    var has_hooks = false;
    const hook_names = [_][]const u8{ "hooks/pre-commit", "hooks/commit-msg", "hooks/pre-push" };
    for (hook_names) |h| {
        var path_buf: [std.fs.max_path_bytes]u8 = undefined;
        const full_hook = std.fmt.bufPrint(&path_buf, "{s}{s}", .{ gitdir, h }) catch continue;
        // Zig 0.17.1 使用 std.Io.Dir.accessAbsolute
        if (std.Io.Dir.accessAbsolute(root.globalIo(), full_hook, .{})) {
            has_hooks = true;
            break;
        } else |_| {}
    }
    const is_sha256 = if (@hasDecl(c, "GIT_OID_SHA256") and @hasDecl(c, "git_repository_oid_type"))
        c.git_repository_oid_type(repo) == c.GIT_OID_SHA256
    else
        false;

    return env.makePlist(.{
        .has_promisor = promisor == 1,
        .has_lfs = has_lfs,
        .has_hooks = has_hooks,
        .sha256 = is_sha256,
    });
}

fn configGet(env: emacs.Env, repo_val: emacs.Value, key_val: emacs.Value) !emacs.Value {
    const repo = try unwrapRepo(env, repo_val);

    var cfg: ?*c.git_config = null;
    try checkGit(c.git_repository_config(&cfg, repo));
    defer c.git_config_free(cfg);

    var arena = env.arena(std.heap.smp_allocator);
    defer arena.deinit();

    const key = try env.extractString(arena.allocator(), key_val);
    var out: c.git_buf = .{ .ptr = null, .reserved = 0, .size = 0 };
    defer c.git_buf_dispose(&out);

    if (c.git_config_get_string_buf(&out, cfg, key.ptr) < 0) {
        return env.nil;
    }
    return env.makeString(out.ptr[0..out.size]);
}

pub fn register(env: emacs.Env) !void {
    try env.makeFunction("zgit-repo-open", repoOpen, .{ .doc_string = "Open a git repository at PATH." });
    try env.makeFunction("zgit-repo-init", repoInit, .{ .doc_string = "Initialize a new git repository at PATH." });
    try env.makeFunction("zgit-repo-info", repoInfo, .{ .doc_string = "Return repository metadata plist." });
    try env.makeFunction("zgit-repo-capabilities", repoCapabilities, .{ .doc_string = "Detect repository features for CLI fallback routing." });
    try env.makeFunction("zgit-config-get", configGet, .{ .doc_string = "Read git config KEY from REPO." });
}
