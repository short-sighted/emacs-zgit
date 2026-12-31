const std = @import("std");
const emacs = @import("emacs");
const root = @import("root.zig");
const repo_mod = @import("repo.zig");
const c = root.c;
const checkGit = repo_mod.checkGit;

fn freeDiff(ptr: *c.git_diff) void {
    c.git_diff_free(ptr);
}

fn unwrapRepo(env: emacs.Env, val: emacs.Value) !*c.git_repository {
    return env.getUserPointer(c.git_repository, val) orelse error.InvalidRepositoryHandle;
}

fn unwrapDiff(env: emacs.Env, val: emacs.Value) !*c.git_diff {
    return env.getUserPointer(c.git_diff, val) orelse error.InvalidDiffHandle;
}

fn decodeStatusFlags(flags: c_uint) struct { index: []const u8, wt: []const u8 } {
    const idx: []const u8 = if ((flags & c.GIT_STATUS_INDEX_NEW) != 0) "added" else if ((flags & c.GIT_STATUS_INDEX_MODIFIED) != 0) "modified" else if ((flags & c.GIT_STATUS_INDEX_DELETED) != 0) "deleted" else if ((flags & c.GIT_STATUS_INDEX_RENAMED) != 0) "renamed" else "unmodified";

    const wt: []const u8 = if ((flags & c.GIT_STATUS_CONFLICTED) != 0) "conflicted" else if ((flags & c.GIT_STATUS_WT_NEW) != 0) "untracked" else if ((flags & c.GIT_STATUS_WT_MODIFIED) != 0) "modified" else if ((flags & c.GIT_STATUS_WT_DELETED) != 0) "deleted" else if ((flags & c.GIT_STATUS_WT_RENAMED) != 0) "renamed" else "unmodified";

    return .{ .index = idx, .wt = wt };
}

/// (zgit-status repo include-untracked) -> list of status plists
fn getStatus(env: emacs.Env, repo_val: emacs.Value, include_untracked: bool) !emacs.Value {
    const repo = try unwrapRepo(env, repo_val);

    var opts: c.git_status_options = undefined;
    try checkGit(c.git_status_options_init(&opts, c.GIT_STATUS_OPTIONS_VERSION));
    opts.show = c.GIT_STATUS_SHOW_INDEX_AND_WORKDIR;
    opts.flags = c.GIT_STATUS_OPT_RENAMES_HEAD_TO_INDEX | c.GIT_STATUS_OPT_SORT_CASE_SENSITIVELY;
    if (include_untracked) {
        opts.flags |= c.GIT_STATUS_OPT_INCLUDE_UNTRACKED | c.GIT_STATUS_OPT_RECURSE_UNTRACKED_DIRS;
    }

    var list: ?*c.git_status_list = null;
    try checkGit(c.git_status_list_new(&list, repo, &opts));
    defer c.git_status_list_free(list);

    var arena = env.arena(std.heap.smp_allocator);
    defer arena.deinit();

    const count = c.git_status_list_entrycount(list);
    const items = try arena.allocator().alloc(emacs.Value, count);

    for (0..count) |i| {
        const entry = c.git_status_byindex(list, i);
        const raw_path = if (entry.*.head_to_index != null)
            entry.*.head_to_index.*.new_file.path
        else
            entry.*.index_to_workdir.*.new_file.path;

        const decoded = decodeStatusFlags(entry.*.status);
        items[i] = try env.makePlist(.{
            .path = std.mem.span(raw_path),
            .index = decoded.index,
            .wt = decoded.wt,
        });
    }

    const vec = try emacs.Vector.create(env, items);
    return vec.value;
}

/// (zgit-diff-workdir repo) -> user-ptr<git_diff>
fn diffWorkdir(env: emacs.Env, repo_val: emacs.Value) !emacs.Value {
    const repo = try unwrapRepo(env, repo_val);
    var diff: ?*c.git_diff = null;
    try checkGit(c.git_diff_index_to_workdir(&diff, repo, null, null));
    return env.makeUserPointer(c.git_diff, diff.?, freeDiff);
}

