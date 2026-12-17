# lua-mod

A module-only Zig host for bounded Lua 5.5 evaluation. It owns the VM, heap and
instruction budgets, protected calls, and checked access to borrowed stack
values. Consumers own their schemas and capabilities.

Use Zig 0.17.0 and the native Lua 5.5 development package exposing lua5.5 to
pkg-config (5.5.1 or a compatible later 5.5 patch). Use zig-audit for the
standalone audit. This package does not install an executable or Lua runtime.
Run zig build check test.

Consumers pin a revision and Zig content hash in build.zig.zon, then import
the dependency's lua module. Initialize the owner in stable storage, use
defer to release it, and consume returned values before the next run or
deinit. Table iteration borrows its current key and value.

The first cut evaluates text with no standard libraries exposed to the
script. Its instruction hook lives within Lua, and failures return from
Lua's protected call without unwinding a Zig callback. No product schema,
host I/O, or retained extension callbacks are exposed.
