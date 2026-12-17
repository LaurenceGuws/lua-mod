//! Bounded, library-free Lua evaluation. Consumers own their schemas.
const Lua = @This();
const std = @import("std");
const api = @import("lua_api");

/// Admission budgets for one interpreter and a single script execution.
pub const Limits = struct {
    source_bytes: usize = 64 * 1024,
    heap_bytes: usize = 1024 * 1024,
    instructions: u31 = 100_000,
};

// zig-audit: acknowledge anyopaque
// reason: Lua represents allocator memory, its userdata, and light-userdata identities with C void pointers.
const CMemory = ?*anyopaque;

const Heap = struct {
    used: usize = 0,
    limit: usize,

    fn resize(context: CMemory, ptr: CMemory, old_size: usize, size: usize) callconv(.c) CMemory {
        // zig-audit: acknowledge ptr_cast
        // reason: lua_newstate receives this exact stable Heap object as allocator userdata.
        // zig-audit: acknowledge align_cast
        // reason: The same userdata pointer retains the original Zig Heap alignment.
        const heap: *Heap = @ptrCast(@alignCast(context.?));
        // For a fresh allocation Lua passes a type tag, not a byte count.
        const prior = if (ptr != null) old_size else 0;
        std.debug.assert(prior <= heap.used);
        if (size == 0) {
            std.c.free(ptr);
            heap.used -= prior;
            return null;
        }
        const retained = heap.used - prior;
        if (size > heap.limit - retained) return null;
        const result = std.c.realloc(ptr, size) orelse return null;
        heap.used = retained + size;
        return result;
    }
};

state: *api.lua_State,
heap: Heap,
limits: Limits,

/// Creates an empty interpreter. Keep this owner at a stable address until deinit.
pub fn init(self: *Lua, limits: Limits) !void {
    if (limits.source_bytes == 0 or limits.heap_bytes == 0 or limits.instructions == 0)
        return error.InvalidLimits;
    self.limits = limits;
    self.heap = .{ .limit = limits.heap_bytes };
    self.state = api.lua_newstate(Heap.resize, &self.heap, 0x582904) orelse return error.OutOfMemory;
}

/// Releases the VM and all its owned memory, including on execution failure.
pub fn deinit(self: *Lua) void {
    api.lua_close(self.state);
    std.debug.assert(self.heap.used == 0);
    self.* = undefined;
}

/// Evaluates text and returns one value borrowed until the next run or deinit.
/// The debug table and budget marker live only in a trusted Lua closure.
pub fn run(self: *Lua, source: []const u8) !Value {
    if (source.len == 0 or source.len > self.limits.source_bytes) return error.InvalidSourceSize;
    const state = self.state;
    api.lua_settop(state, 0);
    errdefer api.lua_settop(state, 0);

    if (api.lua_checkstack(state, 8) == 0) return error.OutOfMemory;
    api.lua_pushcclosure(state, api.luaopen_debug, 0);
    try checkStatus(state, api.lua_pcallk(state, 0, 1, 0, 0, null), &self.heap);

    // Set the instruction hook wholly within Lua. The error function is
    // lua_error itself, not a Zig callback. No library is exposed as a global.
    const install_hook =
        \\local debug, raise, marker, budget = ...
        \\debug.sethook(function() raise(marker) end, "", budget)
    ;
    try checkStatus(state, api.luaL_loadbufferx(state, install_hook.ptr, install_hook.len, "budget setup", "t"), &self.heap);
    api.lua_pushvalue(state, 1);
    api.lua_pushcclosure(state, api.lua_error, 0);
    api.lua_pushlightuserdata(state, &self.heap);
    api.lua_pushinteger(state, self.limits.instructions);
    defer api.lua_sethook(state, null, 0, 0);
    try checkStatus(state, api.lua_pcallk(state, 4, 0, 0, 0, null), &self.heap);
    api.lua_settop(state, 0);

    try checkStatus(state, api.luaL_loadbufferx(state, source.ptr, source.len, "config", "t"), &self.heap);
    try checkStatus(state, api.lua_pcallk(state, 0, 1, 0, 0, null), &self.heap);
    return .{ .state = state, .index = 1 };
}

