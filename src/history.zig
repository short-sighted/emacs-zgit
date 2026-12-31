const std = @import("std");
const emacs = @import("emacs");
const root = @import("root.zig");
const repo_mod = @import("repo.zig");
const c = root.c;
const checkGit = repo_mod.checkGit;

fn freeRevwalk(ptr: *c.git_revwalk) void {
    c.git_revwalk_free(ptr);
}

fn unwrapRepo(env: emacs.Env, val: emacs.Value) !*c.git_repository {
    return env.getUserPointer(c.git_repository, val) orelse error.InvalidRepositoryHandle;
}

fn unwrapRevwalk(env: emacs.Env, val: emacs.Value) !*c.git_revwalk {
    return env.getUserPointer(c.git_revwalk, val) orelse error.InvalidRevwalkHandle;
}

/// 辅助函数：将 git_oid 格式化为十六进制切片（兼容 SHA-1 与 SHA-256 缓冲区大小）
fn formatOid(buf: *[65]u8, oid: *const c.git_oid) []const u8 {
    _ = c.git_oid_tostr(buf, buf.len, oid);
    const len = std.mem.indexOfScalar(u8, buf, 0) orelse 40;
    return buf[0..len];
}

/// 辅助函数：将单个 git_commit 序列化为标准 Elisp plist
fn commitToPlist(env: emacs.Env, alloc: std.mem.Allocator, commit: *c.git_commit) !emacs.Value {
    var oid_buf: [65]u8 = undefined;
    const oid_str = formatOid(&oid_buf, c.git_commit_id(commit));

    const parent_count = c.git_commit_parentcount(commit);
    const parent_vals = try alloc.alloc(emacs.Value, parent_count);
    for (0..parent_count) |i| {
        var p_buf: [65]u8 = undefined;
        const p_oid = c.git_commit_parent_id(commit, @intCast(i));
        parent_vals[i] = env.makeString(formatOid(&p_buf, p_oid));
    }
    const parents_vec = try emacs.Vector.create(env, parent_vals);

    const author = c.git_commit_author(commit);
    const author_name: []const u8 = if (author != null and author.*.name != null) std.mem.span(author.*.name) else "";
    const author_email: []const u8 = if (author != null and author.*.email != null) std.mem.span(author.*.email) else "";
    const timestamp: i64 = if (author != null) @intCast(author.*.when.time) else 0;

    const raw_msg = c.git_commit_message(commit);
    const message: []const u8 = if (raw_msg != null) std.mem.span(raw_msg) else "";

    const raw_summary = c.git_commit_summary(commit);
    const summary: []const u8 = if (raw_summary != null) std.mem.span(raw_summary) else "";

    return env.makePlist(.{
        .oid = oid_str,
        .parents = parents_vec.value,
        .author = author_name,
        .email = author_email,
        .time = timestamp,
        .summary = summary,
        .message = message,
    });
}

/// (zgit-commit-lookup repo rev) -> commit plist
fn commitLookup(env: emacs.Env, repo_val: emacs.Value, rev_val: emacs.Value) !emacs.Value {
    const repo = try unwrapRepo(env, repo_val);

    var arena = env.arena(std.heap.smp_allocator);
    defer arena.deinit();

    const rev = try env.extractString(arena.allocator(), rev_val);
    var obj: ?*c.git_object = null;
    try checkGit(c.git_revparse_single(&obj, repo, rev.ptr));
    defer c.git_object_free(obj);

    var commit: ?*c.git_commit = null;
    try checkGit(c.git_object_peel(@ptrCast(&commit), obj, c.GIT_OBJECT_COMMIT));
    defer c.git_commit_free(commit);

    return commitToPlist(env, arena.allocator(), commit.?);
}

/// (zgit-revwalk-create repo start-rev topological-p) -> user-ptr<git_revwalk>
fn revwalkCreate(env: emacs.Env, repo_val: emacs.Value, start_rev_val: emacs.Value, topological: bool) !emacs.Value {
    const repo = try unwrapRepo(env, repo_val);

    var walker: ?*c.git_revwalk = null;
    try checkGit(c.git_revwalk_new(&walker, repo));
    errdefer c.git_revwalk_free(walker);

    const sort_mode: c_uint = if (topological)
        (c.GIT_SORT_TOPOLOGICAL | c.GIT_SORT_TIME)
    else
        c.GIT_SORT_TIME;
    try checkGit(c.git_revwalk_sorting(walker, sort_mode));

    var arena = env.arena(std.heap.smp_allocator);
    defer arena.deinit();

    const start_rev = try env.extractString(arena.allocator(), start_rev_val);
    if (start_rev.len == 0 or std.mem.eql(u8, start_rev, "HEAD")) {
        _ = c.git_revwalk_push_head(walker);
    } else {
        var obj: ?*c.git_object = null;
        try checkGit(c.git_revparse_single(&obj, repo, start_rev.ptr));
        defer c.git_object_free(obj);
        try checkGit(c.git_revwalk_push(walker, c.git_object_id(obj)));
    }

    return env.makeUserPointer(c.git_revwalk, walker.?, freeRevwalk);
}

