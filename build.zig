const std = @import("std");
const Link = enum { auto, system, bundled };
const SystemLua = struct { module: []const u8, version: std.SemanticVersion };
const lua_sources = &[_][]const u8{
    "lapi.c", "lcode.c", "lctype.c", "ldebug.c", "ldo.c", "ldump.c", "lfunc.c", "lgc.c", "llex.c", "lmem.c", "lobject.c", "lopcodes.c", "lparser.c", "lstate.c", "lstring.c", "ltable.c", "ltm.c", "lundump.c", "lvm.c", "lzio.c", "lauxlib.c", "lbaselib.c", "lcorolib.c", "ldblib.c", "liolib.c", "lmathlib.c", "loadlib.c", "loslib.c", "lstrlib.c", "ltablib.c", "lutf8lib.c", "linit.c",
};

fn findSystemLua(b: *std.Build) ?SystemLua {
    // System package metadata is mutable, so never cache this selection across builds.
    const pc = b.findProgram(.{ .names = &.{"pkg-config"} }) orelse return null;
    for ([_][]const u8{ "lua5.5", "lua55", "lua-5.5", "lua" }) |name| {
        switch (b.runFallible(&.{ pc, "--modversion", name }, .{ .stderr_behavior = .ignore, .stdout_limit = .limited(1024) })) {
            .success => |out| {
                const version = std.SemanticVersion.parse(std.mem.trim(u8, out, " \r\n\t")) catch continue;
                if (version.major != 5 or version.minor != 5 or version.patch < 1 or version.patch > 99 or version.pre != null) continue;
                return .{ .module = name, .version = version };
            },
            else => continue,
        }
    }
    return null;
}

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const mode = b.option(Link, "lua-link", "auto: compatible native system else pinned bundled; system: require it; bundled: pinned source") orelse .auto;
    const system = if (mode != .bundled and target.query.isNative()) findSystemLua(b) else null;

    const api = b.addTranslateC(.{
        .root_source_file = b.path("src/lua_api.h"),
        .target = target,
        .optimize = optimize,
    });
    var bundled: ?*std.Build.Step.Compile = null;
    if (system) |sys| {
        const release = 50500 + sys.version.patch;
        api.defineCMacro("LUA_MOD_EXPECTED_RELEASE", b.fmt("{d}", .{release}));
        api.linkSystemLibrary(sys.module, .{ .use_pkg_config = .force, .preferred_link_mode = .dynamic, .search_strategy = .mode_first });
        std.debug.print("LUA_SELECTION system {s} {f}\n", .{ sys.module, sys.version });
    } else if (mode == .system) {
        const fail = b.addFail("system Lua requested but native stable Lua >=5.5.1 <5.6.0 development package unavailable");
        api.step.dependOn(&fail.step);
    } else {
        const dep = b.lazyDependency("lua", .{}) orelse return;
        api.addIncludePath(dep.path(""));
        api.defineCMacro("LUA_MOD_EXPECTED_RELEASE", "50501");
        const lib = b.addLibrary(.{ .name = "lua-pinned", .linkage = .static, .root_module = b.createModule(.{ .target = target, .optimize = optimize, .link_libc = true, .strip = true }), .use_llvm = true });
        lib.root_module.addCSourceFiles(.{ .root = dep.path(""), .files = lua_sources, .flags = &.{ "-std=c99", "-DLUA_USE_POSIX", "-D_XOPEN_SOURCE=700" } });
        lib.root_module.addIncludePath(dep.path(""));
        lib.root_module.linkSystemLibrary("m", .{});
        bundled = lib;
        b.addNamedLazyPath("lua-license", dep.path("lua.h"));
        std.debug.print("LUA_SELECTION bundled 5.5.1 ({s})\n", .{if (mode == .bundled) "explicit" else if (!target.query.isNative()) "non-native target" else "no compatible system package"});
    }

    const lua = b.addModule("lua", .{
        .root_source_file = b.path("src/Lua.zig"),
        .target = target,
        .optimize = optimize,
    });
    lua.addImport("lua_api", api.createModule());
    if (bundled) |lib| lua.linkLibrary(lib);

    const tests = b.addTest(.{ .name = "lua-mod", .root_module = lua });
    const audit = b.addSystemCommand(&.{ "zig-audit", "check" });
    audit.setCwd(b.path("."));
    const check = b.step("check", "Compile lua-mod tests and audit owned Zig");
    check.dependOn(&audit.step);
    check.dependOn(&tests.step);
    b.step("test", "Run the Lua embedding tests").dependOn(&b.addRunArtifact(tests).step);
    b.default_step = check;
}