fn checkStatus(state: *api.lua_State, status: c_int, heap: *Heap) !void {
    switch (status) {
        api.LUA_OK => return,
        api.LUA_ERRMEM => return error.OutOfMemory,
        else => {
            if (api.lua_type(state, -1) == api.LUA_TLIGHTUSERDATA and
                sameMarker(state, heap))
                return error.InstructionLimit;
            return error.ScriptRejected;
        },
    }
}

fn sameMarker(state: *api.lua_State, heap: *Heap) bool {
    return api.lua_touserdata(state, -1) == @as(CMemory, heap);
}

/// A borrowed stack value. Iteration entries expire on the next turn.
pub const Value = struct {
    state: *api.lua_State,
    index: c_int,

    /// Returns only actual Lua strings; does not coerce numbers or allocate.
    pub fn string(self: Value) ?[]const u8 {
        if (api.lua_type(self.state, self.index) != api.LUA_TSTRING) return null;
        var length: usize = 0;
        const bytes = api.lua_tolstring(self.state, self.index, &length);
        return bytes[0..length];
    }

    /// Returns only an actual Lua integer.
    pub fn integer(self: Value) ?i64 {
        if (api.lua_isinteger(self.state, self.index) == 0) return null;
        return api.lua_tointegerx(self.state, self.index, null);
    }

    /// Iterates a table without coercing keys or invoking metamethods.
    pub fn table(self: Value) !Table {
        if (api.lua_type(self.state, self.index) != api.LUA_TTABLE) return error.ExpectedTable;
        if (api.lua_checkstack(self.state, 2) == 0) return error.OutOfMemory;
        const top = api.lua_gettop(self.state);
        api.lua_pushnil(self.state);
        return .{ .value = self, .top = top };
    }
};

/// Scoped iterator. Close nested iterators before advancing their parent.
pub const Table = struct {
    value: Value,
    top: c_int,
    phase: enum { first, entry, done } = .first,

    /// Borrows a table's key and value until the next advance or deinit.
    pub const Entry = struct { key: Value, value: Value };

    /// Visits the next pair. The original Lua key remains untouched on stack.
    pub fn next(self: *Table) ?Entry {
        const state = self.value.state;
        switch (self.phase) {
            .first => {},
            .entry => api.lua_settop(state, self.top + 1),
            .done => return null,
        }
        if (api.lua_next(state, self.value.index) == 0) {
            self.phase = .done;
            return null;
        }
        self.phase = .entry;
        return .{
            .key = .{ .state = state, .index = self.top + 1 },
            .value = .{ .state = state, .index = self.top + 2 },
        };
    }

    /// Retires the iterator's borrowed key and value from the stack.
    pub fn deinit(self: *Table) void {
        api.lua_settop(self.value.state, self.top);
        self.* = undefined;
    }
};

test "execution distinguishes source, instruction, and heap limits" {
    var vm: Lua = undefined;
    try vm.init(.{});
    defer vm.deinit();
    const oversized: [64 * 1024 + 1]u8 = @splat(' ');
    try std.testing.expectError(error.InvalidSourceSize, vm.run(&oversized));
    try std.testing.expectError(error.InstructionLimit, vm.run("while true do end"));
    try std.testing.expectError(error.OutOfMemory, vm.run("local s='x'; for i=1,21 do s=s..s end; return s"));
}

test "a rejected script leaves the module reusable without stale stack or budget" {
    var vm: Lua = undefined;
    try vm.init(.{ .instructions = 1000 });
    defer vm.deinit();
    try std.testing.expectError(error.InstructionLimit, vm.run("while true do end"));
    try std.testing.expectError(error.OutOfMemory, vm.run("local s='x'; for i=1,21 do s=s..s end; return s"));
    const result = try vm.run("return 7");
    try std.testing.expectEqual(@as(?i64, 7), result.integer());
}