/// (zgit-diff-staged repo) -> user-ptr<git_diff>
fn diffStaged(env: emacs.Env, repo_val: emacs.Value) !emacs.Value {
    const repo = try unwrapRepo(env, repo_val);
    var head_obj: ?*c.git_object = null;
    var head_tree: ?*c.git_tree = null;

    if (c.git_revparse_single(&head_obj, repo, "HEAD") == 0) {
        defer c.git_object_free(head_obj);
        try checkGit(c.git_object_peel(@ptrCast(&head_tree), head_obj, c.GIT_OBJECT_TREE));
    }
    defer if (head_tree != null) c.git_tree_free(head_tree);

    var diff: ?*c.git_diff = null;
    try checkGit(c.git_diff_tree_to_index(&diff, repo, head_tree, null, null));
    return env.makeUserPointer(c.git_diff, diff.?, freeDiff);
}

/// (zgit-diff-to-patch diff) -> unified diff string
fn diffToPatch(env: emacs.Env, diff_val: emacs.Value) !emacs.Value {
    const diff = try unwrapDiff(env, diff_val);
    var buf: c.git_buf = .{ .ptr = null, .reserved = 0, .size = 0 };
    defer c.git_buf_dispose(&buf);
    try checkGit(c.git_diff_to_buf(&buf, diff, c.GIT_DIFF_FORMAT_PATCH));
    return env.makeString(buf.ptr[0..buf.size]);
}

/// (zgit-index-add-path repo path) -> t
fn indexAddPath(env: emacs.Env, repo_val: emacs.Value, path_val: emacs.Value) !bool {
    const repo = try unwrapRepo(env, repo_val);
    var idx: ?*c.git_index = null;
    try checkGit(c.git_repository_index(&idx, repo));
    defer c.git_index_free(idx);

    var arena = env.arena(std.heap.smp_allocator);
    defer arena.deinit();

    const path = try env.extractString(arena.allocator(), path_val);
    try checkGit(c.git_index_add_bypath(idx, path.ptr));
    try checkGit(c.git_index_write(idx));
    return true;
}

/// (zgit-index-apply-patch repo patch-text) -> t
fn indexApplyPatch(env: emacs.Env, repo_val: emacs.Value, patch_val: emacs.Value) !bool {
    const repo = try unwrapRepo(env, repo_val);
    var arena = env.arena(std.heap.smp_allocator);
    defer arena.deinit();

    const patch_text = try env.extractString(arena.allocator(), patch_val);
    var patch_diff: ?*c.git_diff = null;
    try checkGit(c.git_diff_from_buffer(&patch_diff, patch_text.ptr, patch_text.len));
    defer c.git_diff_free(patch_diff);

    var apply_opts: c.git_apply_options = undefined;
    try checkGit(c.git_apply_options_init(&apply_opts, c.GIT_APPLY_OPTIONS_VERSION));
    try checkGit(c.git_apply(repo, patch_diff, c.GIT_APPLY_LOCATION_INDEX, &apply_opts));
    return true;
}

pub fn register(env: emacs.Env) !void {
    try env.makeFunction("zgit-status", getStatus, .{ .doc_string = "Get working tree and index status vector." });
    try env.makeFunction("zgit-diff-workdir", diffWorkdir, .{ .doc_string = "Compute unstaged diff object." });
    try env.makeFunction("zgit-diff-staged", diffStaged, .{ .doc_string = "Compute staged diff object." });
    try env.makeFunction("zgit-diff-to-patch", diffToPatch, .{ .doc_string = "Serialize diff object to unified patch string." });
    try env.makeFunction("zgit-index-add-path", indexAddPath, .{ .doc_string = "Stage a single file PATH into index." });
    try env.makeFunction("zgit-index-apply-patch", indexApplyPatch, .{ .doc_string = "Apply a unified diff hunk PATCH-TEXT directly to index." });
}
