//! Bounded Lua evaluation and callbacks. Consumers own their schemas.
const Lua = @This();
const std = @import("std");
const api = @import("lua_api");

/// Admission budgets for one interpreter and a single script execution.
pub const Limits = struct {
    source_bytes: usize = 64 * 1024,
    heap_bytes: usize = 1024 * 1024,
    instructions: u31 = 100_000,
    callbacks: u16 = 0,
};

// zig-audit: acknowledge anyopaque
// reason: Lua represents allocator memory, its userdata, and light-userdata identities with C void pointers.
const CMemory = ?*anyopaque;

const Heap = struct {
    used: usize = 0,
    limit: usize,
    peak: usize = 0,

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
        heap.peak = @max(heap.peak, heap.used);
        return result;
    }
};

/// Explicitly admitted standard libraries. Base excludes loaders, protected
/// calls, metatable mutation and host output; no debug/IO/OS/package library.
pub const Libraries = struct {
    base: bool = false,
    string: bool = false,
    table: bool = false,
    math: bool = false,
};

/// A retained function, valid until released or its VM closes.
pub const Callback = struct {
    owner: *Lua,
    slot: i64,
};

/// Stable native source adapter. The consumer owns source lookup, storage,
/// and lifetime. Return a byte count after writing into storage, or null.
pub const SourceProvider = struct {
    storage: []u8,
    read: *const fn (*SourceProvider, []const u8) ?usize,
};

state: *api.lua_State,
heap: Heap,
limits: Limits,
retained: u16 = 0,
next_callback: i64 = -1,
diagnostic: [160]u8 = undefined,
diagnostic_len: usize = 0,

/// Creates an empty interpreter. Keep this owner at a stable address until deinit.
pub fn init(self: *Lua, limits: Limits) !void {
    return self.initWithLibraries(limits, .{});
}

/// Creates an interpreter with only the specified restricted standard libraries.
pub fn initWithLibraries(self: *Lua, limits: Limits, libraries: Libraries) !void {
    if (limits.source_bytes == 0 or limits.heap_bytes == 0 or limits.instructions == 0)
        return error.InvalidLimits;
    self.* = .{
        .limits = limits,
        .heap = .{ .limit = limits.heap_bytes },
        .state = undefined,
    };
    self.state = api.lua_newstate(Heap.resize, &self.heap, 0x582904) orelse return error.OutOfMemory;
    errdefer self.deinit();
    const state = self.state;
    if (api.lua_checkstack(state, 8) == 0) return error.OutOfMemory;

    if (libraries.base or libraries.string or libraries.table or libraries.math) {
        const setup =
            \\local base, strings, tables, maths = ...
            \\if base then
            \\  base()
            \\  dofile,loadfile,load,print,collectgarbage,pcall,xpcall,setmetatable,getmetatable,warn = nil,nil,nil,nil,nil,nil,nil,nil,nil,nil
            \\end
            \\if strings then string = strings() end
            \\if tables then table = tables() end
            \\if maths then math = maths() end
        ;
        try self.checkStatus(api.luaL_loadbufferx(state, setup.ptr, setup.len, "library setup", "t"));
        for ([_]bool{ libraries.base, libraries.string, libraries.table, libraries.math }, [_]api.lua_CFunction{ api.luaopen_base, api.luaopen_string, api.luaopen_table, api.luaopen_math }) |enabled, open| {
            if (enabled) api.lua_pushcclosure(state, open, 0) else api.lua_pushnil(state);
        }
        try self.checkStatus(api.lua_pcallk(state, 4, 0, 0, 0, null));
    }

    // Private stack roots: hook installer, optional callback table and setter.
    // Nothing is exposed in globals. The hook never unwinds a Zig frame.
    api.lua_pushcclosure(state, api.luaopen_debug, 0);
    try self.checkStatus(api.lua_pcallk(state, 0, 1, 0, 0, null));
    const setup =
        \\local debug, raise, marker, callbacks = ...
        \\local sethook = debug.sethook
        \\local hook = function() raise(marker) end
        \\local install = function(budget) sethook(hook, "", budget) end
        \\if callbacks then
        \\  return install, {}, function(refs, slot, value) refs[slot] = value end
        \\end
        \\return install
    ;
    try self.checkStatus(api.luaL_loadbufferx(state, setup.ptr, setup.len, "budget setup", "t"));
    api.lua_pushvalue(state, 1);
    api.lua_pushcclosure(state, api.lua_error, 0);
    api.lua_pushlightuserdata(state, &self.heap);
    api.lua_pushboolean(state, @intFromBool(limits.callbacks != 0));
    try self.checkStatus(api.lua_pcallk(state, 4, self.rootCount(), 0, 0, null));
    api.lua_rotate(state, 1, -1);
    api.lua_settop(state, self.rootCount());
}

