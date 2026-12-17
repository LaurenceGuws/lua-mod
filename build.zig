const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const api = b.addTranslateC(.{
        .root_source_file = b.path("src/lua_api.h"),
        .target = target,
        .optimize = optimize,
    });
    api.linkSystemLibrary("lua5.5", .{ .use_pkg_config = .force });
    const lua = b.addModule("lua", .{
        .root_source_file = b.path("src/Lua.zig"),
        .target = target,
        .optimize = optimize,
    });
    lua.addImport("lua_api", api.createModule());

    const tests = b.addTest(.{ .name = "lua-mod", .root_module = lua });
    const audit = b.addSystemCommand(&.{ "zig-audit", "check" });
    audit.setCwd(b.path("."));
    const check = b.step("check", "Compile lua-mod tests and audit owned Zig");
    check.dependOn(&audit.step);
    check.dependOn(&tests.step);
    b.step("test", "Run the Lua embedding tests").dependOn(&b.addRunArtifact(tests).step);
    b.default_step = check;
}
