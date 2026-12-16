# AGENTS.md

Working notes for AI coding agents in stdx.

## Environment

Zig 0.17. Direnv loads the dev shell from `.envrc`, which provides zig, zls,
`ziglint-0-17`, zigdoc, oxfmt, just, and the base tools (actionlint, zizmor,
pinact, fd, gh, ripgrep, treefmt), plus the site tools (zola, wrangler, and
`baskingspot-docs`, from the `docs` module). The shell is already in it, so
run commands directly. For another directory's dev shell, use
`direnv exec <dir> <command>`. The flake is the tool contract: nothing on PATH
outside the devshell.

`zig fmt` migrates `@intFromEnum` and `@enumFromInt` to `@backingInt` and
`@fromBackingInt`, so write the new forms directly. The `**` array-repeat
operator is gone. Lint runs with `ziglint-0-17`, which points ziglint at the
0.17 std, the minimum supported one.

The justfile is the command interface. Run recipes, not raw zig
commands:

```
just lint test
```

Takes multiple targets — `just lint test` does both. `just check` is
the gate (debug, safe, and fast); `just ci` adds lint and the
docs build. CI runs `just ci` on the default shell. The site build runs in the
deploy job on main (`just doc-deploy`, which runs `just doc` first); CI runs
Linux only, so the darwin arms of `time`, `random`, and `swiss` are not
executed in CI. When the change touches generic code, run the option
matrix too: `just test-safe test-fast`. Lazy analysis
hides code that only instantiates under a different element type or
build mode; u8-only tests never analyze the struct/slice element
paths.

## Layout and naming

No `x` suffixes inside the package — `stdx` is the only one that
needs it, and `const mem = @import("stdx").mem;` composes without
it.

- Modules mirror the std namespace they extend: `mem` ↔ `std.mem`,
  `fmt` ↔ `std.fmt`, `net` ↔ `std.Io.net`, `posix` ↔ `std.posix`,
  `heap` ↔ `std.heap`.
- Concepts std lacks get concept-named modules, lowercase:
  `bloom`, `swiss`, `hash`, `stdio`.
- Container families follow `std.array_hash_map`'s newer shape: the
  module name carries the concept (`bounded_array_hash_map`), and the
  constructors inside are bare — `Custom(Context, ...)` the underlying
  full form, `Auto(K, ...)` and `String(V, ...)` the friendly ones.
  `stdx.bounded_array_hash_map.Auto(u32, u32, 64)`.
- No type-dependent routing inside the friendly forms. std's
  `autoHash` rejects slices, so `[]const u8` keys get a separate
  `String` entry point — one context per constructor, the std
  `AutoHashMap`/`StringHashMap` split, never a conditional.
- Files: type-constructor functions lowercase
  (`buffer.zig`, `heap/slab_allocator.zig`), single concrete types
  PascalCase (`BoundedWriter.zig`, `Uuid.zig`), file-as-a-struct for
  stateful types. Subdirectory modules (`fmt/`, `heap/`) re-export
  their surface with prefixed names.
- Build-only fixtures and checkers live in `tools/`, not `src/`. They
  are not part of the package and no consumer imports them.

## Conventions

- Commit messages: one line, `area: summary`, like `time: rework in
  Io.Timestamp values`. No essays, no narrative, no "rides along" notes.
  A short body only when the why genuinely needs it.

- Tests attach to symbols (`test atoi { ... }`); a type with many
  aspects gets one merged topical test. Module roots use
  `std.testing.refAllDecls(@This())`, never itemized `_ =` lists.
- Tests assert behavior, not implementation details. Never derive
  expectations from the implementation's internal choices (chunk
  widths, private constants) — outputs must not depend on them.
- Module-level `//!` docs state the concept and why it exists. The
  target is `zig doc`, which renders symbol docs; a member inventory
  in the module doc is redundant.
- Every claim in a comment must be true on this toolchain. Read the std
  source before writing "std doesn't have X" — the `mem.cut*` family
  and `fmt.comptimePrint` were both cases where std had the answer.
