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
defer to release it, and consume returned values before the next run or
deinit. Table iteration borrows its current key and value.

The first cut evaluates text with no standard libraries exposed to the
script. Its instruction hook lives within Lua, and failures return from
Lua's protected call without unwinding a Zig callback. No product schema,
host I/O, or retained extension callbacks are exposed.
