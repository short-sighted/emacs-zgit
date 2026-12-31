const std = @import("std");

const DistTarget = struct {
    query: std.Target.Query,
    sub_dir: []const u8,
};

const dist_targets = [_]DistTarget{
    .{ .query = .{ .cpu_arch = .x86_64, .os_tag = .windows, .abi = .gnu }, .sub_dir = "windows-x86_64" },
    .{ .query = .{ .cpu_arch = .aarch64, .os_tag = .windows, .abi = .gnu }, .sub_dir = "windows-aarch64" },
    .{ .query = .{ .cpu_arch = .x86_64, .os_tag = .linux, .abi = .gnu }, .sub_dir = "linux-x86_64" },
    .{ .query = .{ .cpu_arch = .aarch64, .os_tag = .linux, .abi = .gnu }, .sub_dir = "linux-aarch64" },
    .{ .query = .{ .cpu_arch = .x86_64, .os_tag = .macos }, .sub_dir = "macos-x86_64" },
    .{ .query = .{ .cpu_arch = .aarch64, .os_tag = .macos }, .sub_dir = "macos-aarch64" },
};

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // 1. 默认构建当前宿主平台动态库：zig build
    const lib = createZgitLibrary(b, target, optimize);
    b.installArtifact(lib);

    // 2. 单元测试步骤：zig build test
    const unit_tests = b.addTest(.{
        .root_module = lib.root_module,
    });
    const run_tests = b.addRunArtifact(unit_tests);
    const test_step = b.step("test", "Run Zig unit tests");
    test_step.dependOn(&run_tests.step);

    // 3. 三平台交叉编译打包：zig build dist
    const dist_step = b.step("dist", "Cross-compile release dynamic libraries for Windows, Linux, and macOS");
    for (dist_targets) |dt| {
        const resolved = b.resolveTargetQuery(dt.query);
        const dist_lib = createZgitLibrary(b, resolved, .ReleaseFast);
        const install_dist = b.addInstallArtifact(dist_lib, .{
            .dest_dir = .{ .override = .{ .custom = b.fmt("dist/{s}", .{dt.sub_dir}) } },
        });
        dist_step.dependOn(&install_dist.step);
    }
}

fn createZgitLibrary(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
) *std.Build.Step.Compile {
    // 获取 zig-emacs 依赖模块
    const emacs_dep = b.dependency("emacs", .{
        .target = target,
        .optimize = optimize,
    });

    // 获取静态编译的 libgit2（内置 MbedTLS 与 zlib，确保单文件零外部 DLL/SO 依赖）

    const libgit2_dep = b.dependency("libgit2", .{
        .target = target,
        .optimize = optimize,
        .@"enable-ssh" = false,
        .@"tls-backend" = .mbedtls,
    });

    const mod = b.createModule(.{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });

    // 直接使用 allyourcodebase/libgit2 导出的 Zig 模块与静态库
    mod.addImport("git2", libgit2_dep.module("git2"));
    mod.addImport("emacs", emacs_dep.module("emacs"));
    mod.linkLibrary(libgit2_dep.artifact("git2"));

    // 补充各平台网络与加密所需的系统底层库
    const os_tag = target.result.os.tag;
    switch (os_tag) {
        .windows => {
            mod.linkSystemLibrary("ws2_32", .{});
            mod.linkSystemLibrary("crypt32", .{});
            mod.linkSystemLibrary("rpcrt4", .{});
            mod.linkSystemLibrary("ole32", .{});
        },
        .macos => {
            mod.linkFramework("CoreFoundation", .{});
            mod.linkFramework("Security", .{});
        },
        else => {},
    }

    // 创建动态链接库：Windows 产出 zgit.dll，Linux 产出 libzgit.so，macOS 产出 libzgit.dylib
    const lib = b.addLibrary(.{
        .name = "zgit",
        .linkage = .dynamic,
        .root_module = mod,
    });

    // 确保 Windows 下导出 emacs_module_init 与 plugin_is_GPL_compatible 符号
    if (os_tag == .windows) {
        lib.rdynamic = true;
    }

    return lib;
}
