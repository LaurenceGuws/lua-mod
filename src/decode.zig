//! Strict copying of declarative Lua data into caller-owned Zig schemas.
const std = @import("std");
const Lua = @import("Lua.zig");

/// Limits native copies separately from the VM heap and execution budgets.
pub const Options = struct {
    max_depth: usize = 16,
    max_items: usize = 16_384,
    max_bytes: usize = 4 * 1024 * 1024,
    diagnostic: ?*Diagnostic = null,
};

/// First failing path, truncated if necessary. Valid until the next decode.
pub const Diagnostic = struct {
    bytes: [256]u8 = undefined,
    len: usize = 0,

    /// Borrow the diagnostic path; strings are not copied from the value itself.
    pub fn path(self: *const Diagnostic) []const u8 {
        return self.bytes[0..self.len];
    }
};

/// Schema shape, exact value type, and native decode budget failures.
pub const Error = error{
    OutOfMemory,
    ExpectedTable,
    ExpectedString,
    ExpectedInteger,
    ExpectedBoolean,
    ExpectedFieldName,
    UnknownField,
    MissingField,
    InvalidEnum,
    IntegerRange,
    SparseArray,
    DecodeBudget,
};

const Context = struct {
    arena: std.mem.Allocator,
    options: Options,
    items: usize = 0,
    bytes: usize = 0,
    location: Diagnostic = .{},

    fn append(self: *Context, part: []const u8) void {
        const n = @min(part.len, self.location.bytes.len - self.location.len);
        @memcpy(self.location.bytes[self.location.len..][0..n], part[0..n]);
        self.location.len += n;
    }

    fn record(self: *Context) void {
        if (self.options.diagnostic) |d| {
            if (d.len == 0) d.* = self.location;
        }
    }

    fn allocate(self: *Context, comptime T: type, n: usize) Error![]T {
        const bytes = std.math.mul(usize, @sizeOf(T), n) catch return error.DecodeBudget;
        if (bytes > self.options.max_bytes - self.bytes) return error.DecodeBudget;
        self.bytes += bytes;
        return self.arena.alloc(T, n);
    }

    fn read(self: *Context, comptime T: type, v: Lua.Value, depth: usize) Error!T {
        return self.readInner(T, v, depth) catch |err| {
            self.record();
            return err;
        };
    }

    fn readInner(self: *Context, comptime T: type, v: Lua.Value, depth: usize) Error!T {
        if (depth > self.options.max_depth or self.items == self.options.max_items) return error.DecodeBudget;
        self.items += 1;
        switch (@typeInfo(T)) {
            .bool => return v.boolean() orelse error.ExpectedBoolean,
            .int => return std.math.cast(T, v.integer() orelse return error.ExpectedInteger) orelse error.IntegerRange,
            .@"enum" => return std.meta.stringToEnum(T, v.string() orelse return error.ExpectedString) orelse error.InvalidEnum,
            .optional => |o| return try self.read(o.child, v, depth + 1),
            .pointer => |p| {
                if (p.size != .slice or p.sentinel() != null) @compileError("Lua decode supports unsentinelled slices, not arbitrary pointers: " ++ @typeName(T));
                if (p.child == u8) {
                    const str = v.string() orelse return error.ExpectedString;
                    const owned = try self.allocate(u8, str.len);
                    @memcpy(owned, str);
                    return owned;
                }
                var arr = v.array(self.options.max_items - self.items) catch |err| switch (err) {
                    error.ArrayBounds => return error.DecodeBudget,
                    error.OutOfMemory => return error.OutOfMemory,
                    error.ExpectedTable => return error.ExpectedTable,
                    error.SparseArray => return error.SparseArray,
                };
                defer arr.deinit();
                const owned = try self.allocate(p.child, arr.len);
                for (owned, 0..) |*element, i| {
                    const previous = self.location.len;
                    defer self.location.len = previous;
                    var index: [32]u8 = undefined;
                    self.append(std.fmt.bufPrint(&index, "[{d}]", .{i + 1}) catch return error.DecodeBudget);
                    element.* = try self.read(p.child, arr.next().?, depth + 1);
                }
                return owned;
            },
            .@"struct" => |info| {
                var out: T = undefined;
                var seen: [info.field_names.len]bool = @splat(false);
                var fields = try v.table();
                defer fields.deinit();
                while (fields.next()) |entry| {
                    const key = entry.key.string() orelse return error.ExpectedFieldName;
                    const previous = self.location.len;
                    defer self.location.len = previous;
                    self.append(".");
                    self.append(key);
                    var found = false;
                    inline for (info.field_names, info.field_types, info.field_attrs, 0..) |name, field_type, attrs, i| {
                        if (attrs.@"comptime") @compileError("Lua decode does not support comptime fields");
                        if (std.mem.eql(u8, key, name)) {
                            @field(out, name) = try self.read(field_type, entry.value, depth + 1);
                            seen[i] = true;
                            found = true;
                        }
                    }
                    if (!found) {
                        self.record();
                        return error.UnknownField;
                    }
                }
                inline for (info.field_names, info.field_types, info.field_attrs, 0..) |name, field_type, attrs, i| {
                    if (!seen[i]) {
                        if (attrs.defaultValue(field_type)) |default| {
                            @field(out, name) = default;
                        } else {
                            self.append(".");
                            self.append(name);
                            self.record();
                            return error.MissingField;
                        }
                    }
                }
                return out;
            },
            else => @compileError("Unsupported Lua declaration schema type: " ++ @typeName(T)),
        }
    }
};