- Before hand-rolling something std has, check the std function and,
  for hot paths, the disassembly. If std's version loses on codegen,
  keep the hand-roll and cite the evidence in a comment
  (`mem.lastIndexOfNonZero` is the precedent: four instructions vs
  std's scalarized ~85 on aarch64).
- Error sets are named, documented per member, and pass underlying
  parse errors through rather than collapsing them.
- Constructors are named, never a bare `.{}`: a collection or
  value type either carries a `pub const init: Self = .{ ... }` with
  the defaults spelled out (`empty`/`zero` when the default is empty
  or all-zero; `default` where `init` is already a function), or a
  `pub fn init(...)` when there are variables to set. The fields
  themselves stay required — no defaults — so a bare `.{}` or a
  partial literal does not compile. This is std's direction
  (`std.array_hash_map`'s `init`/`empty`, `std.PriorityQueue.empty`):
  the type system enforces the constructor, not convention.

  Comptime config is the one exception: a `Config`/`Options` struct
  that a caller passes to a type constructor or a comptime parameter
  keeps its field defaults, because the call site overrides one knob
  and leaves the rest (`slot_ring.Mpsc(.{ .slot_size = 4096 })`). A
  runtime options value follows the rule and takes `init`. A shared
  ast-grep rule, `public-struct-field-default`, enforces this through
  `baskingspot-lint`, which `just lint` runs; a sanctioned config
  struct carries `// ast-grep-ignore: public-struct-field-default --
  why` between its doc comment and its declaration. The rules ship in
  the baskingspot flake, and a rule of this repo's own would live in
  `.ast-grep/rules/`.

- Every operation that fails a bound in every build mode has an
  unchecked form. The checked form returns `error.NoSpaceLeft` or
  panics. The unchecked form asserts the same bound: it panics in
  debug and safe builds and compiles out in fast mode, where an
  overstep is undefined behavior. Name the capacity case `Assume*`
  (`appendAssumeCapacity`, `pushSliceAssumeCapacity`) and the other
  cases `*Unchecked` (`peekUnchecked`, `resizeUnchecked`). A method
  whose only check is an `assert` or a slice index is already the
  unchecked form. Checked is the default; the unchecked form takes
  the caller's proof and skips the branch in fast mode.
- Comptime options over runtime flags when they change code shape
  (`fmt.AtoiOptions`); each configuration compiles to its own loop.

## Documentation

The voice, the tagline, and the decisions behind the docs are in
`docs/VOICE.md`. Read it before you write or review a doc.

Two surfaces, one job each. `//!` and `///` docs state the contract:
what a symbol does, its invariants, its failure modes. The guide
(`docs/`, a Zola site) says which piece to pick and how pieces combine,
organized by task, not by module.

- The guide is one page: `docs/content/_index.md`. Each `#` is a chapter
  and each `##` a section; Zola builds the sidebar contents from them, and
  a heading's slug is its anchor, so renaming a heading breaks links to it.
  Split into pages only when one page stops being searchable with Cmd+F.
- Guide examples are complete files in `docs/examples/`, listed in
  `docs/examples/root.zig`, and run under `just test`. A page embeds one
  with `load_data(path="examples/x.zig", format="plain")` inside a `zig`
  fence. Never paste a code block into a page that the compiler has not
  seen. Name files `<module>_<topic>.zig`.
- Examples write bindings the way an adopter should: `const timex =
  stdx.time;`, `const fmtx = stdx.fmt;`. The `x` suffix only when std's
  namesake is usually in scope; `buffer`, `stdio`, `net` stay bare.
  Inside `src/` module bindings never take a suffix.
- Example imports: a file that uses one stdx module writes
  `const buffer = @import("stdx").buffer;`. Only a file that uses several
  writes `const stdx = @import("stdx");` first. Bind a module at the top
  and never spell it out inline (`priority_queue.Custom(...)`, not
  `stdx.priority_queue.Custom(...)`). Prefer decl literals and inferred
  types: `.broadcast`, `try .parse("10.1.2.3")`, `.loopback(0)`.
- Examples are generic programs. Never name a downstream project.
- Fence languages are strict (`error_on_missing_language`). The
  highlighter has no `zon` grammar: label `.zon` snippets `zig`.
- Guide prose follows the technical-writing rules: short active
  sentences, no contractions.

## Adding code

The bar: std genuinely lacks it, it is general purpose rather than
project vocabulary, and it tests standalone. Ports of external code go
into `THIRD_PARTY.md` with upstream and license before the first commit.

## Changelog

`CHANGELOG.md` is one file, Keep a Changelog format, newest first. Add a bullet
under `## [Unreleased]` in the same change that alters something a user can
notice: the public API, expected behavior, performance a benchmark row would
show, a supported backend, or the build requirements. Docs, CI, and internal
refactors do not need one unless they change how someone uses the package.

Write from the user's side: what changed, and what they must do about it. Name
the symbol, flag, or error. One line, under Added, Changed, Fixed, or Removed.

To release, run `release-prep.py VERSION` from `baskingspot/.github/scripts` in
this repo, review the diff, commit it signed, and push. Then dispatch
`release.yml` with the same version. The prep moves the Unreleased section into
a dated heading, sets `.version` in `build.zig.zon`, and points the install
command at the new tag. The workflow changes no files: it refuses a tag that
exists or a section that does not, then tags the pushed commit and opens the
release with that section as the body. Do not tag by hand.