/// Releases the VM and all its owned memory, including all retained callbacks.
pub fn deinit(self: *Lua) void {
    api.lua_close(self.state);
    std.debug.assert(self.heap.used == 0);
    self.* = undefined;
}

/// Current Lua allocator bytes; excludes native process memory.
pub fn liveBytes(self: *const Lua) usize {
    return self.heap.used;
}

/// Peak Lua allocator bytes over this VM lifetime.
pub fn peakBytes(self: *const Lua) usize {
    return self.heap.peak;
}

/// Bounded copied error text from the most recent failed Lua operation.
pub fn lastDiagnostic(self: *const Lua) []const u8 {
    return self.diagnostic[0..self.diagnostic_len];
}

fn rootCount(self: *const Lua) c_int {
    return if (self.limits.callbacks == 0) 1 else 3;
}

fn installBudget(self: *Lua, instructions: u31) !void {
    const state = self.state;
    if (instructions == 0) return error.InvalidLimits;
    if (api.lua_checkstack(state, 3) == 0) return error.OutOfMemory;
    api.lua_pushvalue(state, 1);
    api.lua_pushinteger(state, instructions);
    try self.checkStatus(api.lua_pcallk(state, 1, 0, 0, 0, null));
}

/// Retire the borrowed result after the consumer has copied its native plan.
/// Retained callbacks remain valid. No iterator may be live.
pub fn discardResult(self: *Lua) void {
    api.lua_settop(self.state, self.rootCount());
}

/// Evaluates text in this VM's existing environment. Returned value is borrowed
/// until the next run/call or deinit. Retained callbacks survive until deinit.
pub fn run(self: *Lua, source: []const u8) !Value {
    self.diagnostic_len = 0;
    if (source.len == 0 or source.len > self.limits.source_bytes) return error.InvalidSourceSize;
    const state = self.state;
    const roots = self.rootCount();
    api.lua_settop(state, roots);
    errdefer api.lua_settop(state, roots);
    try self.checkStatus(api.luaL_loadbufferx(state, source.ptr, source.len, "config", "t"));
    defer api.lua_sethook(state, null, 0, 0);
    try self.installBudget(self.limits.instructions);
    try self.checkStatus(api.lua_pcallk(state, 0, 1, 0, 0, null));
    return .{ .state = state, .index = roots + 1 };
}

/// Evaluates a separate text chunk using the current result as its environment.
/// The result must be a table and no stack iterator may be live.
pub fn runWithEnvironment(self: *Lua, source: []const u8) !Value {
    self.diagnostic_len = 0;
    if (source.len == 0 or source.len > self.limits.source_bytes) return error.InvalidSourceSize;
    const state = self.state;
    const roots = self.rootCount();
    if (api.lua_gettop(state) != roots + 1 or api.lua_type(state, roots + 1) != api.LUA_TTABLE)
        return error.ExpectedEnvironment;
    errdefer api.lua_settop(state, roots);
    if (api.lua_checkstack(state, 4) == 0) return error.OutOfMemory;
    try self.checkStatus(api.luaL_loadbufferx(state, source.ptr, source.len, "config", "t"));
    api.lua_pushvalue(state, roots + 1);
    if (api.lua_setupvalue(state, -2, 1) == null) return error.ExpectedEnvironment;
    api.lua_rotate(state, roots + 1, -1);
    api.lua_settop(state, roots + 1);
    defer api.lua_sethook(state, null, 0, 0);
    try self.installBudget(self.limits.instructions);
    try self.checkStatus(api.lua_pcallk(state, 0, 1, 0, 0, null));
    return .{ .state = state, .index = roots + 1 };
}

