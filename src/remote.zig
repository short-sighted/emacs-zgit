const std = @import("std");
const emacs = @import("emacs");
const root = @import("root.zig");
const repo_mod = @import("repo.zig");
const c = root.c;
const checkGit = repo_mod.checkGit;

fn unwrapRepo(env: emacs.Env, val: emacs.Value) !*c.git_repository {
    return env.getUserPointer(c.git_repository, val) orelse error.InvalidRepositoryHandle;
}

/// 辅助函数：通过 zig-emacs Channel 的 std.Io.Writer 发送单行 S-exp 帧
fn sendChannelLine(channel: *emacs.Channel, comptime fmt: []const u8, args: anytype) !void {
    var io_buf: [512]u8 = undefined;
    var cw = channel.writer(&io_buf);
    try cw.writer.print(fmt ++ "\n", args);
    try cw.writer.flush();
}

/// (zgit-remote-list repo) -> vector of (:name "..." :url "..." :pushurl "...")
fn remoteList(env: emacs.Env, repo_val: emacs.Value) !emacs.Value {
    const repo = try unwrapRepo(env, repo_val);

    var str_arr: c.git_strarray = .{ .strings = null, .count = 0 };
    try checkGit(c.git_remote_list(&str_arr, repo));
    defer c.git_strarray_dispose(&str_arr);

    var arena = env.arena(std.heap.smp_allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const items = try alloc.alloc(emacs.Value, str_arr.count);
    for (0..str_arr.count) |i| {
        const name_ptr = str_arr.strings[i];
        const name = std.mem.span(name_ptr);

        var remote: ?*c.git_remote = null;
        try checkGit(c.git_remote_lookup(&remote, repo, name_ptr));
        defer c.git_remote_free(remote);

        const raw_url = c.git_remote_url(remote);
        const raw_push = c.git_remote_pushurl(remote);

        items[i] = try env.makePlist(.{
            .name = name,
            .url = if (raw_url != null) std.mem.span(raw_url) else "",
            .pushurl = if (raw_push != null) std.mem.span(raw_push) else "",
        });
    }

    const vec = try emacs.Vector.create(env, items);
    return vec.value;
}

const CloneTask = struct {
    channel: emacs.Channel,
    req_id: i64,
    url: [:0]const u8,
    dest: [:0]const u8,
    depth: i32,
};

fn transferProgressCb(stats: [*c]const c.git_indexer_progress, payload: ?*anyopaque) callconv(.c) c_int {
    const task: *CloneTask = @ptrCast(@alignCast(payload));
    const recv = stats.*.received_objects;
    const total = stats.*.total_objects;

    if (recv % 50 == 0 or recv == total) {
        sendChannelLine(
            &task.channel,
            "(:req-id {d} :event :progress :received {d} :total {d} :bytes {d})",
            .{ task.req_id, recv, total, stats.*.received_bytes },
        ) catch return -1; // 管道已关闭时返回 -1 中止传输
    }
    return 0;
}

fn cloneWorker(task: *CloneTask) void {
    const alloc = std.heap.c_allocator;
    defer {
        task.channel.deinit() catch {};
        alloc.free(task.url);
        alloc.free(task.dest);
        alloc.destroy(task);
    }

    var opts: c.git_clone_options = undefined;
    _ = c.git_clone_options_init(&opts, c.GIT_CLONE_OPTIONS_VERSION);
    if (task.depth > 0) {
        opts.fetch_opts.depth = task.depth;
    }
    opts.fetch_opts.callbacks.transfer_progress = transferProgressCb;
    opts.fetch_opts.callbacks.payload = task;

    var repo: ?*c.git_repository = null;
    const rc = c.git_clone(&repo, task.url.ptr, task.dest.ptr, &opts);

    if (rc == 0) {
        c.git_repository_free(repo);
        sendChannelLine(&task.channel, "(:req-id {d} :event :all-done :status :ok)", .{task.req_id}) catch {};
    } else {
        const err = c.git_error_last();
        const raw_msg = if (err != null and err.*.message != null) std.mem.span(err.*.message) else "clone failed";
        sendChannelLine(&task.channel, "(:req-id {d} :event :all-done :status :err :msg \"{s}\")", .{ task.req_id, raw_msg }) catch {};
    }
}

/// (zgit-clone-async pipe req-id url dest-path depth) -> t
fn cloneAsync(env: emacs.Env, pipe_val: emacs.Value, req_id: i64, url_val: emacs.Value, dest_val: emacs.Value, depth: i64) !bool {
    var channel = try env.openChannel(pipe_val);
    errdefer channel.deinit() catch {};

    const alloc = std.heap.c_allocator;
    const task = try alloc.create(CloneTask);
    errdefer alloc.destroy(task);

    // 异步跨线程任务直接用 c_allocator 提取独立生命周期的空终止字符串
    const url = try env.extractString(alloc, url_val);
    errdefer alloc.free(url);
    const dest = try env.extractString(alloc, dest_val);
    errdefer alloc.free(dest);

    task.* = .{
        .channel = channel,
        .req_id = req_id,
        .url = url,
        .dest = dest,
        .depth = if (depth > 0) @intCast(depth) else 0,
    };

    root.global_group.async(root.globalIo(), cloneWorker, .{task});
    return true;
}

const FetchTask = struct {
    channel: emacs.Channel,
    req_id: i64,
    repo_path: [:0]const u8,
    remote_name: [:0]const u8,
};

fn fetchWorker(task: *FetchTask) void {
    const alloc = std.heap.c_allocator;
    defer {
        task.channel.deinit() catch {};
        alloc.free(task.repo_path);
        alloc.free(task.remote_name);
        alloc.destroy(task);
    }

    var repo: ?*c.git_repository = null;
    if (c.git_repository_open_ext(&repo, task.repo_path.ptr, c.GIT_REPOSITORY_OPEN_NO_SEARCH, null) < 0) {
        sendChannelLine(&task.channel, "(:req-id {d} :event :all-done :status :err :msg \"open repo failed\")", .{task.req_id}) catch {};
        return;
    }
    defer c.git_repository_free(repo);

    var remote: ?*c.git_remote = null;
    if (c.git_remote_lookup(&remote, repo, task.remote_name.ptr) < 0) {
        sendChannelLine(&task.channel, "(:req-id {d} :event :all-done :status :err :msg \"remote not found\")", .{task.req_id}) catch {};
        return;
    }
    defer c.git_remote_free(remote);

    var fetch_opts: c.git_fetch_options = undefined;
    _ = c.git_fetch_options_init(&fetch_opts, c.GIT_FETCH_OPTIONS_VERSION);

    const rc = c.git_remote_fetch(remote, null, &fetch_opts, null);
    if (rc == 0) {
        sendChannelLine(&task.channel, "(:req-id {d} :event :all-done :status :ok)", .{task.req_id}) catch {};
    } else {
        const err = c.git_error_last();
        const raw_msg = if (err != null and err.*.message != null) std.mem.span(err.*.message) else "fetch failed";
        sendChannelLine(&task.channel, "(:req-id {d} :event :all-done :status :err :msg \"{s}\")", .{ task.req_id, raw_msg }) catch {};
    }
}

/// (zgit-fetch-async pipe req-id repo-path remote-name) -> t
fn fetchAsync(env: emacs.Env, pipe_val: emacs.Value, req_id: i64, repo_path_val: emacs.Value, remote_name_val: emacs.Value) !bool {
    var channel = try env.openChannel(pipe_val);
    errdefer channel.deinit() catch {};

    const alloc = std.heap.c_allocator;
    const task = try alloc.create(FetchTask);
    errdefer alloc.destroy(task);

    const repo_path = try env.extractString(alloc, repo_path_val);
    errdefer alloc.free(repo_path);
    const remote_name = try env.extractString(alloc, remote_name_val);
    errdefer alloc.free(remote_name);

    task.* = .{
        .channel = channel,
        .req_id = req_id,
        .repo_path = repo_path,
        .remote_name = remote_name,
    };

    root.global_group.async(root.globalIo(), fetchWorker, .{task});
    return true;
}

pub fn register(env: emacs.Env) !void {
    try env.makeFunction("zgit-remote-list", remoteList, .{ .doc_string = "List all configured remotes for REPO." });
    try env.makeFunction("zgit-clone-async", cloneAsync, .{ .doc_string = "Asynchronously clone URL to DEST with optional shallow DEPTH." });
    try env.makeFunction("zgit-fetch-async", fetchAsync, .{ .doc_string = "Asynchronously fetch REMOTE-NAME for repository at REPO-PATH." });
}