/// (zgit-revwalk-next walker count) -> vector of commit plists
fn revwalkNext(env: emacs.Env, walker_val: emacs.Value, count: i64) !emacs.Value {
    const walker = try unwrapRevwalk(env, walker_val);
    const repo = c.git_revwalk_repository(walker);
    const limit: usize = if (count > 0) @intCast(count) else 50;

    var arena = env.arena(std.heap.smp_allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var results = try std.ArrayList(emacs.Value).initCapacity(alloc, @min(limit, 256));

    var oid: c.git_oid = undefined;
    var fetched: usize = 0;
    while (fetched < limit) : (fetched += 1) {
        const rc = c.git_revwalk_next(&oid, walker);
        if (rc == c.GIT_ITEROVER) break;
        try checkGit(rc);

        var commit: ?*c.git_commit = null;
        try checkGit(c.git_commit_lookup(&commit, repo, &oid));
        defer c.git_commit_free(commit);

        const item = try commitToPlist(env, alloc, commit.?);
        try results.append(alloc, item);
    }

    const vec = try emacs.Vector.create(env, results.items);
    return vec.value;
}

/// 零工作区检出：直接从指定版本（Commit/Tag/Branch）的 Tree 内存中提取文件文本
fn objectReadBlob(env: emacs.Env, repo_val: emacs.Value, rev_val: emacs.Value, file_path_val: emacs.Value) !emacs.Value {
    const repo = try unwrapRepo(env, repo_val);

    var arena = env.arena(std.heap.smp_allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const rev = try env.extractString(alloc, rev_val);
    var obj: ?*c.git_object = null;
    try checkGit(c.git_revparse_single(&obj, repo, rev.ptr));
    defer c.git_object_free(obj);

    var tree: ?*c.git_tree = null;
    try checkGit(c.git_object_peel(@ptrCast(&tree), obj, c.GIT_OBJECT_TREE));
    defer c.git_tree_free(tree);

    const file_path = try env.extractString(alloc, file_path_val);
    var entry: ?*c.git_tree_entry = null;
    if (c.git_tree_entry_bypath(&entry, tree, file_path.ptr) < 0) {
        return env.nil;
    }
    defer c.git_tree_entry_free(entry);

    var blob_obj: ?*c.git_object = null;
    try checkGit(c.git_tree_entry_to_object(&blob_obj, repo, entry));
    defer c.git_object_free(blob_obj);

    if (c.git_object_type(blob_obj) != c.GIT_OBJECT_BLOB) {
        return env.nil;
    }

    const blob: *c.git_blob = @ptrCast(blob_obj);
    const raw_ptr: [*]const u8 = @ptrCast(c.git_blob_rawcontent(blob));
    const raw_size: usize = @intCast(c.git_blob_rawsize(blob));

    return env.makeString(raw_ptr[0..raw_size]);
}

/// (zgit-blame-file repo path) -> vector of blame hunk plists
fn blameFile(env: emacs.Env, repo_val: emacs.Value, path_val: emacs.Value) !emacs.Value {
    const repo = try unwrapRepo(env, repo_val);

    var arena = env.arena(std.heap.smp_allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const path = try env.extractString(alloc, path_val);
    var blame: ?*c.git_blame = null;
    try checkGit(c.git_blame_file(&blame, repo, path.ptr, null));
    defer c.git_blame_free(blame);

    const hunk_count = c.git_blame_get_hunk_count(blame);
    const items = try alloc.alloc(emacs.Value, hunk_count);

    for (0..hunk_count) |i| {
        const hunk = c.git_blame_get_hunk_byindex(blame, @intCast(i));
        var oid_buf: [65]u8 = undefined;
        const oid_str = formatOid(&oid_buf, &hunk.*.final_commit_id);

        const sig = hunk.*.final_signature;
        const author: []const u8 = if (sig != null and sig.*.name != null) std.mem.span(sig.*.name) else "";
        const time: i64 = if (sig != null) @intCast(sig.*.when.time) else 0;

        items[i] = try env.makePlist(.{
            .oid = oid_str,
            .start_line = @as(i64, @intCast(hunk.*.final_start_line_number)),
            .lines = @as(i64, @intCast(hunk.*.lines_in_hunk)),
            .author = author,
            .time = time,
        });
    }

    const vec = try emacs.Vector.create(env, items);
    return vec.value;
}

pub fn register(env: emacs.Env) !void {
    try env.makeFunction("zgit-commit-lookup", commitLookup, .{ .doc_string = "Lookup commit metadata plist by REV." });
    try env.makeFunction("zgit-revwalk-create", revwalkCreate, .{ .doc_string = "Create a revision walker starting at START-REV." });
    try env.makeFunction("zgit-revwalk-next", revwalkNext, .{ .doc_string = "Fetch next COUNT commits from WALKER." });
    try env.makeFunction("zgit-object-read-blob", objectReadBlob, .{ .doc_string = "Read FILE-PATH content directly from REV tree without checkout." });
    try env.makeFunction("zgit-blame-file", blameFile, .{ .doc_string = "Compute line-by-line blame hunks for PATH." });
}
