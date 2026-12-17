# Decision log

## Initial extraction

Move the proven startup embedding from Howl Sessions without changing its
behavior. The first consumer remains Sessions. Link compatible native system
Lua in this cut; qualify alternative linkage or extension APIs only when a
second consumer needs them. Keep product policy in each consumer.

## Wayspot consumer: linkage selection

Keep the existing startup evaluator unchanged. Reuse Wayspot's exact Lua
5.5.1 source revision and source hash as a lazy bundled dependency. Auto
prefers compatible native stable system Lua; required system refuses if
unavailable. Explicit bundled and cross-target auto select pinned source.
Forward the option at the dependency boundary; expose bundled upstream
license for consumer installation. Both ReleaseSafe modes and the absence
of system pkg-config metadata were tested on Home, including a standalone
importing consumer. No persistent callback or schema policy in this cut.

## Persistent bounded evaluation

Keep default startup-only behavior and expose explicit restricted libraries,
bounded per-VM callback slots, one integer argument, and per-call instruction
budgets. Retain references in a private table via a protected Lua call. The
trusted budget installer and hook are prepared once, never expose debug, and
are reused for each script/callback. No foreign jump across an owned Zig
callback. Diagnostics are a fixed copied prefix; report Lua allocator live
and peak bytes separately from native process memory. No product types or
host callbacks. Retained references expire together with the VM. The API
preserves globals across runs, allowing trusted consumers to define helpers.
