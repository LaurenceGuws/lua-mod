# lua-mod

Keep this package independent of its consumers. Lua owns interpretation;
this package owns the Zig embedding, budgets, protected execution and stack
borrows. Products own schemas, capabilities, and all host I/O.

Use Zig 0.17.0 as pinned in .zigversion. Run zig fmt, zig build check test,
and git diff --check. Keep tests with the source they qualify. Work in the
existing checkout and branch; no extra branches or worktrees without Captain's
authorization.