/// Copy a borrowed result into a Zig schema. Use a caller-owned arena and
/// discard that arena on failure; no returned data borrows the Lua stack.
/// Unknown keys, missing required fields, sparse arrays and coercion are refused.
pub fn value(comptime T: type, v: Lua.Value, arena: std.mem.Allocator, options: Options) Error!T {
    if (options.diagnostic) |d| d.len = 0;
    var ctx: Context = .{ .arena = arena, .options = options };
    ctx.append("$");
    return ctx.read(T, v, 0);
}

const Fixture = struct {
    const Item = struct { name: []const u8, limit: u16 = 10 };
    items: []const Item,
    enabled: bool = true,
    mode: enum { first, second },
    optional: ?[]const u8 = null,
};

test "typed declaration copies values and defaults beyond VM lifetime" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var result: Fixture = undefined;
    {
        var vm: Lua = undefined;
        try vm.initWithLibraries(.{}, .{ .base = true, .table = true });
        defer vm.deinit();
        const v = try vm.run("local items = {{name='one'}, {name='two',limit=42}}; return {items=items,mode='second',enabled=false}");
        result = try v.decode(Fixture, arena.allocator(), .{});
        vm.discardResult();
    }
    try std.testing.expectEqualStrings("one", result.items[0].name);
    try std.testing.expectEqual(@as(u16, 10), result.items[0].limit);
    try std.testing.expectEqual(@as(u16, 42), result.items[1].limit);
    try std.testing.expectEqual(@as(@TypeOf(result.mode), .second), result.mode);
    try std.testing.expect(!result.enabled);
    try std.testing.expect(result.optional == null);
}

test "typed declaration refuses bad shapes and reports the failing path" {
    var vm: Lua = undefined;
    try vm.init(.{});
    defer vm.deinit();
    const cases = [_]struct { source: []const u8, err: Error, path: []const u8 }{
        .{ .source = "return {items={{name='one',limt=4}},mode='first'}", .err = error.UnknownField, .path = "$.items[1].limt" },
        .{ .source = "return {items={{limit=4}},mode='first'}", .err = error.MissingField, .path = "$.items[1].name" },
        .{ .source = "return {items={{name=5}},mode='first'}", .err = error.ExpectedString, .path = "$.items[1].name" },
        .{ .source = "return {items={{name='x',limit=-1}},mode='first'}", .err = error.IntegerRange, .path = "$.items[1].limit" },
        .{ .source = "return {items={[2]={name='x'}},mode='first'}", .err = error.SparseArray, .path = "$.items" },
        .{ .source = "return {items={},mode='third'}", .err = error.InvalidEnum, .path = "$.mode" },
    };
    for (cases) |case| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        var diagnostic: Diagnostic = .{};
        const v = try vm.run(case.source);
        try std.testing.expectError(case.err, v.decode(Fixture, arena.allocator(), .{ .diagnostic = &diagnostic }));
        try std.testing.expectEqualStrings(case.path, diagnostic.path());
    }
}

test "typed declaration bounds native copies and repeated references" {
    var vm: Lua = undefined;
    try vm.init(.{});
    defer vm.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const v = try vm.run("local one={name='abc'}; return {items={one,one},mode='first'}");
    try std.testing.expectError(error.DecodeBudget, v.decode(Fixture, arena.allocator(), .{ .max_bytes = 1 }));
    try std.testing.expectError(error.DecodeBudget, v.decode(Fixture, arena.allocator(), .{ .max_depth = 2 }));
    try std.testing.expectError(error.DecodeBudget, v.decode(Fixture, arena.allocator(), .{ .max_items = 3 }));
}
