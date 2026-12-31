const std = @import("std");
const emacs = @import("emacs");
const root = @import("root.zig");
const repo_mod = @import("repo.zig");
const c = root.c;
const checkGit = repo_mod.checkGit;

fn unwrapRepo(env: emacs.Env, val: emacs.Value) !*c.git_repository {
    return env.getUserPointer(c.git_repository, val) orelse error.InvalidRepositoryHandle;
}

fn formatOid(buf: *[65]u8, oid: *const c.git_oid) []const u8 {
    _ = c.git_oid_tostr(buf, buf.len, oid);
    const len = std.mem.indexOfScalar(u8, buf, 0) orelse 40;
    return buf[0..len];
}

/// (zgit-ref-list repo) -> vector of ref plists（含本地分支、远程分支、标签及 Upstream Ahead/Behind）
fn refList(env: emacs.Env, repo_val: emacs.Value) !emacs.Value {
    const repo = try unwrapRepo(env, repo_val);

    var iter: ?*c.git_reference_iterator = null;
    try checkGit(c.git_reference_iterator_new(&iter, repo));
    defer c.git_reference_iterator_free(iter);

    var arena = env.arena(std.heap.smp_allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var items = try std.ArrayList(emacs.Value).initCapacity(alloc, 32);

    var ref: ?*c.git_reference = null;
    while (true) {
        const rc = c.git_reference_next(&ref, iter);
        if (rc == c.GIT_ITEROVER) break;
        try checkGit(rc);
        defer c.git_reference_free(ref);

        const full_name = std.mem.span(c.git_reference_name(ref));
        const shorthand = std.mem.span(c.git_reference_shorthand(ref));

        var resolved: ?*c.git_reference = null;
        if (c.git_reference_resolve(&resolved, ref) < 0) continue;
        defer c.git_reference_free(resolved);

        var oid_buf: [65]u8 = undefined;
        const target_oid = c.git_reference_target(resolved);
        const oid_str: []const u8 = if (target_oid != null) formatOid(&oid_buf, target_oid) else "";

        const kind: []const u8 = if (c.git_reference_is_branch(ref) == 1)
            "branch"
        else if (c.git_reference_is_remote(ref) == 1)
            "remote"
        else if (c.git_reference_is_tag(ref) == 1)
            "tag"
        else
            "other";

        var ahead: i64 = 0;
        var behind: i64 = 0;
        var upstream_name: []const u8 = "";

        // 若是本地分支，计算与上游跟踪分支的 Ahead / Behind 提交数
        if (c.git_reference_is_branch(ref) == 1) {
            var upstream: ?*c.git_reference = null;
            if (c.git_branch_upstream(&upstream, ref) == 0) {
                defer c.git_reference_free(upstream);
                upstream_name = std.mem.span(c.git_reference_shorthand(upstream));
                const up_oid = c.git_reference_target(upstream);
                if (target_oid != null and up_oid != null) {
                    var a: usize = 0;
                    var b: usize = 0;
                    if (c.git_graph_ahead_behind(&a, &b, repo, target_oid, up_oid) == 0) {
                        ahead = @intCast(a);
                        behind = @intCast(b);
                    }
                }
            }
        }

        const item = try env.makePlist(.{
            .name = full_name,
            .shorthand = shorthand,
            .kind = kind,
            .oid = oid_str,
            .head = c.git_branch_is_head(ref) == 1,
            .upstream = upstream_name,
            .ahead = ahead,
            .behind = behind,
        });
        try items.append(alloc, item);
    }

    const vec = try emacs.Vector.create(env, items.items);
    return vec.value;
}

/// (zgit-branch-create repo name start-rev force-p) -> t
fn branchCreate(env: emacs.Env, repo_val: emacs.Value, name_val: emacs.Value, start_rev_val: emacs.Value, force: bool) !bool {
    const repo = try unwrapRepo(env, repo_val);

    var arena = env.arena(std.heap.smp_allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const name = try env.extractString(alloc, name_val);
    const start_rev = try env.extractString(alloc, start_rev_val);
    const rev_ptr: [*:0]const u8 = if (start_rev.len == 0) "HEAD" else start_rev.ptr;

    var obj: ?*c.git_object = null;
    try checkGit(c.git_revparse_single(&obj, repo, rev_ptr));
    defer c.git_object_free(obj);

    var commit: ?*c.git_commit = null;
    try checkGit(c.git_object_peel(@ptrCast(&commit), obj, c.GIT_OBJECT_COMMIT));
    defer c.git_commit_free(commit);

    var branch_ref: ?*c.git_reference = null;
    try checkGit(c.git_branch_create(&branch_ref, repo, name.ptr, commit, @intFromBool(force)));
    c.git_reference_free(branch_ref);
    return true;
}

/// (zgit-branch-delete repo name) -> t
fn branchDelete(env: emacs.Env, repo_val: emacs.Value, name_val: emacs.Value) !bool {
    const repo = try unwrapRepo(env, repo_val);

    var arena = env.arena(std.heap.smp_allocator);
    defer arena.deinit();

    const name = try env.extractString(arena.allocator(), name_val);
    var branch_ref: ?*c.git_reference = null;
    try checkGit(c.git_branch_lookup(&branch_ref, repo, name.ptr, c.GIT_BRANCH_LOCAL));
    defer c.git_reference_free(branch_ref);

    try checkGit(c.git_branch_delete(branch_ref));
    return true;
}

/// (zgit-checkout repo rev force-p) -> t
fn checkoutRev(env: emacs.Env, repo_val: emacs.Value, rev_val: emacs.Value, force: bool) !bool {
    const repo = try unwrapRepo(env, repo_val);

    var arena = env.arena(std.heap.smp_allocator);
    defer arena.deinit();

    const rev = try env.extractString(arena.allocator(), rev_val);
    var obj: ?*c.git_object = null;
    var ref: ?*c.git_reference = null;
    try checkGit(c.git_revparse_ext(&obj, &ref, repo, rev.ptr));
    defer c.git_object_free(obj);
    defer if (ref != null) c.git_reference_free(ref);

    var opts: c.git_checkout_options = undefined;
    try checkGit(c.git_checkout_options_init(&opts, c.GIT_CHECKOUT_OPTIONS_VERSION));
    opts.checkout_strategy = if (force) c.GIT_CHECKOUT_FORCE else c.GIT_CHECKOUT_SAFE;

    try checkGit(c.git_checkout_tree(repo, obj, &opts));

    if (ref != null) {
        try checkGit(c.git_repository_set_head(repo, c.git_reference_name(ref)));
    } else {
        try checkGit(c.git_repository_set_head_detached(repo, c.git_object_id(obj)));
    }
    return true;
}

/// (zgit-reset repo rev mode) -> t（mode: "soft" | "mixed" | "hard"）
fn resetRepo(env: emacs.Env, repo_val: emacs.Value, rev_val: emacs.Value, mode_val: emacs.Value) !bool {
    const repo = try unwrapRepo(env, repo_val);

    var arena = env.arena(std.heap.smp_allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const rev = try env.extractString(alloc, rev_val);
    const mode = try env.extractString(alloc, mode_val);

    const reset_type: c.git_reset_t = if (std.mem.eql(u8, mode, "soft"))
        c.GIT_RESET_SOFT
    else if (std.mem.eql(u8, mode, "hard"))
        c.GIT_RESET_HARD
    else
        c.GIT_RESET_MIXED;

    var obj: ?*c.git_object = null;
    try checkGit(c.git_revparse_single(&obj, repo, rev.ptr));
    defer c.git_object_free(obj);

    try checkGit(c.git_reset(repo, obj, reset_type, null));
    return true;
}

pub fn register(env: emacs.Env) !void {
    try env.makeFunction("zgit-ref-list", refList, .{ .doc_string = "List all branches, remotes, and tags with ahead/behind counts." });
    try env.makeFunction("zgit-branch-create", branchCreate, .{ .doc_string = "Create branch NAME at START-REV." });
    try env.makeFunction("zgit-branch-delete", branchDelete, .{ .doc_string = "Delete local branch NAME." });
    try env.makeFunction("zgit-checkout", checkoutRev, .{ .doc_string = "Checkout branch or revision REV." });
    try env.makeFunction("zgit-reset", resetRepo, .{ .doc_string = "Reset current HEAD to REV with MODE (soft, mixed, hard)." });
}