/// Retains a borrowed function without disturbing the caller's stack iterator.
/// Simultaneously retained handles are bounded by the VM callback limit.
pub fn retain(self: *Lua, value: Value) !Callback {
    self.diagnostic_len = 0;
    const state = self.state;
    if (value.state != state or api.lua_type(state, value.index) != api.LUA_TFUNCTION)
        return error.ExpectedFunction;
    if (self.retained == self.limits.callbacks) return error.CallbackLimit;
    if (api.lua_checkstack(state, 5) == 0) return error.OutOfMemory;
    const top = api.lua_gettop(state);
    defer api.lua_settop(state, top);
    if (self.next_callback == std.math.minInt(i64)) return error.CallbackIdExhausted;
    const slot = self.next_callback;
    api.lua_pushvalue(state, 3);
    api.lua_pushvalue(state, 2);
    api.lua_pushinteger(state, slot);
    api.lua_pushvalue(state, value.index);
    try self.checkStatus(api.lua_pcallk(state, 3, 0, 0, 0, null));
    self.retained += 1;
    self.next_callback -= 1;
    return .{ .owner = self, .slot = slot };
}

/// Retire an exact callback without changing existing stack borrows.
pub fn release(self: *Lua, callback: Callback) !void {
    if (callback.owner != self or callback.slot >= 0 or callback.slot <= self.next_callback)
        return error.InvalidCallback;
    const state = self.state;
    if (api.lua_checkstack(state, 1) == 0) return error.OutOfMemory;
    const top = api.lua_gettop(state);
    defer api.lua_settop(state, top);
    if (api.lua_rawgeti(state, 2, callback.slot) != api.LUA_TFUNCTION) return error.InvalidCallback;
    api.lua_settop(state, top);
    api.lua_pushnil(state);
    // The key exists and deletion cannot allocate or invoke Lua.
    api.lua_rawseti(state, 2, callback.slot);
    self.retained -= 1;
}

/// Invokes a retained function with one integer argument and a fresh bounded
/// instruction budget. No borrowed stack iterator may be live during a call.
pub fn call(self: *Lua, callback: Callback, argument: i64, instructions: u31) !Value {
    self.diagnostic_len = 0;
    if (callback.owner != self or callback.slot >= 0 or callback.slot <= self.next_callback)
        return error.InvalidCallback;
    if (instructions == 0 or instructions > self.limits.instructions) return error.InvalidLimits;
    const state = self.state;
    const roots = self.rootCount();
    api.lua_settop(state, roots);
    errdefer api.lua_settop(state, roots);
    if (api.lua_checkstack(state, 4) == 0) return error.OutOfMemory;
    if (api.lua_rawgeti(state, 2, callback.slot) != api.LUA_TFUNCTION) return error.InvalidCallback;
    api.lua_pushinteger(state, argument);
    defer api.lua_sethook(state, null, 0, 0);
    try self.installBudget(instructions);
    try self.checkStatus(api.lua_pcallk(state, 1, 1, 0, 0, null));
    return .{ .state = state, .index = roots + 1 };
}

/// Passes the current borrowed result directly into a retained callback.
/// Like call(), this consumes the previous result and uses a fresh budget.
pub fn callWithResult(self: *Lua, callback: Callback, instructions: u31) !Value {
    self.diagnostic_len = 0;
    if (callback.owner != self or callback.slot >= 0 or callback.slot <= self.next_callback)
        return error.InvalidCallback;
    if (instructions == 0 or instructions > self.limits.instructions) return error.InvalidLimits;
    const state = self.state;
    const roots = self.rootCount();
    if (api.lua_gettop(state) != roots + 1) return error.ExpectedResult;
    errdefer api.lua_settop(state, roots);
    if (api.lua_checkstack(state, 4) == 0) return error.OutOfMemory;
    if (api.lua_rawgeti(state, 2, callback.slot) != api.LUA_TFUNCTION) return error.InvalidCallback;
    api.lua_rotate(state, roots + 1, 1);
    defer api.lua_sethook(state, null, 0, 0);
    try self.installBudget(instructions);
    try self.checkStatus(api.lua_pcallk(state, 1, 1, 0, 0, null));
    return .{ .state = state, .index = roots + 1 };
}

