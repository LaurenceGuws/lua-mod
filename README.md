# lua-mod

A module-only Zig host for bounded Lua 5.5 evaluation. It owns the VM, heap and
instruction budgets, protected calls, and checked access to borrowed stack
values. Consumers own their schemas and capabilities.

Use Zig 0.17.0. By default (-Dlua-link=auto) use a compatible native
system Lua 5.5.1 through 5.5.x development package discovered by pkg-config,
otherwise compile the exact pinned Lua 5.5.1 source statically. Explicit
-Dlua-link=system requires the compatible system package; -Dlua-link=bundled
always uses the pinned source (also the cross-target default). Consumers can
forward the lua-link build option to the dependency. The bundled dependency
exposes the upstream lua.h license as the named lazy path lua-license.
Use zig-audit for the standalone audit. This package does not install an executable or Lua runtime.
Run zig build check test.

Consumers pin a revision and Zig content hash in build.zig.zon, then import
the dependency's lua module. Initialize the owner in stable storage, use
defer to release it, and consume returned values before the next run, call or deinit. Table iteration
borrows its current key and value; close nested iterators before advancing
the parent. Discard the result once its native plan has been copied; retained
callbacks survive. Scoped field access uses exact string keys without allocating;
array access validates dense positive integer keys and visits numerical order.
Copy strings that must survive a borrow.

For declarative data, copy a Lua result into the product's existing Zig schema:

```zig
const Profile = struct {
    name: []const u8,
    packages: []const []const u8 = &.{},
};
var vm: Lua = undefined;
try vm.init(.{});
defer vm.deinit();
var arena = std.heap.ArenaAllocator.init(allocator);
defer arena.deinit();
var diagnostic: Lua.Decode.Diagnostic = .{};
const profile = try (try vm.run(source)).decode(Profile, arena.allocator(), .{
    .diagnostic = &diagnostic,
});
```

The result owns its copied strings and arrays in the caller's arena, independent
of VM lifetime. Struct fields follow their Zig defaults; unknown keys, missing
required fields, sparse arrays, type coercions and out-of-range integers fail.
Use a fresh arena for the decode and discard it on failure. Native copy bytes,
item count and nesting are bounded separately from Lua execution; a first-failure
path is available in the optional diagnostic. The decoder accepts exact booleans,
integers, string enums, strings, slices, optional fields and ordinary structs.
Product-level semantic validation remains the consumer's responsibility.

By default no standard libraries or callback slots are admitted.
initWithLibraries optionally exposes restricted base, string, table and math.
Base omits protected calls, loaders, metatable access/mutation, collection
control and host output; debug, coroutine, IO, OS and package are not exposed.
This is a bounded trusted-script embedding, not an OS sandbox; instruction
counts are not a wall-clock limit on native library functions.

Opt in to a bounded number of persistent function handles with Limits.callbacks.
retain copies the function into a private VM-owned table without invalidating
the current iterator. call consumes one integer argument and a fresh
instruction budget no larger than the VM maximum; it invalidates the previous
result. Handles and script globals survive run/call and retire on deinit.
No live iterator may straddle run/call; handles are only valid in their
original initialized VM lifetime. The default zero-slot VM creates no
callback table. The instruction hook lives within Lua, and failures return
normally from Lua's protected call without unwinding a Zig callback.
liveBytes/peakBytes account only for Lua allocations; lastDiagnostic copies
up to 160 bytes of a string error independently of the Lua stack. Typed
instruction and memory errors are returned separately. Product schema
and all host I/O remain outside this module.
