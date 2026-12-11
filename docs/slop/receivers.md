# Method receivers larger than a word

Issue #57. On the targets this package supports, `@sizeOf(usize)` is 8, so a
`self: T` receiver with `@sizeOf(T) > 8` copies the value on every call.
`ReleaseFast` often inlines a small method and elides the copy; `Debug` and
`ReleaseSafe` keep it, and a library reader cannot tell which build they get.

The rule after the audit: a read-only method takes `*const Self`, a mutating
method takes `*Self`. Zig's method call syntax takes the address of a variable
receiver, so ordinary call sites did not change. A direct function call
(`Lease.writer(lease)`) or a call on a temporary needs `&`.

## Changed

| Type                    | Bytes | Methods                                | Change        |
| ----------------------- | ----: | -------------------------------------- | ------------- |
| `prefix_map.Map(V)`     |    64 | `count`, `get`, `getLongestPrefix`, `has`, `findChild` | `*const Self` |
| `dotenv.Parser`         |    88 | `atEol`, `lineEnd`, `contentEnd`       | `*const Self` |
| `dotenv.Doc`            |    24 | `get`                                  | `*const Self` |
| `dotenv.Multiline`      |    32 | `closes`                               | `*const Self` |
| local lookup in `expandDollar` | 24 | `get`                              | `*const Self` |
| `shell.Word`            |    24 | `format`                               | `*const Self` |
| `slot_ring.Mpsc.Lease`  |    24 | `writer`, `index`                      | `*const Self` |
| `slot_ring.Mpsc.Read`   |    32 | `release`                              | `*const Self` |

`Lease.commit` already took `*Lease`. The `Read` receiver is `void` under
`.drop_oldest`, so the change only exists for `.drop_new`.

## Kept by value

| Type                     | Bytes | Decision                                                                                                             |
| ------------------------ | ----: | -------------------------------------------------------------------------------------------------------------------- |
| `Uuid`                   |    16 | Two registers. The type is meant to be copied, and a pointer adds a load on the only two methods it has.             |
| `dotenv.Diagnostics`     |    24 | `message` runs once on a failure path. A pointer buys nothing and would reject a temporary.                          |
| `prefix_map.Map.deinit`  |    64 | Once per map. Runtime maps are usually bound `const` after `init`, and `*Self` would reject that for a 64-byte copy. |
| `time.Optional(T)`       |     8 | One word; the optional is stored in the sentinel, not a tag.                                                         |
| `time.Timestamp`         |     8 | One word.                                                                                                            |
| `time.Duration`          |     8 | One word.                                                                                                            |
| `time.WallFromAwake`     |     8 | One word.                                                                                                            |
| `net.Ip4`                |     4 | Fits a register.                                                                                                     |
| `net.Prefix4`            |     5 | Fits a register.                                                                                                     |
| `net.Ip4Endpoint`        |     6 | Fits a register.                                                                                                     |
| `utf8.State`             |     1 | One byte.                                                                                                            |
| `posix.OptionalFd`       |     4 | One word.                                                                                                            |
| `log.ScopedLogger`       |     8 | One pointer.                                                                                                         |
| `btree` `Context`        |   var | The caller supplies the type and the protocol; std's map shape passes it by value.                                   |
| `swiss` / `bounded_array_hash_map` contexts | 0 or 8 | Hash-map protocol types, zero-sized or one word.                                                   |

## Out of scope

- Test and bench fixtures: `slot_ring`'s `run(self: Self)` thread bodies,
  `dotenv.TestEnvironment`, `expand.Table`, and the example `Environment`
  types. They copy once per thread or per fixture.
- The `.writer()` methods on `stdio` and other wrappers whose receivers are
  pointers already.

## Measurements

`PrefixMapGet` and `PrefixMapLongest` were 19 ns and 18 ns before the change
and 19 ns and 18 ns after, on Neoverse-V3 in fast mode (`--benchtime=500ms
--count=3`). `SlotRingRoundTrip` stayed at 11 ns and `SlotRingDrainSteady` at
11 ns, and `LogFormatJsonWarm` was 65 ns on main and 66 ns on the branch
(`--benchtime=300ms --count=2`), inside the run-to-run noise.

LLVM already inlined the methods and elided the copies in fast mode. The
change is free there and removes real copies in Debug and ReleaseSafe; the
const-correct `*const Self` is the other half of the result.