/// Give a trusted bootstrap callback a private source compiler and its
/// provider. The provider and its storage must outlive any retained use.
pub fn callWithSourceProvider(self: *Lua, callback: Callback, provider: *SourceProvider) !Value {
    self.diagnostic_len = 0;
    if (callback.owner != self or callback.slot >= 0 or callback.slot <= self.next_callback)
        return error.InvalidCallback;
    if (provider.storage.len == 0 or provider.storage.len > self.limits.source_bytes)
        return error.InvalidSourceSize;
    const state = self.state;
    const roots = self.rootCount();
    api.lua_settop(state, roots);
    errdefer api.lua_settop(state, roots);
    if (api.lua_checkstack(state, 6) == 0) return error.OutOfMemory;
    if (api.lua_rawgeti(state, 2, callback.slot) != api.LUA_TFUNCTION) return error.InvalidCallback;
    api.lua_pushcclosure(state, compileSource, 0);
    api.lua_pushlightuserdata(state, provider);
    defer api.lua_sethook(state, null, 0, 0);
    try self.installBudget(self.limits.instructions);
    try self.checkStatus(api.lua_pcallk(state, 2, 1, 0, 0, null));
    return .{ .state = state, .index = roots + 1 };
}

/// Hand one private, bounded integer function to a trusted Lua bootstrap.
/// The supplied operation must finish synchronously without re-entering Lua.
pub fn callWithIntegerFunction(
    self: *Lua,
    callback: Callback,
    comptime input_count: u4,
    comptime output_count: u4,
    comptime operation: fn ([input_count]i64) ?[output_count]i64,
) !Value {
    self.diagnostic_len = 0;
    if (callback.owner != self or callback.slot >= 0 or callback.slot <= self.next_callback)
        return error.InvalidCallback;
    const state = self.state;
    const roots = self.rootCount();
    api.lua_settop(state, roots);
    errdefer api.lua_settop(state, roots);
    if (api.lua_checkstack(state, 5) == 0) return error.OutOfMemory;
    if (api.lua_rawgeti(state, 2, callback.slot) != api.LUA_TFUNCTION) return error.InvalidCallback;
    const Adapter = struct {
        fn invoke(raw: ?*api.lua_State) callconv(.c) c_int {
            const vm = raw orelse return 0;
            if (api.lua_gettop(vm) != input_count) return 0;
            var args: [input_count]i64 = undefined;
            for (&args, 1..) |*arg, index| {
                const slot: c_int = @intCast(index);
                if (api.lua_isinteger(vm, slot) == 0) return 0;
                arg.* = api.lua_tointegerx(vm, slot, null);
            }
            const result = operation(args) orelse return 0;
            for (result) |value| api.lua_pushinteger(vm, value);
            return output_count;
        }
    };
    api.lua_pushcclosure(state, Adapter.invoke, 0);
    defer api.lua_sethook(state, null, 0, 0);
    try self.installBudget(self.limits.instructions);
    try self.checkStatus(api.lua_pcallk(state, 1, 1, 0, 0, null));
    return .{ .state = state, .index = roots + 1 };
}

// Source lookup returns normally before Lua compiles the text. lua_load
// protects parsing; the returned chunk runs in Lua under the enclosing hook.
fn compileSource(raw: ?*api.lua_State) callconv(.c) c_int {
    const state = raw orelse return 0;
    if (api.lua_type(state, 1) != api.LUA_TLIGHTUSERDATA or
        api.lua_type(state, 2) != api.LUA_TSTRING or api.lua_type(state, 3) != api.LUA_TTABLE) return 0;
    const context = api.lua_touserdata(state, 1) orelse return 0;
    // zig-audit: acknowledge ptr_cast
    // reason: The trusted bootstrap receives this exact SourceProvider pointer.
    // zig-audit: acknowledge align_cast
    // reason: The trusted bootstrap receives an aligned SourceProvider.
    const provider: *SourceProvider = @ptrCast(@alignCast(context));
    var len: usize = 0;
    const name = api.lua_tolstring(state, 2, &len) orelse return 0;
    const size = provider.read(provider, name[0..len]) orelse return 0;
    if (size == 0 or size > provider.storage.len or api.lua_checkstack(state, 3) == 0) return 0;
    const name_z = api.lua_tolstring(state, 2, null) orelse return 0;
    if (api.luaL_loadbufferx(state, provider.storage.ptr, size, name_z, "t") != api.LUA_OK) {
        api.lua_pushnil(state);
        api.lua_rotate(state, -2, 1);
        return 2;
    }
    api.lua_pushvalue(state, 3);
    if (api.lua_setupvalue(state, -2, 1) == null) return 0;
    return 1;
}

fn checkStatus(self: *Lua, status: c_int) !void {
    const state = self.state;
    switch (status) {
        api.LUA_OK => return,
        api.LUA_ERRMEM => return error.OutOfMemory,
        else => {
            if (api.lua_type(state, -1) == api.LUA_TLIGHTUSERDATA and
                sameMarker(state, &self.heap))
                return error.InstructionLimit;
            if (api.lua_type(state, -1) == api.LUA_TSTRING) {
                var len: usize = 0;
                const bytes = api.lua_tolstring(state, -1, &len);
                self.diagnostic_len = @min(len, self.diagnostic.len);
                @memcpy(self.diagnostic[0..self.diagnostic_len], bytes[0..self.diagnostic_len]);
            }
            return error.ScriptRejected;
        },
    }
}

fn sameMarker(state: *api.lua_State, heap: *Heap) bool {
    return api.lua_touserdata(state, -1) == @as(CMemory, heap);
}

/// Strict declaration decoding into native Zig schema values.
pub const Decode = @import("decode.zig");

/// A borrowed stack value. Iteration entries expire on the next turn.
pub const Value = struct {
    state: *api.lua_State,
    index: c_int,

    /// Copy a declaration into a caller-owned Zig arena.
    pub fn decode(self: Value, comptime T: type, arena: std.mem.Allocator, options: Decode.Options) Decode.Error!T {
        return Decode.value(T, self, arena, options);
    }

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

    /// Returns only an actual Lua boolean.
    pub fn boolean(self: Value) ?bool {
        if (api.lua_type(self.state, self.index) != api.LUA_TBOOLEAN) return null;
        return api.lua_toboolean(self.state, self.index) != 0;
    }

    /// Borrow one exact string-keyed field without allocating a Lua key or
    /// invoking metamethods. Close the field before advancing its parent.
    pub fn field(self: Value, name: []const u8) !Field {
        var entries = try self.table();
        while (entries.next()) |entry| {
            if (entry.key.string()) |key| {
                if (std.mem.eql(u8, key, name)) return .{ .entries = entries, .value = entry.value };
            }
        }
        return .{ .entries = entries, .value = null };
    }

    /// Validate exactly dense positive integer keys and borrow entries in
    /// numerical order. Close before advancing the parent scope.
    pub fn array(self: Value, max: usize) !Array {
        var entries = try self.table();
        defer entries.deinit();
        const len = api.lua_rawlen(self.state, self.index);
        if (len > max) return error.ArrayBounds;
        var seen: usize = 0;
        while (entries.next()) |entry| {
            const key = entry.key.integer() orelse return error.SparseArray;
            if (key < 1 or key > len) return error.SparseArray;
            seen += 1;
        }
        if (seen != len) return error.SparseArray;
        return .{ .value = self, .top = entries.top, .len = len };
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

/// Scoped named-field borrow; absent keys have a null value.
pub const Field = struct {
    entries: Table,
    value: ?Value,

    /// Restore the parent stack scope.
    pub fn deinit(self: *Field) void {
        self.entries.deinit();
        self.* = undefined;
    }
};

/// Scoped ordered array borrow after strict dense-key validation.
pub const Array = struct {
    value: Value,
    top: c_int,
    len: usize,
    cursor: usize = 0,

    /// Borrow the next element until advance or deinit.
    pub fn next(self: *Array) ?Value {
        api.lua_settop(self.value.state, self.top);
        if (self.cursor == self.len) return null;
        self.cursor += 1;
        const kind = api.lua_rawgeti(self.value.state, self.value.index, @intCast(self.cursor));
        std.debug.assert(kind != api.LUA_TNIL);
        return .{ .state = self.value.state, .index = self.top + 1 };
    }

    /// Restore the parent stack scope.
    pub fn deinit(self: *Array) void {
        api.lua_settop(self.value.state, self.top);
        self.* = undefined;
    }
};

test "fields and dense arrays preserve numerical order and nested stack borrows" {
    var vm: Lua = undefined;
    try vm.init(.{});
    defer vm.deinit();
    const root = try vm.run("return {items={[3]=33,[1]=11,[2]=22}, marker=true}");
    {
        var field = try root.field("items");
        defer field.deinit();
        var items = try field.value.?.array(3);
        defer items.deinit();
        for ([_]i64{ 11, 22, 33 }) |want| {
            try std.testing.expectEqual(@as(?i64, want), items.next().?.integer());
        }
        try std.testing.expect(items.next() == null);
    }
    {
        var field = try root.field("marker");
        defer field.deinit();
        try std.testing.expectEqual(@as(?bool, true), field.value.?.boolean());
    }
    {
        var field = try root.field("missing");
        defer field.deinit();
        try std.testing.expect(field.value == null);
    }
    for ([_][]const u8{ "return {[1]=1,[3]=3}", "return {1,x=2}", "return {[0]=1}" }) |source| {
        const value = try vm.run(source);
        try std.testing.expectError(error.SparseArray, value.array(8));
    }
    const oversized = try vm.run("return {1,2,3}");
    try std.testing.expectError(error.ArrayBounds, oversized.array(2));
}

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

test "restricted libraries support composition without exposing budget or host controls" {
    var vm: Lua = undefined;
    try vm.initWithLibraries(.{}, .{ .base = true, .string = true, .table = true, .math = true });
    defer vm.deinit();
    const result = try vm.run(
        \\assert(not debug and not io and not os and not package and not coroutine)
        \\assert(not pcall and not xpcall and not load and not loadfile and not dofile)
        \\assert(not setmetatable and not getmetatable and not collectgarbage and not print and not warn)
        \\return string.upper(table.concat({ "a", tostring(math.floor(2.5)) }))
    );
    try std.testing.expectEqualStrings("A2", result.string().?);
    try std.testing.expectError(error.InstructionLimit, vm.run("while true do end"));
}

test "nested stack borrows remain intact when retaining callbacks" {
    var vm: Lua = undefined;
    try vm.init(.{ .callbacks = 2 });
    defer vm.deinit();
    const value = try vm.run("return { [1] = { flag = true, callback = function(n) return n + 1 end }, [2] = 7 }");
    var callback: ?Callback = null;
    var seen_number = false;
    {
        var entries = try value.table();
        defer entries.deinit();
        while (entries.next()) |entry| {
            switch (entry.key.integer().?) {
                1 => {
                    var nested = try entry.value.table();
                    defer nested.deinit();
                    var flag = false;
                    while (nested.next()) |item| {
                        const key = item.key.string().?;
                        if (std.mem.eql(u8, key, "callback")) {
                            callback = try vm.retain(item.value);
                        } else if (std.mem.eql(u8, key, "flag")) {
                            flag = item.value.boolean().?;
                        } else return error.UnexpectedKey;
                    }
                    try std.testing.expect(flag);
                },
                2 => {
                    try std.testing.expectEqual(@as(?i64, 7), entry.value.integer());
                    seen_number = true;
                },
                else => return error.UnexpectedKey,
            }
        }
    }
    try std.testing.expect(seen_number);
    vm.discardResult();
    const reply = try vm.call(callback.?, 41, 10_000);
    try std.testing.expectEqual(@as(?i64, 42), reply.integer());
}

test "callbacks have private VM ownership, bounded slots, fresh budgets and persistent state" {
    var vm: Lua = undefined;
    try vm.init(.{ .callbacks = 2 });
    defer vm.deinit();
    const one = try vm.retain(try vm.run("local count = 0; return function(n) count = count + n; return count end"));
    const two = try vm.retain(try vm.run("return function(n) return n * 2 end"));
    try std.testing.expectError(error.CallbackLimit, vm.retain(try vm.run("return function() end")));
    try std.testing.expectError(error.ExpectedFunction, vm.retain(try vm.run("return 1")));
    for (1..1001) |n| {
        const result = try vm.call(one, 1, 1000);
        try std.testing.expectEqual(@as(?i64, @intCast(n)), result.integer());
    }
    try std.testing.expectEqual(@as(?i64, 8), (try vm.call(two, 4, 1000)).integer());
    try std.testing.expect(vm.liveBytes() <= vm.peakBytes());
    try std.testing.expect(vm.peakBytes() <= vm.limits.heap_bytes);
    var other: Lua = undefined;
    try other.init(.{ .callbacks = 1 });
    defer other.deinit();
    const other_callback = try other.retain(try other.run("return function(n) return n end"));
    try std.testing.expectEqual(@as(?i64, 4), (try other.call(other_callback, 4, 1000)).integer());
    try std.testing.expectError(error.InvalidCallback, other.call(one, 1, 1000));
    try std.testing.expectError(error.InvalidLimits, vm.call(one, 1, 0));
}

test "callback failures return normally and preserve unrelated retained functions" {
    var vm: Lua = undefined;
    try vm.initWithLibraries(.{ .callbacks = 4 }, .{ .base = true });
    defer vm.deinit();
    const infinite = try vm.retain(try vm.run("return function() while true do end end"));
    const oom = try vm.retain(try vm.run("return function() local s='x'; for i=1,21 do s=s..s end; return s end"));
    const rejected = try vm.retain(try vm.run("return function() error('callback refused') end"));
    const valid = try vm.retain(try vm.run("return function(n) return n end"));
    try std.testing.expectError(error.InstructionLimit, vm.call(infinite, 0, 1000));
    try std.testing.expectError(error.OutOfMemory, vm.call(oom, 0, 10_000));
    try std.testing.expectError(error.ScriptRejected, vm.call(rejected, 0, 1000));
    try std.testing.expect(std.mem.endsWith(u8, vm.lastDiagnostic(), "callback refused"));
    try std.testing.expectEqual(@as(?i64, 33), (try vm.call(valid, 33, 1000)).integer());
    try std.testing.expectEqual(@as(usize, 0), vm.lastDiagnostic().len);
    try std.testing.expectError(error.ScriptRejected, vm.run("return {"));
    try std.testing.expect(vm.lastDiagnostic().len != 0);
}

test "initialization failure and disabled callback path are bounded" {
    var vm: Lua = undefined;
    try std.testing.expectError(error.OutOfMemory, vm.init(.{ .heap_bytes = 1 }));
    try vm.init(.{});
    defer vm.deinit();
    const value = try vm.run("return function() end");
    try std.testing.expectError(error.CallbackLimit, vm.retain(value));
}

test "pass a borrowed Lua result to a private retained callback" {
    var vm: Lua = undefined;
    try vm.init(.{ .callbacks = 1 });
    defer vm.deinit();
    const fn_ref = try vm.retain(try vm.run("return function(value) return value.items[2] end"));
    const input = try vm.run("return { items = { 41, 42 } }");
    try std.testing.expect(input.integer() == null);
    try std.testing.expectEqual(@as(?i64, 42), (try vm.callWithResult(fn_ref, 1000)).integer());
    vm.discardResult();
    try std.testing.expectError(error.ExpectedResult, vm.callWithResult(fn_ref, 1000));
}

test "separate config chunk sees only its supplied environment" {
    var vm: Lua = undefined;
    try vm.init(.{});
    defer vm.deinit();
    const environment = try vm.run("private = 123; return { allowed = 42 }");
    try std.testing.expect(environment.integer() == null);
    const result = try vm.runWithEnvironment("written = 456; return private or allowed");
    try std.testing.expectEqual(@as(?i64, 42), result.integer());
    const leaked = try vm.run("return written == nil and private == 123");
    try std.testing.expectEqual(@as(?bool, true), leaked.boolean());
}

test "source provider returns a text-only chunk in the given environment under the caller budget" {
    const Fixture = struct {
        fn read(provider: *SourceProvider, name: []const u8) ?usize {
            const source = if (std.mem.eql(u8, name, "good")) "return value, os" else if (std.mem.eql(u8, name, "loop")) "while true do end" else if (std.mem.eql(u8, name, "bad")) "this is not Lua" else return null;
            @memcpy(provider.storage[0..source.len], source);
            return source.len;
        }
    };
    var storage: [64]u8 = undefined;
    var provider: SourceProvider = .{ .storage = &storage, .read = Fixture.read };
    var vm: Lua = undefined;
    try vm.initWithLibraries(.{ .callbacks = 2 }, .{ .base = true });
    defer vm.deinit();
    const setup = try vm.retain(try vm.run(
        "return function(compile, ctx) return function(n) " ++
            "local chunk, why = compile(ctx, n == 1 and 'good' or n == 2 and 'loop' or 'bad', { value = 42 }) " ++
            "if not chunk then return why end local value, host = chunk() assert(host == nil) return value end end",
    ));
    const use = try vm.retain(try vm.callWithSourceProvider(setup, &provider));
    try std.testing.expectEqual(42, (try vm.call(use, 1, 100_000)).integer().?);
    try std.testing.expectError(error.InstructionLimit, vm.call(use, 2, 100_000));
    try std.testing.expect((try vm.call(use, 3, 100_000)).string() != null);
}

test "private integer function returns exact values and refuses coercion" {
    const Fixture = struct {
        fn coordinates(args: [2]i64) ?[2]i64 {
            if (args[0] < 0 or args[1] < 0) return null;
            return .{ args[1], args[0] };
        }
    };
    var vm: Lua = undefined;
    try vm.init(.{ .callbacks = 2 });
    defer vm.deinit();
    const install = try vm.retain(try vm.run(
        "return function(project) return function() " ++
            "local b, a = project(4, 2) " ++
            "return b == 2 and a == 4 and project(1) == nil and project(-1, 2) == nil " ++
            "and project(1.0, 2) == nil and project('1', 2) == nil and project(1,2,3) == nil end end",
    ));
    const check = try vm.retain(try vm.callWithIntegerFunction(install, 2, 2, Fixture.coordinates));
    try std.testing.expectEqual(@as(?bool, true), (try vm.call(check, 0, 1000)).boolean());
    try std.testing.expectEqual(@as(?bool, true), (try vm.run("return project == nil")).boolean());
}

test "callback release returns capacity without reviving a stale handle" {
    var vm: Lua = undefined;
    try vm.init(.{ .callbacks = 1 });
    defer vm.deinit();
    const value = try vm.run("return function(n) return n + 1 end");
    const first = try vm.retain(value);
    try vm.release(first);
    for (0..1000) |_| {
        const next = try vm.retain(value);
        try std.testing.expectError(error.InvalidCallback, vm.release(first));
        try vm.release(next);
    }
    const last = try vm.retain(value);
    try std.testing.expectError(error.InvalidCallback, vm.call(first, 1, 1000));
    try std.testing.expectEqual(@as(?i64, 3), (try vm.call(last, 2, 1000)).integer());
}

test {
    // zig-audit: acknowledge discard
    // reason: Discover tests in the owned declaration decoder.
    _ = Decode;
}
