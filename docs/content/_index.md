+++
title = "stdx"
+++

Extensions to the Zig 0.17 standard library: fixed-capacity containers, strict parsers, IPv4 types, and the primitives std lacks.

The same helpers kept showing up copy-pasted across projects: strict number parsing, IPv4 and CIDR handling, fixed-capacity buffers, a bounded writer, a slab allocator. stdx is where they live. Each module is tested on its own, and the package has no dependencies.

- [Modules](#modules): every export of `src/root.zig`, one row each, with the reason to reach for it.
- [Choosing a container](#choosing-a-container): which fixed-capacity type fits a need, and when to use std or `swiss` instead.
- [Fixed-capacity containers](#fixed-capacity-containers): lists, queues, maps, sets, and comptime lookup tables. The storage lives in the value, with no allocator and no `deinit`.
- [Probabilistic data structures](#probabilistic-data-structures): `bloom`, `cuckoo`, `count_min`, and `ultraloglog` answer membership, frequency, and distinct-count questions in fixed memory with bounded error.
- [Ordered maps](#ordered-maps): `btree` keeps the keys sorted for iteration and range scans, with cache-sized nodes and a stripped prefix at every node.
- [Strict parsing](#strict-parsing): `fmt.atoi` accepts one grammar for machine-written integers and rejects the rest. `fmt.parseBool` accepts Go's boolean spellings.
- [Configuration files](#configuration-files): `dotenv.parse` reads a `.env` file against the strict grammar or the `.ruby` dialect direnv accepts, returns borrowed slices, and reports the line that does not fit. `parseExpanded` adds direnv variable expansion through a caller-supplied lookup.
- [Shell text](#shell-text): `shell.quote` writes one value as one shell word for POSIX `sh`, bash and zsh, or fish, so an `export` line or a `sh -c` command reads back unchanged. `shell.expand` reads the `$name` references a shell would expand.
- [JSON with comments](#json-with-comments): `jsonc.parseFromSlice` reads a config file with `//` and `/* */` comments and trailing commas, and keeps every byte offset so `std.json` errors point at the right line and column in the source.
- [CSV](#csv): `csv.parse` and `csv.Reader` read RFC 4180 quoting with a configurable delimiter into caller-owned storage, and `csv.writeField` and `csv.writeRecord` write the same form back.
- [String dispatch](#string-dispatch): `enums.Open` and `enums.Closed` turn a byte-string list into an enum for a `switch`. `stringToEnum` matches an existing enum with fixed-length compares.
- [Prefix matching](#match-a-prefix): `prefix_map.Map` stores byte prefixes in a compressed radix tree and returns the longest match.
- [Initialize once](#initialize-once): `once.Cell` and `once.Lazy` set a value at most once. The `Sync` variants share it across threads, and `sync.Once` and `sync.Mutex` need no `Io`.
- [Sort](#sort): `sort.radix` is a stable integer radix sort, and `sort.nth`/`sort.select` find the k-th element without sorting the rest.
- [Cache the recent](#cache-the-recent): `lru.String` and `lru.Auto` keep a fixed number of recent entries and evict the tail.
- [Binary encoding](#binary-encoding): `wire.Writer` writes integers, enums, slices, and varints into caller-owned bytes, with the byte order fixed at comptime and a slot for a length or checksum written later; `wire.Reader` reads them back and can peek without consuming.
- [Base64](#base64): the RFC 4648 codec at comptime: the four codecs, exact lengths before the call, `encodeWriter` streaming through an `Io.Writer`, `decodeExact` for a fixed-size value, and a decode that is the validation. The kernels move a vector per instruction.
- [Base32](#base32): a Crockford codec for fixed-shape machine tokens, where the decode itself is the validation, and an unpadded RFC 4648 section 6 codec for any byte length. The RFC codec uses NEON on aarch64 and AVX2 on x86-64.
- [Bech32](#bech32): BIP173 checksummed key strings with no 90-character limit. `encodeWords` and `decodeWords` are the 5-bit data layer; `encode` and `decode` convert bytes.
- [UTF-8](#utf-8): `utf8.validUpTo` finds the first bad byte in one pass, and `utf8.State` carries the state across chunks, so a codepoint split between two reads is checked once.
- [IP addresses](#ip-addresses): `net.Ip4` and `net.Prefix4`, following Go's `net/netip`: classification, ordering, canonical prefixes, and overlap checks.
- [UUIDs](#uuids): `Uuid` generates version 4 and version 7 values, formats them, and parses the canonical text form.
- [Constant-time masks](#constant-time-masks): comparisons answer a mask instead of a bool, `ct.mask` and `ct.signMask` build one from a bit, `ct.select`, `ct.swap`, and `ct.selectBytes` move values without a conditional jump, and `ct.wipeNonZeroPrefix` erases a secret prefix without faulting untouched pages.
- [Timekeeping](#timekeeping): clock reads with no `Io` value, a per-tick cached clock, wall time for log lines, Go-style duration text, and a log rate limiter.
- [Timers](#timers): a caller-driven set of deadlines over `Io.Timestamp`, with callbacks, removal by handle, and period re-arm without drift.
- [Filesystem changes](#filesystem-changes): `fswatch.Watcher` reports paths and subtrees to check again on Linux and macOS.
- [Logging transport](#logging-transport): `slot_ring.Mpsc` moves log lines from worker threads to one consumer with non-blocking claims, and `log` layers structured JSON and logfmt logging, `Singleton`, a `std.log` hook, and a build-time synchronous mode for diagnostic builds over it.
- [Logfmt](#logfmt): `logfmt.parse` reads one line of `key=value` pairs into caller-owned entries and reports the byte that does not fit. `logfmt.write` writes entries back as one line.
- [Terminal color](#terminal-color): `term` writes ANSI-styled text through a `Palette` that carries one on/off flag. `resolve` and `Palette.detect` set the flag from the color choice, the terminal, and the `NO_COLOR`, `CLICOLOR_FORCE`, and `TERM` variables.
- [Small modules](#small-modules): single-pass JSON string encoding, a bounded writer, rapidhash, XXH3-128, and CRC-32C, the heap pools, fixed-size byte values, exact substring search, sentinel-packed optionals, secure random, and buffered stdio.

This guide explains how to choose modules and combine them. The [API reference](api/) documents every symbol.

# Getting started

## Install

Add stdx to your project:

```sh
zig fetch --save https://baskingspot.dev/stdx/v0.12.0.tar.gz
```

Add the module to your build in `build.zig`:

```zig
const stdx = b.dependency("stdx", .{ .target = target, .optimize = optimize });
exe.root_module.addImport("stdx", stdx.module("stdx"));
```

stdx builds with Zig 0.17.

## Import it

Import the root module once in each file. Then bind the modules that the file uses:

```zig
const stdx = @import("stdx");
const buffer = stdx.buffer;
const timex = stdx.time;
```

If the file uses only one module, import it directly:

```zig
const timex = @import("stdx").time;
```

## Name the bindings

Name a binding after its module. If the file already has a std module with the same name, add an `x` suffix.

| Binding  | Why                                   |
| -------- | ------------------------------------- |
| `timex`  | `std.time` is in scope in most files. |
| `fmtx`   | `std.fmt` is in scope in most files.  |
| `buffer` | std has no `buffer` module.           |
| `stdio`  | std has no `stdio` module.            |

The suffix keeps both modules readable at the call site. `timex.now(.awake)` is stdx. `time.ns_per_ms` is std.

This rule is for code that uses stdx. Inside stdx, a module binding never has a suffix.

## Choose std or stdx

stdx does not replace std. Use std when std has what you need. Use stdx for the cases where std is too liberal, needs an `Io` value that the code does not have, or has no equivalent, such as a Bloom filter.

Strict parsing is an example. Use `fmt.atoi` for input with a machine grammar, such as an HTTP `Content-Length` header or a line from `/proc`. It rejects bases, underscores, and trailing characters. Use `std.fmt.parseInt` for input that people write, such as command-line flags and config values. There, `1_000_000` is easier to read.

## Read the examples

Every example in this guide is a complete file in `docs/examples/`. The test step compiles and runs each one, so the code in this guide builds. Run them all:

```sh
just test
```

The [API reference](api/) has the contract for each symbol. This guide has the recipes.

# Modules

A module that extends a std namespace takes its name: `mem`, `fmt`, `net`, `posix`, `heap`, `hash`. A concept std lacks gets its own: `bloom`, `once`, `swiss`, `set`. A container family follows `std.array_hash_map`. The module names the concept, and the constructors inside are `Custom`, `Auto`, and `String`.

| Module                                                       | Use it for                                                                                                                                                                          |
| ------------------------------------------------------------ | ----------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| [`base32`](api/#stdx.base32)                                 | Crockford base32 for fixed-shape machine tokens, plus unpadded RFC 4648 section 6 base32 for any byte length.                                                                       |
| [`utf8`](api/#stdx.utf8)                                     | UTF-8 validation that carries its state: the first bad byte in one pass, and a `State` for input read in pieces.                                                                    |
| [`base64`](api/#stdx.base64)                                 | RFC 4648 base64: four codecs, `encode`, `encodeWriter`, and `decode`, `decodeExact` for a fixed-size value, and vector kernels on aarch64 and x86-64.                               |
| [`bech32`](api/#stdx.bech32)                                 | BIP173 checksummed key strings: `encodeWords` and `decodeWords` over the 5-bit data part, `encode` and `decode` over bytes, and no 90-character limit.                              |
| [`bit_set`](api/#stdx.bit_set)                               | Fixed-capacity bitsets. `Scratch` resets without clearing the dirty backing words.                                                                                                  |
| [`bloom`](api/#stdx.bloom)                                   | Bloom filters with a fixed capacity.                                                                                                                                                |
| [`bounded_array_hash_map`](api/#stdx.bounded_array_hash_map) | An insertion-ordered hash map with a fixed capacity and no allocator.                                                                                                               |
| [`btree`](api/#stdx.btree)                                   | An ordered map that grows: sorted iteration, and lookups by key.                                                                                                                    |
| [`BoundedWriter`](api/#stdx.BoundedWriter)                   | An `Io.Writer` over an allocated buffer with a hard byte limit. It fails at the limit instead of growing.                                                                           |
| [`buffer`](api/#stdx.buffer)                                 | Fixed-capacity buffers. `Array` owns its storage. `Slice` and `Queue` borrow it, and `Queue` consumes from the front.                                                               |
| [`count_min`](api/#stdx.count_min)                           | Fixed-capacity Count-Min Sketches for approximate frequency counts, with conservative updates, merging, and halving.                                                                |
| [`csv`](api/#stdx.csv)                                       | RFC 4180 quoting with a configurable delimiter: `parse` and `Reader` fill caller-owned arrays with no allocator, and `writeField` and `writeRecord` write the same form back.       |
| [`ct`](api/#stdx.ct)                                         | Constant-time masks over integers, arrays, and slices: masked compares, select and swap, a value barrier, and a masked table read.                                                  |
| [`cuckoo`](api/#stdx.cuckoo)                                 | Fixed-capacity Cuckoo filters: approximate membership with removal and SIMD bucket probes.                                                                                          |
| [`dotenv`](api/#stdx.dotenv)                                 | A `.env` parser for the strict grammar and the `.ruby` grammar direnv accepts: borrowed slices, expansion as a caller-supplied layer, and the line number when a line does not fit. |
| [`enums`](api/#stdx.enums)                                   | Switch on a byte string: generate an open or closed enum from a list, or look up an existing enum.                                                                                  |
| [`fmt`](api/#stdx.fmt)                                       | Strict parsing for integers and booleans (`atoi`, `parseBool`), and comptime hex decoding.                                                                                          |
| [`fswatch`](api/#stdx.fswatch)                               | Recursive directory watches with a pollable descriptor on Linux and macOS.                                                                                                          |
| [`hash`](api/#stdx.hash)                                     | `RapidHash`: rapidhash V3, plus std-style hash-map contexts. `XxHash3_128`: seeded one-shot XXH3-128 matching libxxhash. `crc32c`: CRC-32C, one-shot or continued.                  |
| [`heap`](api/#stdx.heap)                                     | `SlabAllocator`, `SizeClassPool`, and the single-threaded `Bump` arena.                                                                                                             |
| [`intern`](api/#stdx.intern)                                 | A string pool with stable `u32` ids. Names are copied into chunks, so an intern allocates only when a chunk fills.                                                                  |
| [`json`](api/#stdx.json)                                     | Single-pass JSON string encoding with 16-byte SIMD ASCII scans, `\uFFFD` replacement for invalid UTF-8, output-byte caps, and a streaming `StringWriter`.                           |
| [`jsonc`](api/#stdx.jsonc)                                   | JSON with `//` and `/* */` comments and trailing commas. The scrub keeps every byte offset for `std.json` diagnostics.                                                              |
| [`log`](api/#stdx.log)                                       | Structured JSON and logfmt logging over `slot_ring.Mpsc` or a sync diagnostic mode: `Logger`, `Singleton`, a `std.log` hook, cached timestamps, and capped fields. Linux only.      |
| [`logfmt`](api/#stdx.logfmt)                                 | A strict logfmt parser and writer: `parse` reads one line of `key=value` pairs into borrowed entries, and `write` writes entries back as one line. No allocator.                    |
| [`lru`](api/#stdx.lru)                                       | A fixed-capacity LRU cache with no allocator and no eviction callback.                                                                                                              |
| [`mem`](api/#stdx.mem)                                       | Fixed-size byte values, memory scans, and a word-boundary search that takes the byte class from the caller.                                                                         |
| [`memchr`](api/#stdx.memchr)                                 | Exact first or last offset for one, two, or three bytes, with vector scans and a scalar fallback.                                                                                   |
| [`memmem`](api/#stdx.memmem)                                 | Exact byte-string search with a linear worst-case: `find`, `rfind`, and a reusable allocation-free `Finder` that borrows the needle.                                                |
| [`multi_array`](api/#stdx.multi_array)                       | Struct-of-arrays types with the storage inside the value.                                                                                                                           |
| [`net`](api/#stdx.net)                                       | IPv4 addresses and CIDR prefixes, after Go's `net/netip`: parse, classify, order, step, and test containment. `Ip4Endpoint` holds octets and port; `HostPort` splits config text.   |
| [`once`](api/#stdx.once)                                     | Set-once values and lazy initialization, single-threaded and thread-safe.                                                                                                           |
| [`pages`](api/#stdx.pages)                                   | Release whole kernel pages back to the OS. API reference only. Linux only.                                                                                                          |
| [`posix`](api/#stdx.posix)                                   | Socket options and addresses on raw fds, `fillRandom`, and clock reads. See [Work with a raw socket fd](#work-with-a-raw-socket-fd).                                                |
| [`prefix_map`](api/#stdx.prefix_map)                         | A compressed radix tree for exact and longest-prefix lookups.                                                                                                                       |
| [`priority_queue`](api/#stdx.priority_queue)                 | A priority queue with a fixed capacity.                                                                                                                                             |
| [`random`](api/#stdx.random)                                 | Secure random bytes without an `Io` value.                                                                                                                                          |
| [`sentinel`](api/#stdx.sentinel)                             | An optional `T` whose absent value is a sentinel stored in `T` itself, keeping `T`'s size and alignment.                                                                            |
| [`set`](api/#stdx.set)                                       | A set with set algebra: bounded, or growing through an allocator.                                                                                                                   |
| [`shell`](api/#stdx.shell)                                   | Shell text in both directions: `quote` writes one word for POSIX `sh`, bash and zsh, or fish, and `expand` substitutes `$name` and `${name}` through a caller-supplied lookup.      |
| [`slot`](api/#stdx.slot)                                     | A fixed-capacity pool over caller-owned entries, with intrusive links and acquisition-order iteration.                                                                              |
| [`slot_ring`](api/#stdx.slot_ring)                           | A bounded MPSC ring for log lines: producers never block, and one consumer drains. Linux only.                                                                                      |
| [`sort`](api/#stdx.sort)                                     | A stable integer radix sort, and selection of the k-th element.                                                                                                                     |
| [`static_map`](api/#stdx.static_map)                         | Lookup tables that the compiler builds from a literal.                                                                                                                              |
| [`stdio`](api/#stdx.stdio)                                   | Buffered stderr and stdout streams that never return an error.                                                                                                                      |
| [`swiss`](api/#stdx.swiss)                                   | Resizable Swiss-table hash maps.                                                                                                                                                    |
| [`sync`](api/#stdx.sync)                                     | A futex `Mutex` and `Once` that need no `Io`, for C-ABI libraries and threads outside `Io.Threaded`.                                                                                |
| [`term`](api/#stdx.term)                                     | ANSI SGR styling and the color decision: a `Palette` with one flag, `Style` escapes, and `resolve` over the choice, the terminal, and three environment variables.                  |
| [`time`](api/#stdx.time)                                     | Compact time values, clock reads without an `Io` value, a cached clock, RFC 3339 formatting, and a log rate limiter.                                                                |
| [`timers`](api/#stdx.timers)                                 | A caller-driven set of timers over `Io.Timestamp`: arm and stop entries by handle, fire callbacks, and repeat on a period.                                                          |
| [`ultraloglog`](api/#stdx.ultraloglog)                       | UltraLogLog sketches for approximate distinct counts, with Optimal FGRA estimation, lossless merging, and downsizing.                                                               |
| [`Uuid`](api/#stdx.Uuid)                                     | UUID v4 and v7. Generate, parse, and format.                                                                                                                                        |
| [`wire`](api/#stdx.wire)                                     | A forward-only writer over caller-owned bytes, with the byte order fixed at comptime. Integers, enums, packed structs, slices, backpatch slots, and LEB128 varints.                 |

# Choosing a container

Most stdx containers have a fixed capacity. The capacity is part of the type, the storage is inside the value, and no allocator is involved. Two containers grow at runtime and use an allocator: `swiss` and `set.Growing`. `slot.Pool` takes its entries as a slice, so its capacity is runtime while its storage stays the caller's.

Find the need in the table. Then read the section for that type in [Fixed-capacity containers](#fixed-capacity-containers).

| You need                                              | Use                                        | Notes                                                                                                              |
| ----------------------------------------------------- | ------------------------------------------ | ------------------------------------------------------------------------------------------------------------------ |
| A list with a known maximum length                    | `buffer.Array`                             | Storage inside the value.                                                                                          |
| The same list over memory you already own             | `buffer.Slice`                             | Same methods. The capacity is the slice length.                                                                    |
| A buffer that a transport refills and a parser drains | `buffer.Queue`                             | Borrows storage. `rebase` compacts the consumed front.                                                             |
| One array per struct field                            | `multi_array.Buffer`                       | Runtime length. `multi_array.Array` has a fixed length.                                                            |
| The smallest item first                               | `priority_queue.Custom`                    | A binary heap. You supply the comparison.                                                                          |
| A map that keeps insertion order                      | `bounded_array_hash_map.Auto` or `.String` | Fixed capacity.                                                                                                    |
| The N most recent entries, evicting the rest          | `lru.Auto` or `.String`                    | Fixed capacity. A hit moves to the front.                                                                          |
| A set                                                 | `set.Auto` or `.String`                    | A map with no values, plus set algebra.                                                                            |
| A set of a size you learn at runtime                  | `set.Growing.Auto` or `.String`            | Uses an allocator. Order is not insertion order.                                                                   |
| A set of indices in a reused workspace                | `bit_set.Scratch`                          | Reset clears only a validity map.                                                                                  |
| A constant lookup table                               | `static_map.Auto` or `.String`             | Built at compile time from a literal. Not the same as `std.StaticStringMap`: see below.                            |
| A cheap "have I seen this" test                       | `bloom.Auto` or `.String`                  | Can report a key that was never added. See [Probabilistic data structures](#probabilistic-data-structures).        |
| A cheap membership test with removal                  | `cuckoo.Auto` or `.String`                 | Can return `error.FilterFull` near full load. See [Probabilistic data structures](#probabilistic-data-structures). |
| Approximate frequency counts in fixed memory          | `count_min.Auto` or `.String`              | Never undercounts. Supports `addConservative`, `merge`, and `halve`.                                               |
| Approximate distinct counts in fixed memory           | `ultraloglog.Auto` or `.String`            | Byte-aligned registers, `merge`, and lossless `downsize`.                                                          |
| A map that grows                                      | `swiss.Auto` or `.String`                  | Uses an allocator. Order is not insertion order.                                                                   |
| Keys kept in sorted order                             | `btree.Auto` or `.String`                  | Uses an allocator. Iteration is in key order, not insertion order.                                                 |

## Pick a fixed capacity when

- The maximum is a real limit that your program already enforces, such as a configured connection count.
- The value must copy freely, such as a configuration struct.
- The code must not allocate, such as a signal handler or an event loop that runs after startup.

## Pick std or swiss when

- The size depends on input that you do not control. A fixed capacity turns a large input into `error.NoSpaceLeft`. `set.Growing` and `swiss` take the size at runtime instead.
- The container is large and rarely full. A copy moves the whole capacity, used or not.
- You need `std.ArrayList` features that the fixed types lack.

## Check std first

- `std.StaticStringMap` also builds a lookup table at compile time, but only for string keys. [Build a table at compile time](#build-a-table-at-compile-time) lists how `static_map` differs. Use `static_map` when the keys are not strings, or when you want a compile error for a duplicate key.
- `std.EnumMap` covers dense enum keys.
- `std.PriorityQueue`, `std.ArrayList`, and `std.AutoArrayHashMap` allocate. The stdx types of the same shape do not.

# Fixed-capacity containers

A fixed-capacity container never allocates and never grows. `buffer.Array` stores its elements inside the value, so the capacity is a comptime parameter: `buffer.Array(u8, 16)` and `buffer.Array(u8, 32)` are different types. `buffer.Slice` and `buffer.Queue` borrow storage that the caller owns, so a copy of either copies the reference, not the storage.

Two rules hold for every type on this page except `swiss` and `set.Growing`, which the last section covers:

- No method takes an allocator, and no value needs a `deinit`.
- Nothing grows. An operation that does not fit returns `error.NoSpaceLeft`, and a cursor operation that oversteps the storage panics.

## Build a list

`buffer.Array` is the base type. `append` and `appendSlice` return `error.NoSpaceLeft` when the item does not fit.

```zig
{{ load_data(path="examples/containers_buffer_array.zig", format="plain") | trim_end }}
```

Each fallible method has an `AssumeCapacity` form. Use it only after the code has checked the size. In debug and safe builds, a wrong assumption is a safety-checked panic.

## Keep it in a struct

A fixed-capacity list is a good field in a configuration struct. The struct copies by value, and nothing needs to be freed.

```zig
{{ load_data(path="examples/containers_config_field.zig", format="plain") | trim_end }}
```

Choose the capacity close to the real maximum. A copy moves every byte of the storage, so a large capacity makes every copy, return, and pass by value expensive. A very large value can also overflow the stack. Put such a value in a global or in a struct that you allocate.

Use one constant for the limit. The command-line check and the type then agree about the maximum.

## Borrow storage

`buffer.Slice` has the methods of `buffer.Array`, but it appends into memory that the caller owns. Use it when the memory already exists, such as a stack array or a region of a larger buffer.

```zig
{{ load_data(path="examples/containers_buffer_slice.zig", format="plain") | trim_end }}
```

The slice stores a pointer. Keep the storage alive for as long as the `Slice` is in use.

## Refill and drain

`buffer.Queue` borrows storage like `Slice`, but it also reads from the front. Use it when a transport delivers arbitrary chunks and a parser needs complete messages.

```zig
{{ load_data(path="examples/containers_buffer_queue.zig", format="plain") | trim_end }}
```

`buffered` returns the unconsumed elements. `take` returns a prefix and drops it, and `toss` drops a prefix without returning it. `unusedCapacitySlice` returns the free tail, and `advance` commits the count written there. `rebase` moves the unconsumed elements to the front and invalidates every slice into the backing that an earlier call returned. Call it when the tail is too small for the next read, not after every read. The method names follow `std.Io.Reader` and `std.Io.Writer`.

## Order by priority

`priority_queue.Custom` is the binary heap of `std.PriorityQueue` with a fixed capacity. The comparison function returns `.lt` when the first argument must pop first.

```zig
{{ load_data(path="examples/containers_priority_queue.zig", format="plain") | trim_end }}
```

A queue made with `.empty` has an undefined context. If the comparison reads the context, make the queue with `initContext`.

## Store key and value pairs

`bounded_array_hash_map` is the data structure of `std.AutoArrayHashMapUnmanaged` with a fixed capacity. Entries keep their insertion order. Use `Auto` for keys that `std.hash.autoHash` accepts and `String` for `[]const u8` keys.

`orderedRemoveMany` takes an iterator whose `next` method returns `?K`. It ignores absent and repeated keys. The iterator can read the original key slice but must not query or modify the map.

```zig
{{ load_data(path="examples/containers_bounded_map.zig", format="plain") | trim_end }}
```

When the map is full, `put` fails for a new key. It still updates an existing key.

## Store a set

`set` is a map with no values and the usual set operations. The operations work in place and do not allocate. `add` returns `true` for a new key and `false` for a key that is already present. It returns `error.NoSpaceLeft` when a new key does not fit, and `unite` does the same when the union does not fit.

```zig
{{ load_data(path="examples/containers_set.zig", format="plain") | trim_end }}
```

A set whose key count is known only at runtime is `set.Growing`, the same vocabulary and algebra over an allocator. [Grow when you must](#grow-when-you-must) covers it.

## Reuse a bitset

`bit_set.Scratch(capacity)` is a fixed-capacity set of indices for a workspace that runs many requests. It has no by-value constructor: declare it `undefined` and call `clear` once, because returning or copying the value would copy the whole backing. The same call starts each later generation. A data word is zeroed the first time `set` touches it, so a reset costs the words a request touched, not the whole capacity.

```zig
{{ load_data(path="examples/containers_bit_set_scratch.zig", format="plain") | trim_end }}
```

`unset` clears a bit. A word that was never touched reads as unset, so `unset` on it is a no-op.

## Build a table at compile time

`static_map` builds a lookup table from a literal during compilation. The table is a constant. It has no startup cost, and a duplicate key is a compile error.

```zig
{{ load_data(path="examples/containers_static_map.zig", format="plain") | trim_end }}
```

`std.StaticStringMap` also builds a table at compile time, for string keys. `static_map` differs in these ways:

- Key types: std takes `[]const u8` only. `static_map.Auto` takes key types that `std.hash.autoHash` accepts, such as `u8`, `u32`, and enums with an explicit `u8` tag. A key with bits narrower than a byte, such as a `u2`, a `bool`, or an enum with three tags, is a compile error, because std hashes those bits differently at comptime than at runtime. Use `static_map.Custom` with your own hash for such keys. `static_map.Custom` takes your own hash and equality context, and `static_map.String` is the string-keyed form.
- Lookup: std finds a key by its length, then compares it against each key of that length. `static_map` hashes the key and probes a table.
- Duplicates: std accepts a duplicate key, and which of its values `get` returns is unspecified. `static_map` rejects a duplicate key at compile time.
- Order: std orders `keys()` and `values()` by key length. `static_map` keeps the order of your literal.
- What only std has: `getLongestPrefix`, which finds the longest key that starts a string, and `init`, which builds the map at runtime with an allocator. `static_map` has neither.

For string keys, use std unless you want one of those properties from `static_map`. For a dense enum key, `std.EnumMap` fits. For any other key type, std has no table of this kind.

## Store columns

`multi_array` keeps one array for each field of a struct. A loop over one field reads one contiguous array. `Buffer` has a runtime length. `Array` has a fixed length.

```zig
{{ load_data(path="examples/containers_multi_array.zig", format="plain") | trim_end }}
```

## Grow when you must

`swiss` is a resizable hash map. Every call that can allocate takes the allocator, and the value does not store it. The map keeps the key slices that you give it, so the keys must outlive the map.

An insertion can move entries even when the map has spare capacity. If you replace keys at a steady size, the map clears tombstones without another allocation.

```zig
{{ load_data(path="examples/containers_swiss_map.zig", format="plain") | trim_end }}
```

`set.Growing` is the bounded set without the capacity, for a key count that is known only at runtime. `add` and `unite` take the allocator, and `deinit` releases the table. The algebra is the same one the bounded form uses, so the two answer alike on the same keys. An empty set holds no storage. The first `add` allocates, and a later add allocates only when the table is full. Iteration order follows the hash, not the insertion order.

```zig
{{ load_data(path="examples/containers_set_growing.zig", format="plain") | trim_end }}
```

# Probabilistic data structures

Probabilistic data structures trade exactness for fixed memory and constant-time operations. None of them store the keys that you insert. Every type in this chapter lives in a flat value with no allocator and no `deinit`.

Use an exact container (`set`, `bounded_array_hash_map`, or `swiss`) when the key set fits in memory, or when a wrong answer breaks correctness. Do not use a probabilistic filter for access control, billing, or deduplication that cannot tolerate a miss or a false positive. Use these types for pre-checks, telemetry, cache admission, rate tracking, and shard-level analytics where bounded error is acceptable and memory must stay fixed.

| Question                        | Module        | Error direction                       | Mutability and merge                                                 |
| ------------------------------- | ------------- | ------------------------------------- | -------------------------------------------------------------------- |
| Was this key added              | `bloom`       | False positives only                  | Add only. Infallible `add`.                                          |
| Is this key in the active set   | `cuckoo`      | False positives only                  | `add` and `remove`. `add` returns `error.FilterFull` near full load. |
| How often did this key appear   | `count_min`   | Overcounts only                       | `add`, `addConservative`, `merge`, and `halve`.                      |
| How many distinct keys appeared | `ultraloglog` | Relative error (~`0.782 / sqrt(2^p)`) | `add`, `merge`, and lossless `downsize`.                             |

## Test membership cheaply

Reach for `bloom` or `cuckoo` when an exact lookup is expensive, such as a disk read or a network call. A `false` result proves that the key is absent, so the caller skips the slow path. A `true` result means the caller checks the authoritative store.

Pick `bloom` when keys are never removed and `add` must never fail. `bloom` computes its bit count and probe count at compile time from `item_count` and `target_rate`. Its false-positive rate stays at `actual_rate` up to `expected_items` distinct keys, and degrades smoothly past that load.

```zig
{{ load_data(path="examples/containers_bloom.zig", format="plain") | trim_end }}
```

Pick `cuckoo` when keys leave the set, or when you want faster probes at a low false-positive rate. A Cuckoo filter stores four fingerprints per bucket and probes two candidate buckets with SIMD compares. For false-positive rates below 3%, it uses less memory than a Bloom filter and touches two cache lines instead of many scattered bits.

`cuckoo` has two strict rules. First, `add` returns `error.FilterFull` when relocation hits `max_kicks`, typically above 90% load. On failure, `add` rolls back every relocation so no live key is lost. Second, call `remove` only for keys that you previously added. If you remove an absent key, `cuckoo` can delete a colliding fingerprint and hide a live key.

```zig
{{ load_data(path="examples/containers_cuckoo.zig", format="plain") | trim_end }}
```

## Count frequencies in bounded memory

Use `count_min` when a stream has too many distinct keys to keep a counter per key, such as per-route request counts, hot-key detection, or cache admission next to `lru`. Every cell holds an unsigned `Counter` in a `[depth][width]Counter` grid, and additions saturate instead of wrapping around.

Size a sketch either by error bounds (`Config.fromError`) or by an explicit memory budget (`depth`, `width`, and `Counter`). Larger `width` shrinks the additive error `epsilon = e / width`. Larger `depth` shrinks the failure probability `delta = exp(-depth)`.

Use `addConservative` for most non-negative streams. Standard `add` increments all `depth` cells for a key, while `addConservative` raises each cell only up to `estimate(key) + amount`. Conservative updates cut overestimation on skewed traffic and preserve the upper-bound guarantee across `merge`.

Use `merge` to combine per-thread or per-shard sketches into one total. Use `halve` on a fixed schedule or when `count()` reaches a threshold to decay older counts for sliding-window tracking or TinyLFU cache admission. Pair `halve` with a narrow `Counter` such as `u8` or `u16` to keep the table inside L1 cache.

```zig
{{ load_data(path="examples/containers_count_min.zig", format="plain") | trim_end }}
```

## Count distinct keys in bounded memory

Use `ultraloglog` to estimate cardinality (unique users, unique IPs, distinct query hashes) when keeping an exact set is too large. UltraLogLog stores `2^precision` byte registers and uses about 28% less memory than HyperLogLog for the same relative standard error. One estimator (Optimal FGRA) covers counts from zero up to `2^64`.

Pick `precision` from the memory and error budget:

| `precision` | Size   | Relative standard error |
| ----------- | ------ | ----------------------- |
| `10`        | 1 KiB  | ~2.4%                   |
| `12`        | 4 KiB  | ~1.2%                   |
| `14`        | 16 KiB | ~0.61%                  |
| `16`        | 64 KiB | ~0.31%                  |

Each worker or shard can maintain its own sketch. `merge` combines those sketches into the exact register state that one sketch produces. Call `downsize` to reduce a sketch to a lower precision without extra error when you merge against a smaller sketch or archive history. Call `asBytes` and `fromBytes` to serialize registers over the wire. `fromBytes` rejects any byte that is unreachable at that precision.

```zig
{{ load_data(path="examples/containers_ultraloglog.zig", format="plain") | trim_end }}
```

## Bring your own hash

`cuckoo.Filter`, `count_min.Sketch`, and `ultraloglog.Sketch` are the hash-level primitives beneath `Custom`, `Auto`, and `String`. They take uniform 64-bit hashes directly and perform no hashing of their own.

Use the primitives directly when you already hold a 64-bit hash, such as a `hash.RapidHash` digest. One digest can feed several sketches so you do not hash the key twice. The primitives also cover key types that `std.hash.autoHash` rejects. Never pass sequential integers or weak hashes to `addHash`: all three structures require uniform bits across all 64 bits.

```zig
{{ load_data(path="examples/probabilistic_shared_hash.zig", format="plain") | trim_end }}
```

# Ordered maps

Zig has no ordered map that owns its nodes. `std.Treap` orders keys, but it
takes a node from the caller for each element and chases pointers down the
tree. `btree` is the ordered map: it grows, it takes the allocator per call,
and it iterates in key order.

A lookup reads a few cache lines, not one per key compared. A node holds a
couple of dozen keys, and the search compares one short window of every key
with a single vector compare. The window starts where the keys a node routes already share
their first bytes, so a common prefix costs nothing. Keys that are slices stay on the heap, and a comparison reads their bytes
only when two windows tie.

## Keep keys in order

Iteration is in key order. A repeated key replaces its value and keeps its
place in the order. `iteratorFrom` starts the walk at any key, so a range is
one iterator with a stop condition.

```zig
{{ load_data(path="examples/btree_ordered_map.zig", format="plain") | trim_end }}
```

## Hold a pointer safely

The map grows and owns its entries, so a value pointer or an iterator does
not survive every call: an insertion or removal in the same leaf shifts
entries, and a split or a merge frees the node. `lockPointers` brackets the
use of such a pointer. While a borrow is outstanding, every call that could
move or free an entry fails an assertion in debug and safe builds, and does
nothing in fast mode.

```zig
map.lockPointers();
defer map.unlockPointers();
const value = map.getPtr(key).?;
// An insertion or removal from here would invalidate `value`. While the
// lock is held, the map asserts instead of running it.
```

## Use it from one thread

The map is not thread safe. Use it from one thread at a time, and do not read
it from two threads at once either. The pointer guard that catches invalidated
pointers is a plain counter, and an insertion or removal moves or frees nodes.

The original also ships a concurrent map. It puts a version lock on every node,
reads inner nodes optimistically, and recycles freed nodes through a free list.
This one does not; that is a separate design.

## Pick a key type

`btree.Auto` takes integer keys, ordered numerically. `btree.String` takes
`[]const u8` keys, ordered by bytes. `btree.Custom` takes any key type with a
context that declares `compare`, and it uses inline keys when that context
also declares `inlineKey`.

`btree.String` borrows the key bytes until removal. A value update keeps the original key. If insertion fails, the map retains no reference to the new key.

An ordered map is the wrong choice when the order is not needed. `swiss` and
the fixed-capacity maps find a key without comparing keys at all, and they are
much faster for that. Reach for `btree` when the program reads keys in order,
looks for the nearest key on either side, or must iterate a table in a stable
sorted order.

The design is Xiangpeng Hao's, from
[bbtree: fastest ordered map](https://bbtree.xiangpeng.systems/post/). The Rust
implementation is at [XiangpengHao/bbtree](https://github.com/XiangpengHao/bbtree).
This module reimplements the ideas in Zig; none of that code is here.

# Strict parsing

The std parsers accept more than one grammar. That is correct for input that people write. For input that a program writes, it hides errors. `fmt.atoi` accepts one grammar and rejects the rest.

Use it at a machine boundary, such as an HTTP header or a line from `/proc`. Use `std.fmt.parseInt` for values that people type, such as command-line flags.

## Parse an integer

`fmt.atoi` accepts an optional sign (for signed types) and decimal digits. The whole string must be the number. It rejects base prefixes, underscores, spaces, and an empty string.

```zig
{{ load_data(path="examples/parsing_atoi.zig", format="plain") | trim_end }}
```

An empty or malformed string returns `error.InvalidCharacter`. A number too large for the type returns `error.Overflow`.

## Choose the grammar

`fmt.atoiWith` takes comptime options. Each set of options compiles to its own loop, so the choice has no runtime cost.

```zig
{{ load_data(path="examples/parsing_leading_zeros.zig", format="plain") | trim_end }}
```

`.overflow = .unchecked` skips the overflow check. The caller promises that the value fits. A value that does not fit is a safety-checked panic in debug and safe builds, and undefined behavior in fast mode. `fmt.atoiUnchecked` is the shorthand.

Three more knobs pick the sign and zero grammar. `.leading_zeros = .reject` refuses a `0` with digits after it. `.plus_sign = .reject` refuses a leading `+`, which only a signed type would otherwise accept. `.negative_zero = .reject` refuses `-0`, and any longer run of zeros behind a minus sign. The defaults allow all three, matching `std.fmt.parseInt`.

## Parse a boolean

`fmt.parseBool` accepts the spellings of Go's `strconv.ParseBool`: `1`, `t`, `T`, `TRUE`, `true`, `True`, and the same set for false. Anything else returns null.

```zig
{{ load_data(path="examples/parsing_bool.zig", format="plain") | trim_end }}
```

# Configuration files

A `.env` file is text that a deploy step writes and a program reads. The format has no specification, and the loaders disagree about whitespace, comments, and quotes. `dotenv` implements two grammars, written out at the top of the module, so a file either parses or reports the line that does not fit. The parse allocates nothing.

## Parse a dotenv file

`dotenv.parse` takes the source bytes, an array of entries, a scratch buffer for decoded and multiline values, and `ParseOptions`. It returns a `Doc` value. On failure it returns one of `Error`. The default `dialect` is `.strict`.

Set the `diagnostics` field in `ParseOptions` to a `Diagnostics` value to receive the position of a failure. A successful parse does not touch that value, and a caller that wants no position passes `.{}`.

A key, an unquoted value, and a quoted value without escapes are slices of the source. Only a decoded or multiline value is copied, into the scratch buffer. The strict dialect needs at most `source.len` bytes of scratch. The ruby dialect can need twice that, because it joins a multiline value before it decodes it.

The entry array bounds the file. A file with more assignments reports `error.EntriesFull`, and a caller that does not know the count allocates the array from an arena and retries.

The strict dialect does not expand a variable. `$VAR` stays four bytes, because the environment belongs to the caller.

```zig
{{ load_data(path="examples/dotenv_load.zig", format="plain") | trim_end }}
```

## Read a direnv file

Set `dialect` to `.ruby` to read the grammar direnv accepts. It adds dotted keys, `:` separators, and the rule that `#` ends an unquoted value. A quoted value runs to the last closing quote that leaves a valid trailer, so a quote in a trailing comment belongs to the value.

`parse` keeps `$VAR` as text. `dotenv.expand` is the second layer. It takes the document and a caller-supplied environment lookup, and it writes the expanded values into a second buffer. The scan under it is `shell.expand`: `next` finds one `$VAR`, `${VAR}`, `$$`, or `$-` reference, and `write` substitutes every reference in a string through a lookup. `dotenv` adds the precedence rule on top, so a name already in the entries beats the environment. A strict document returns `error.WrongDialect`, so a strict grammar value cannot be expanded by mistake. An expanded value can be longer than the source, so size that buffer for the values the lookup returns. `parseExpanded` runs both layers in one call.

A single-quoted value stays literal. An empty environment value takes the `:-fallback` when one is present, as direnv does.

```zig
{{ load_data(path="examples/dotenv_direnv.zig", format="plain") | trim_end }}
```

## Report the bad line

`Diagnostics` carries the byte offset, the 1-based line, the 1-based column in bytes, and the problem. The offset points into the original bytes, so a CRLF file and a byte order mark do not shift it. `lineText` returns the bytes of that line without the terminator, for a message or a log line.

```zig
{{ load_data(path="examples/dotenv_diagnostic.zig", format="plain") | trim_end }}
```

# Shell text

A program that emits shell text writes code from bytes it did not choose. An `export` line for `eval`, a command for `sh -c`, and a hook in an rc file end at the same question: is this one word? `shell.quote` answers it for one value, and `shell.expand` reads the references a shell would expand without executing anything.

## Quote a word

`shell.quote(dialect, w, bytes)` writes `bytes` as one word to an `*Io.Writer`. It allocates nothing, and a short value takes a few writer calls. The output is the bytes the shell reads back as the same word.

`Dialect` picks the spelling:

- `.posix` writes single quotes for `sh`, dash, ash, ksh, bash, and zsh. A byte outside the bare set stays inside the quote, and a single quote is written as `'\''`.
- `.bash` writes `$'...'` for bash and zsh, byte for byte like direnv. Control bytes, DEL, and bytes above ASCII become `\xNN`, so the output is one line of ASCII.
- `.fish` writes fish's single-quoted form, byte for byte like direnv. Fish has no `$'...'`, so a control byte, DEL, or a byte above ASCII ends the quote and becomes `\Xnn` between two empty quotes.

The dialects do not differ only in decoration:

- The bare sets differ. `.bash` leaves lowercase letters out, so `/nix/store` takes the wrapper. `.fish` quotes every value.
- A value with a newline is one line in `.bash` and two or more lines in `.posix`.
- A control byte in `.posix` is the byte itself. The shell stores it, but a terminal that shows the generated text can act on it.

Pick the dialect by the syntax the shell accepts. A zsh shell accepts `.bash`. A dash shell needs `.posix`.

`shell.word(dialect, bytes)` is the same word for a `{f}` format string, so a line with two values stays one `print`:

```zig
try w.print("export FOO={f};", .{shell.word(.bash, value)});
```

```zig
{{ load_data(path="examples/shell_quote.zig", format="plain") | trim_end }}
```

A shell word cannot carry a NUL byte. `.bash` and `.fish` have a spelling for it, but the shell drops the byte or truncates the value at it. A caller that quotes a value containing NUL does not get the value back.

## Expand a reference

`shell.expand` is the reference syntax on its own: the scan behind `$name`, `${name}`, `$$`, and `$-`, with no shell and no file format around it. `next` returns one reference, its name and the bytes it spans, and allocates nothing. `write` runs that scan over a string and substitutes each name through a lookup, so the caller decides what a name means. A name the lookup does not know stays as written.

`dotenv.expand` passes its entries and the environment as that lookup, so a name in the file takes precedence over the environment. If no `}` follows a `${`, `write` drops those two bytes and continues the scan. `${}` writes nothing. A `$` that cannot start a reference stays a `$`.

```zig
{{ load_data(path="examples/expand_scan.zig", format="plain") | trim_end }}
```

## Fish stores PATH as a list

Fish holds `PATH` as a list, not a colon-separated string. When the generated code sets `PATH` in fish, each component is one word:

```sh
set -x -g PATH '/a b' '/c';
```

The split is the caller's. What to split, and whether a variable is a list at all, is policy about the environment, not about quoting. Split the value on `:` and quote each component with `.fish`. A single quoted colon-separated value sets a one-element list, which is not the same environment.

# JSON with comments

JSONC is JSON with `//` and `/* */` comments and a trailing comma before `}` or `]`. `jsonc` does not parse JSON. It blanks the comments and the trailing commas in a copy of the source, then gives the copy to `std.json`. Every JSON rule and every JSON error stays with `std.json`.

The copy has the same length as the source. Every byte keeps its offset, so a `std.json` diagnostic names the same line and column in the original file.

## Read a config file

`jsonc.parseFromSlice` scrubs the source and parses the copy. It returns a value that owns the parsed data and the scrubbed bytes. Call `deinit` when the value is no longer needed.

```zig
{{ load_data(path="examples/jsonc_config.zig", format="plain") | trim_end }}
```

Both extensions are on by default. Set `comments` or `trailing_commas` to false in `Options` to reject that extension. With both false, the scrub still blanks a UTF-8 BOM and changes nothing else.

## Keep byte offsets

`jsonc.scrub` returns an owned copy of the source. `jsonc.scrubInPlace` does the same work in a buffer that the caller owns, so a file read into mutable memory needs no second allocation.

A `std.json` position is available only through `std.json.Diagnostics`. Build a `std.json.Scanner` over the scrub output and call `enableDiagnostics`. Parse with `std.json.parseFromTokenSource`. The reported line, column, and byte offset refer to the original source.

```zig
{{ load_data(path="examples/jsonc_diagnostics.zig", format="plain") | trim_end }}
```

`error.UnterminatedBlockComment` is the only syntax failure that the scrubber reports. Pass a `jsonc.Diagnostics` to `scrubWithDiagnostics` or `scrubInPlaceWithDiagnostics` to get the position of the opening `/*`.

## Know the limits

The scrub handles comments, trailing commas, and a UTF-8 BOM at offset 0. Every other byte reaches `std.json` unchanged.

JSON5 features need a real parser and stay out: single quotes, unquoted keys, hexadecimal numbers, `NaN`, `Infinity`, and a leading or trailing decimal point. A document with one of them returns an error from `std.json`.

# CSV

CSV is RFC 4180 quoting with a delimiter you choose. `csv` reads a source into caller-owned arrays and writes the same form back. The core allocates nothing. It does not enforce a column count or treat the first record as a header, because that policy belongs to the caller.

## Parse a CSV file

`csv.parse` takes the source bytes, a flat field array, a record array, a scratch buffer, and `Options`. It returns a `Doc` value and fills both arrays in file order. Records end at CRLF or LF outside quotes. One source can mix both forms. An empty line is a record with one empty bare field.

A bare field runs to the next delimiter, CR, LF, or the end of the source. A field that starts with `"` is quoted. Inside quotes, `""` decodes to one `"`, and a delimiter, CR, or LF is data. Spaces and tabs are part of a field and are never trimmed. After a closing quote, the next byte must be the delimiter, a line ending, or the end of the source. Any other byte returns `error.TrailingCharacters`.

Set `Options.delimiter` to split on another byte, such as `;` or a tab. A delimiter of `"`, CR, or LF returns `error.InvalidDelimiter`. Set `Options.diagnostics` to a `Diagnostics` value to receive the byte offset, the 1-based line, the 1-based column, and the problem of a failure. A successful parse leaves that value untouched. `lineText` returns one line without its terminator.

`error.UnexpectedQuote` marks a quote inside a bare field. `error.UnterminatedQuote` marks a quoted field with no closing quote. `error.InvalidLineEnding` marks a CR outside quotes with no LF after it.

A bare field, and a quoted field with no doubled quote, is a slice of the source. A field with a doubled quote is decoded into the scratch buffer. `source.len` bytes of scratch suffice for `parse`, because decoding only shrinks a field. A full array returns `error.FieldsFull` or `error.RecordsFull` at the start of the field or record that does not fit. A full scratch returns `error.ScratchFull` at the opening quote of the field that needs it.

```zig
{{ load_data(path="examples/csv_parse.zig", format="plain") | trim_end }}
```

## Write a CSV file

`csv.writeField` writes one field to an `*Io.Writer`. `csv.writeRecord` writes a record: each field through `writeField`, the delimiter between fields, and the line ending at the end. A field is quoted when it is empty or contains the delimiter, a double quote, CR, or LF. Inside the quotes, a double quote becomes `""`. Every other byte is written as it is.

`Options.line_ending` picks CRLF, the default, or LF. The writer validates the delimiter before it writes a byte, so `error.InvalidDelimiter` leaves the writer unchanged. A record with zero fields writes only the line ending, because the grammar has no zero-field record.

```zig
{{ load_data(path="examples/csv_roundtrip.zig", format="plain") | trim_end }}
```

## Stream records

`csv.Reader` is the scanner under `parse`. `init` takes a field buffer, a scratch buffer, and `Options`. `next` returns the next record as a slice of that buffer, or null at the end of the source. Field slices stay valid until the next call to `next`, which rewinds the scratch buffer. The delimiter rules and the errors are the same as `parse`.

```zig
{{ load_data(path="examples/csv_stream.zig", format="plain") | trim_end }}
```

# String dispatch

`enums.Open` turns a list of byte strings into a non-exhaustive enum. Switch on the tags, and put the miss in `else`:

```zig
{{ load_data(path="examples/enums_classify.zig", format="plain") | trim_end }}
```

`enums.Closed` takes the name of a fallback tag and generates an exhaustive enum. The compiler then checks that every tag has an arm. Use `Open` when `else` is the simplest way to handle the miss, and `Closed` when the fallback deserves a name in the switch.

The compiler switches on the byte length first. A value whose length no tag has costs one test. Each arm compares only the tags of that length, with a fixed-length compare at compile time. The compare is byte-exact. The input does not have to be text.

A tag is any non-empty byte string without a null byte. Write a tag that is not an identifier as `.@"content-type"`. For keys that cannot be tag names, use `static_map.String` or `std.StaticStringMap`.

`enums.stringToEnum(E, value)` matches the field names of an existing enum, like `std.meta.stringToEnum`. It compares each candidate with fixed-length loads.

# Match a prefix

`prefix_map.Map(V)` is a compressed radix tree over byte strings. `get` is an exact lookup. `getLongestPrefix` returns the value of the longest stored key that is a prefix of the input.

```zig
{{ load_data(path="examples/prefix_map_routes.zig", format="plain") | trim_end }}
```

The keys are copied into the tree, so the input slices do not need to outlive `init`. `initComptime` puts the tree in the binary. `init` builds the same four slices with an allocator, and `deinit` releases them. A duplicate key is a compile error at comptime and `error.DuplicateKey` at runtime.

The tree stores each shared prefix once and branches on the next byte, so a lookup walks one node per branch, not one node per byte. Children sit in a sorted range. A node with more than eight children uses a binary search.

Use it for route tables, layered configuration, or a set of byte prefixes. For exact keys at scale, use `static_map.String`. A hash is faster when you do not need prefix semantics. `std.StaticStringMap.getLongestPrefix` probes the map once per prefix length. This tree walks one node per branch, so the gap grows with the key count.

# Initialize once

`once.Cell(T)` holds a value that is set at most once. `get` returns null until the value exists. `getOrInit` initializes it on the first call. `once.Lazy(T, init)` fixes the initializer at compile time, so `get` is the cell call.

```zig
{{ load_data(path="examples/once_lazy.zig", format="plain") | trim_end }}
```

`Cell` and `Lazy` are single-threaded. `SyncCell` and `SyncLazy` share the value across threads. The fast path is one acquire load. The first initialization takes an `Io.Mutex`, and threads that arrive together wait for the winner. `SyncCell.get` never blocks. `getOrInit` does.

`set` returns `error.AlreadySet` when a value exists. `take` moves the value out of an unsync cell. A failed `getOrTryInit` leaves the cell empty, so a later call can try again. Do not copy a cell after use.

`sync.Once` (also `once.Once`) is the same once guard without an `Io`. `call` and `callCtx` run a void initializer once and block other callers until it finishes, and `isDone` reports whether the initializer has completed. `sync.Mutex` is the matching non-reentrant three-state lock, and `tryLock` takes it without blocking. Both wait on Linux `futex` and macOS ulock, with a spin fallback elsewhere. Both accept `.{}` as a zero-initialized value, and a zero-filled C static is the same state. Use them in C-ABI code and threads that have no `Io`. Use `once.SyncCell` and `once.SyncLazy` when an `Io` is available and the caller wants cancelable waits.

# Sort

`std.mem.sort` is the stable WikiSort/block sort, and `std.mem.sortUnstable` is pdqsort. `sort` adds the cases those do not cover.

`sort.radix` is a stable LSD radix sort for signed and unsigned integers. It skips digits that all items share. The caller supplies a scratch slice at least as long as the items, and it must not overlap them. Use it for large, unordered integer arrays. For small or nearly sorted arrays, try `std.mem.sortUnstable`.

```zig
{{ load_data(path="examples/sort_radix.zig", format="plain") | trim_end }}
```

`sort.nth` partitions a slice so the value at `n` is the n-th smallest, in expected O(n). `sort.select` returns that value. Both take a comparison context, like `std.mem.sort`, and a depth limit falls back to `std.mem.sortUnstable` on the active range.

`radix` is ascending only. For a descending integer order, sort ascending and reverse, or use a comparison sort. `radix` is stable; `nth` and `select` are not.

# Cache the recent

`lru.String(V, capacity)` and `lru.Auto(K, V, capacity)` keep up to `capacity` entries. A new key at capacity evicts the least-recently-used entry.

```zig
{{ load_data(path="examples/lru_cache.zig", format="plain") | trim_end }}
```

The index is a `bounded_array_hash_map` from key to a node slot. The nodes form a doubly linked list with integer links, so a hit relinks and no entry data moves. `get` moves a hit to the front. `peek` leaves the order alone. `put` returns the displaced entry: the old value for an existing key, or the evicted entry for a new one. `popLru` and `popMru` return whole entries.

The value pointers from `get` and `peek` keep their address for the cache's lifetime. After an entry is removed, a later `put` can reuse its node, so an old pointer then refers to the new value.

There is no eviction callback. The caller cleans up a value that owns resources. `clear` drops the values. Drain with the iterator first when they need cleanup. Keys are borrowed, and the cache stores the key handle twice, once in the index and once in the node. Capacity is fixed at comptime and must be at least one.

# Binary encoding

A binary format fixes the width and byte order of each field. `wire.Writer` writes both into storage that the caller owns. The writer moves forward only, and it never allocates.

## Write a message

`wire.Writer(.big)` writes big-endian integers, enums, and byte slices. It writes integers of any byte width, including `u24`, `u48`, and `u128`. Signed values are two's complement, and an enum is written as its backing integer. `buffered` returns the bytes written so far. To write a range out of band, take `unusedCapacitySlice`, write into it, and call `advance` with the count.

`reserve` returns a slot that the caller fills later. Use it for a length or checksum that is not known until the body is written. The example reserves a 24-bit body length, writes the body, and fills the slot with `std.mem.writeInt`.

```zig
{{ load_data(path="examples/wire_backpatch.zig", format="plain") | trim_end }}
```

## Choose the byte order

The byte order is a comptime parameter, so `wire.Writer(.big)` and `wire.Writer(.little)` are different types. Each fixed-width store compiles to its own order, and the choice costs nothing at runtime. The example's second test writes a little-endian field.

Byte slices and reserved slots are order-agnostic. A protocol with a mixed byte order writes the exceptional field with `std.mem.writeInt` directly.

## Handle a full buffer

Every fallible method has two forms. The checked form returns `error.NoSpaceLeft`. The `AssumeCapacity` form asserts the bound: it panics in debug and safe builds, and fast mode removes the check. Use the checked form when the size depends on input. Use the unchecked form when a prior check or a fixed maximum proves the fit.

A field the caller decides against comes back off the output with `undo`. The bytes stay in the backing, so the next write overwrites them.

## Write a run of values

`appendSlice` copies bytes verbatim, which is wrong for an array of values wider than a byte on a host whose order differs. `appendSliceEndian` writes one element at a time through `append`, so the run has the same bytes as a loop. `readSliceEndian` is the inverse, and it fills a buffer the caller owns because the values only exist once the order is applied.

A packed struct writes as its backing integer in one store, since it has a defined bit layout and no padding. The fields fill that integer from its low bit, so on a big-endian writer the first declared field lands in the last byte. That is the backing integer's order, not a protocol bit order.

## Write a varint

A field whose width is part of the value is a LEB128 varint. `appendLeb128` takes the sign from the type, so an unsigned type writes ULEB128 and a signed type writes SLEB128. The length follows from the value, so there is no width argument and no slot.

`readLeb128` is the inverse. An encoding that does not fit the type is `error.Overflow`, and bytes that end before the terminator are `error.UnexpectedEof`. A failed read leaves the cursor where it was.

## Look before you read

`peek`, `peekSlice`, and `peekUntil` return what `read`, `readSlice`, and `readUntil` would return, and leave the cursor alone. A decoder uses them to route on a tag, or to check a delimiter before it commits to the field.

```zig
{{ load_data(path="examples/wire_varint.zig", format="plain") | trim_end }}
```

## Know the limits

The writer writes fixed-width integers, enums, packed structs, byte slices, slots, and LEB128 varints. It does not write bits outside a packed struct, and it does not take a different byte order per field. A protocol that needs those writes the field with `std.mem` or its own codec.

# Base64

`base64` encodes and decodes RFC 4648. std has a codec for the same format. This one keeps the same four codecs and moves a vector per instruction where std moves a byte: on aarch64 the 3-in/4-out byte interleave is an addressing mode, and the alphabet is one table permute per 16 characters.

The kernel follows the build target. A build for aarch64 uses NEON. A build for x86-64 uses AVX2 when the target CPU has it, and AVX-512 VBMI when the target has that. In an LLVM build, `-Dcpu=x86_64_v3` or a native target gets AVX2, and a native target on a CPU with `avx512vbmi` gets AVX-512 VBMI. A build for the x86-64 baseline falls back to `std.base64`. An x86-64 Debug build takes Zig's self-hosted backend by default, which cannot assemble a vector register operand, so that build falls back to `std.base64` too. Set `use_llvm = true` on the build step to keep the kernels in a Debug build. There is no CPUID probe and no indirect call, so the binary carries one kernel and the target decides which.

The codec is a comptime value: `standard`, `standard_no_pad`, `url_safe`, and `url_safe_no_pad`. Each one carries its alphabet and its pad character into the type, so a lookup table the kernel indexes is a constant in the binary. Call `encode`, `decode`, or `decodeExact` through the constant, or build a codec of your own with `Codec(alphabet, pad_char)`.

`encode` and `decode` write into storage the caller owns and return the slice they wrote. `encode` needs `encodedLen(n)` bytes. `decode` needs `decodedLen(source)` bytes and writes its own length back, because padding changes it. `encodeWriter` writes the encoded characters through an `Io.Writer` in fixed-size chunks, so a large payload needs no destination buffer for the whole output.

A decode that returns bytes has validated them. A byte outside the alphabet is `error.InvalidCharacter`. A length that cannot be base64, a pad character in the wrong place, and a nonzero unused low bit in a partial group are all `error.InvalidPadding`. A destination that is too small is `error.NoSpaceLeft`.

`decodeExact(N, source)` decodes canonical base64 that must encode exactly `N` bytes and returns a `[N]u8` by value. A source length other than `encodedLen(N)` returns `error.InvalidLength`, including the `N - 1` and `N + 1` byte inputs that share a padded encoded length with `N`. Malformed input returns `error.InvalidCharacter` or `error.InvalidPadding`, like `decode`.

The codec does not skip whitespace or decode a stream. A format that wraps its base64 across lines unwraps it first.

```zig
{{ load_data(path="examples/base64_codec.zig", format="plain") | trim_end }}
```

# Base32

`base32` is a Crockford base32 codec for fixed-shape machine tokens. std has base64 and no base32. A token carries a binary key whose length is a positive multiple of 5 bytes. The token is exactly `8 * N / 5` lowercase symbols for `N` bytes, so it has no padding and a fixed length.

Both directions take the byte count as a comptime parameter. `base32.encode(10, &key)` returns a `[16]u8`, and `base32.decode(10, &token)` returns a `[10]u8`. `base32.SymbolCount(N)` names the token type for a field declaration. It rejects a count that is not a positive multiple of 5 at compile time.

The wire form is lowercase only. `encode` emits the lowercase Crockford alphabet, which excludes `i`, `l`, `o`, and `u`. `decode` rejects every byte outside that alphabet: uppercase letters fail, and the excluded letters fail in lowercase too. There is no case folding and no `O`/`I`/`L` alias table, so two spellings never decode to one key.

`decode` returns `error.InvalidSymbol` on the first bad byte. A token that decodes is valid by construction, so the decode itself is the validation. The caller runs no separate symbol check, and the fixed shape means the decode needs no length check either.

```zig
{{ load_data(path="examples/base32_token.zig", format="plain") | trim_end }}
```

`base32.rfc4648` is the unpadded RFC 4648 section 6 codec for any byte length. The alphabet is uppercase `A`-`Z` and `2`-`7`. Padding is absent: `=` is not a symbol, and the final partial group uses the minimum number of symbols. `encode` and `decode` write into caller-owned buffers and allocate nothing. `encodedLen(source_len)`, `decodedLen(source)`, and `decodedUpperBound(source_len)` give the buffer sizes.

A decode rejects a symbol outside the alphabet with `error.InvalidSymbol`. It rejects a length of 1, 3, or 6 modulo 8 with `error.InvalidLength`. It rejects nonzero unused bits in the final symbol with `error.InvalidPadding`. A destination buffer that is too small returns `error.NoSpaceLeft` before the call writes anything. Check digits and display groups belong to the caller.

The codec uses NEON kernels on aarch64 and AVX2 kernels on x86-64 builds that target AVX2.

```zig
{{ load_data(path="examples/base32_rfc4648.zig", format="plain") | trim_end }}
```

# Bech32

`bech32` implements BIP173 without the 90-character limit. The data part is a run of 5-bit values, and the six-character BCH checksum covers the HRP and those values. Typed keys use it: an age recipient starts with `age1`, an age identity with `AGE-SECRET-KEY-1`, and a typo fails the checksum before any crypto reads the key.

The 5-bit data part is the primitive. `encodeWords` takes one value in 0..31 per byte, and `decodeWords` returns the values as written. `decodeWords` checks the checksum and does not apply the byte padding rule, so use `decode` for a byte payload. The HRP names the key type, and the last `1` in the string separates it from the data.

`encode` and `decode` are the byte form. They convert between bytes and 5-bit groups with the BIP173 padding rule: the final group is at most four bits and its padding bits are zero. `error.InvalidPadding` marks nonzero padding bits or more than four padding bits. The byte form is what an age key uses.

Every function writes into buffers the caller owns and allocates nothing. The output follows the case of the HRP: a lowercase HRP writes lowercase, and an uppercase HRP writes uppercase, which is how an age identity stays uppercase. The checksum always covers the lowercase form. A decoder accepts an all-lowercase or an all-uppercase string and returns `error.MixedCase` for a mix. `error.InvalidHrp` marks an empty HRP or a byte outside the printable US-ASCII range 33..126. `error.MissingSeparator` marks a string with no `1`. `error.InvalidCharacter` marks a data character outside the alphabet. `error.InvalidLength` marks a data part shorter than the six checksum characters. `error.InvalidChecksum` marks a checksum that does not match. A value above 31 passed to `encodeWords` is `error.InvalidValue`, and a destination that is too small is `error.NoSpaceLeft`.

There is no length cap on the HRP or the data part. `encodedLen(hrp_len, data_len)` and `encodedWordsLen(hrp_len, word_len)` give the output size. `decodedUpperBound(source_len)` gives a buffer size that holds any decoded byte payload of that string length.

```zig
{{ load_data(path="examples/bech32_key.zig", format="plain") | trim_end }}
```

# UTF-8

`utf8` validates UTF-8 and reports where a sequence fails. The validator is a shift-DFA over one 1 KiB table. It needs no SIMD and no runtime dispatch, so every target gets the same code.

`std.unicode.utf8ValidateSlice` answers one question about a whole buffer, and it answers with a `bool`. This module answers with a position, and it can stop in the middle of a buffer and continue in the next one.

## Validate a buffer

`utf8.validate` returns a `bool`. `utf8.validUpTo` returns the length of the longest valid prefix. A trailing partial codepoint does not count, so the result is the offset of the first byte of the first ill-formed sequence, and a valid buffer returns its own length.

```zig
{{ load_data(path="examples/utf8_validate.zig", format="plain") | trim_end }}
```

The benchmark rows in `src/utf8_bench.zig` put `validUpTo` ahead of `std.unicode.utf8ValidateSlice` on both shapes: about 1.8 times the rate over ASCII and 2.5 times its rate over text with no ASCII in it, on a Neoverse-V3.

## Carry the state across chunks

`utf8.State` holds the position in a UTF-8 sequence between calls. `feed` returns the number of bytes it consumed. A result below the length of the chunk means a byte does not extend a well-formed sequence, and the state stays failed. `complete` reports whether everything fed so far ends on a character boundary.

The state survives a chunk that ends inside a codepoint. A message read in pieces is checked as it arrives. No buffer holds the half of a codepoint, and no byte is checked twice.

```zig
{{ load_data(path="examples/utf8_stream.zig", format="plain") | trim_end }}
```

## Validate without transcoding

This module validates and nothing else. It does not decode a codepoint, convert an encoding, or write a replacement character. For transcoding between UTF-8, UTF-16, UTF-32, and Latin-1, use `baskingspot/utf`.

# IP addresses

`net.Ip4` and `net.Prefix4` follow Go's `net/netip`, with Zig names. They have the same semantics for classification, ordering, and prefix masking. They are plain values with no allocation.

`Ip4` is four bytes with no port. std's `Ip4Address` carries a port, which a configuration field or an allow list does not need. `Ip4` converts to and from the std types.

## Parse an address

`Ip4.parse` accepts dotted-quad text and nothing else. Each error names the problem.

For a literal in code, use `Ip4.parseComptime`. It parses at compile time, and a typo is a compile error that quotes the string. `Prefix4` has the same function. `Ip4.init` takes the four bytes directly, and `Prefix4.init` takes an address and a length.

```zig
{{ load_data(path="examples/net_parse.zig", format="plain") | trim_end }}
```

## Classify an address

`Ip4` has the `netip` predicates: `isLoopback`, `isPrivate`, `isMulticast`, `isLinkLocalUnicast`, `isLinkLocalMulticast`, `isBroadcast`, `isUnspecified`, and `isGlobalUnicast`.

`isGlobalUnicast` follows Go. A private or link-local address is global unicast, because it is routable. If the code means "public", it must exclude those classes.

```zig
{{ load_data(path="examples/net_classify.zig", format="plain") | trim_end }}
```

## Compare and step

`order` compares two addresses in numeric order. `next` and `prev` step by one address and return `null` at the ends of the space, so a loop cannot wrap.

```zig
{{ load_data(path="examples/net_range.zig", format="plain") | trim_end }}
```

## Work with prefixes

`Prefix4` is a network address and a length in bits. `parse` is strict. It rejects a missing slash, a length above 32, and a length with leading zeros.

- `contains` tests an address against the prefix.
- `masked` zeroes the host bits and returns the canonical form.
- `overlaps` tests whether two prefixes cover a common address.
- `isSingleIp` tests for a `/32`, a prefix of exactly one address.
- `Ip4.prefix` builds the prefix of a given length around an address.
- A prefix formats with `{f}`, like an address.

```zig
{{ load_data(path="examples/net_prefix.zig", format="plain") | trim_end }}
```

## Convert from std types

`Ip4.fromAny` takes a std `IpAddress` and returns an `Ip4`, or `null` for a real IPv6 address. It also unwraps an IPv4-mapped IPv6 address. A dual-stack listener reports an IPv4 peer in that form, so `fromAny` gives one answer for both.

`withPort` makes an `Ip4Address`. `fromIp4` drops the port. `fromSlice` builds an address from exactly four bytes. `Ip4` formats with `{f}`.

```zig
{{ load_data(path="examples/net_std_types.zig", format="plain") | trim_end }}
```

## Use an address as a key

An `Ip4` is four bytes with no padding. It works as a key in the hash containers without a custom context.

```zig
{{ load_data(path="examples/net_key.zig", format="plain") | trim_end }}
```

## Carry an address and a port

`net.Ip4Endpoint` is four octets and a port, the same layout as `std.Io.net.Ip4Address`. Use it in per-connection records and in code that owns a raw fd and calls `bind(2)` or `connect(2)` directly: `toSockaddrIn` returns the kernel struct with the port in network order, and `fromSockaddrIn` converts a filled struct back. `parse` takes the address text and the port separately. `HostPort.parse` handles config text that carries both. `toStd` and `fromStd` convert to and from `Ip4Address`.

## Parse a host and port

`net.HostPort.parse` splits endpoint text such as `example.com`, `10.0.0.1:853`, or `[2001:db8::1]:853`, with a caller-supplied default port. It removes the brackets from an IPv6 host. It rejects an empty host, an empty port, port 0, a port above 65535, and an unbracketed IPv6 address. The host is not validated as a name or an address; that stays caller policy.

```zig
{{ load_data(path="examples/net_host_port.zig", format="plain") | trim_end }}
```

## Work with a raw socket fd

`posix.setsockopt` and `posix.getsockopt` set and read a one-`c_int` socket option on a raw fd. Both decode errno to named errors. `error.InvalidOptionValue` is EINVAL. std's own `posix.setsockopt` maps EINVAL to `unreachable`, so a bad option value from configuration has no error path. The stdx wrapper returns `error.InvalidOptionValue` instead. `posix.getsockname` and `posix.getpeername` return the local and peer `net.Ip4Address` of a socket, with no caller-supplied `sockaddr` buffer.

`posix.fillRandom(buf)` fills a slice from the operating system CSPRNG directly and returns `error.RandomUnavailable` on failure. It asks the kernel or libc for fresh bytes on every call, so a forked child cannot repeat bytes its parent produced. Use `random.fill` for the no-error, no-syscall path when the process does not fork after seeding.

`posix.monotonicNs()` and `posix.wallSec()` read the monotonic clock in nanoseconds and the wall clock in seconds, and `posix.clockNs(clock)` takes any `posix.CLOCK`. Each returns 0 when the clock read fails. On Linux they call libc's `clock_gettime` when libc is linked, so a C `main` gets the vDSO, and the raw syscall otherwise. Other targets call libc's `clock_gettime`.

## Know the limits

These types are IPv4 only. `Ip4.parse` rejects IPv6 text, and `Prefix4.parse` rejects IPv6 prefixes. For dual-stack matching, keep a second set of rules for IPv6 and test both. Socket calls on raw file descriptors are in `posix`.

# UUIDs

`Uuid` generates version 4 and version 7 values, formats them, and parses the canonical 36-byte text form. Version 7 values are ordered across milliseconds, but not inside one millisecond.

```zig
{{ load_data(path="examples/uuid_roundtrip.zig", format="plain") | trim_end }}
```

# Constant-time masks

A comparison on a secret returns a mask, not a `bool`: all ones when the condition holds, zero when it does not. A mask composes with bitwise operators, `select`, and `swap` without a branch. The call to `ct.declassify` is the one place a mask becomes a branch.

## Compare a secret

`ct.eq` and `ct.ne` compare integers, arrays, and slices. `ct.lt`, `ct.gt`, `ct.le`, and `ct.ge` order them: integers by value, arrays and slices lexicographically. `ct.isZero` and `ct.isNonZero` test a whole value. The mask has the element type of the operand, so it combines with `&`, `|`, and `~` at no conversion cost.

Two slices compare only when their lengths are equal. Length is public, and a mismatch returns zero for `eq` without reading either buffer.

`ct.mask(T, c)` widens a `bool` into a mask of `T`: a carry out of an addition, a borrow, or a comparison that arrived as a `bool`. `ct.signMask(x)` answers the mask for the top bit of `x`. Both cross `valueBarrier`, because a raw sign shift or a comparison result can lower to a branch.

```zig
{{ load_data(path="examples/ct_check.zig", format="plain") | trim_end }}
```

Call `ct.classify` on the received bytes and `ct.declassify` on the result before the first branch. A value that a rejection boundary returns takes `ct.declassifyValue(x)`, which makes the same request and returns the value. The two pointer forms forward `std.crypto.timing_safe`. Under Valgrind memcheck, a branch on a classified byte fails the run.

## Keep the select bitwise

`ct.select(mask, a, b)` returns `a` when the mask is all ones and `b` when it is zero. `ct.swap(mask, *a, *b)` exchanges two values. `ct.selectBytes(mask, out, a, b)` selects a whole byte slice. The mask and both values may be vectors of integers, for the lanes of a SIMD loop.

The compiler recognizes a mask built from a comparison and folds the select into one conditional move. A conditional move is constant time, but the recognition depends on the optimizer. Pass the mask through `ct.valueBarrier` when both expressions are in one function:

```zig
const chosen = ct.select(ct.valueBarrier(mask), a, b);
```

`ct.valueBarrier` returns its argument through a register, so the optimizer cannot fold the expression that built it across the call. A value wider than a machine word is split into words and stays in registers. On a target without general-purpose registers, SPIR-V returns the value unchanged and wasm spills it to memory.

## Read a small table

`ct.lookup` reads every entry of a table and returns the entry at a secret index. An index outside the table returns zero. The table length is public and the index is not.

The loop touches every cache line in the table. Use it for a table that fits in one or two cache lines, such as an S-box or an alphabet.

## Wipe a secret prefix

`ct.wipeNonZeroPrefix(buf)` wipes `buf` through its last non-zero byte with `std.crypto.secureZero`, leaving trailing zero bytes unwritten. A large lazily mapped scratch or ring buffer does not fault untouched pages into RSS before it is freed. An empty or all-zero buffer does nothing. This is secret erasure, not a constant-time primitive: the length of the non-zero prefix is not hidden.

## Know the limits

This module does not defend cache timing, speculation, instructions whose latency depends on an operand value, or division and modulo on secrets. `ct.lookup` is only for a table that fits in one or two cache lines. The type system does not stop a branch on a mask. Every `ct.declassify` or `ct.declassifyValue` call is the review point.

# Timekeeping

The `time` module reads clocks without an `Io` value. `time.now` returns `std.Io.Timestamp` values, so the std `Duration` conversions work on the result. It runs on Linux and macOS.

## Choose a clock

`time.now` takes an `Io.Clock`. Two clocks cover most code.

| Clock    | Use it for                                                                            |
| -------- | ------------------------------------------------------------------------------------- |
| `.awake` | Elapsed time, deadlines, and timeouts. The value has meaning only inside the process. |
| `.real`  | Timestamps that people read, or that leave the process.                               |

Never send an `.awake` value to another process. It is a number with no meaning there.

## Store a deadline

`time.Duration` and `time.Timestamp` store nonnegative nanoseconds in one 64-bit word. Use them when a full std timestamp wastes space in a connection record. Their range is nearly 585 years. Neither value supports a signed duration. Calling `durationTo` with an earlier timestamp returns `error.OutOfRange`.

`OptionalDuration` and `OptionalTimestamp` store an absent value in the highest `u64` word. They are eight bytes each. Use `.none` to declare an absent value. Call `get` to obtain a standard optional. Constructing an occupied value with the reserved word returns `error.OutOfRange`.

Unit constructors distinguish nanoseconds, microseconds, milliseconds, and seconds. Arithmetic and conversion from std values reject values outside the supported range. Conversion to std values does not fail.

Use the `from{unit}Comptime` constructors for known values. They return plain values and report overflow at compile time. Optional forms reject the reserved sentinel then too. These constructors follow std names such as `utf8EncodeComptime`.

```zig
{{ load_data(path="examples/time_values.zig", format="plain") | trim_end }}
```

Use `.awake` for elapsed time and deadlines. The compact timestamp does not carry a clock identity. Do not mix values from two clocks.

## Parse a duration

`Duration.parse` reads Go's `time.ParseDuration` syntax: a run of `<number><unit>` components, units `ns`, `us`, `µs`, `μs`, `ms`, `s`, `m`, and `h`, and a bare `0` as the only unitless value. A fraction is allowed on any component, so `1.5h30m` and `10.5s4m` parse. This is the text `direnv.toml` and `DIRENV_WARN_TIMEOUT` carry.

```zig
{{ load_data(path="examples/time_parse.zig", format="plain") | trim_end }}
```

The error set names the failure: `InvalidSyntax`, `MissingUnit`, `InvalidUnit`, `Negative`, or `Overflow`. A leading `-` is accepted only when the exact value is zero, so `-0` is zero and `-5s` is `error.Negative`. The range is the full `u64`, wider than Go's `int64`; `toStd` widens every parsed value for a std wait.

Fractions truncate to whole nanoseconds with exact decimal arithmetic. Go computes the fraction in `float64`, so the two disagree at the last nanosecond on a long fraction: `0.3333333333333333333h` is `20m` in Go and one nanosecond less here. Use `parseComptime` to parse a literal and report a bad one at compile time.

## Measure a deadline

A deadline must read the clock directly. A cached sample can lag by one tick, and a timeout must not fire late.

```zig
{{ load_data(path="examples/time_deadline.zig", format="plain") | trim_end }}
```

## Cache the clock in a loop

An event loop reads the time many times in each iteration. Each read is a system call. A `CachedClock` replaces all of them with one call at the top of the iteration.

```zig
{{ load_data(path="examples/time_cached_clock.zig", format="plain") | trim_end }}
```

Follow these rules:

- Give each thread its own cache. A `CachedClock` is not thread-safe.
- Call `refresh` once per iteration. Call `now` for every other read.
- A cached value is never in the future. It lags true time by at most one iteration.
- A clock that was never refreshed reads the real clock directly.

Use the cache for log timestamps, metrics, and rate limits. Do not use it for deadlines.

## Stamp log lines with wall time

A log line needs wall time, but the loop already holds an `.awake` sample. `WallFromAwake` converts the sample. It stores the offset between the two clocks, which the process computes once at startup.

```zig
{{ load_data(path="examples/time_wall_from_awake.zig", format="plain") | trim_end }}
```

The converted time never goes backwards. A clock step from NTP cannot reorder log lines. The cost is that the converted time drifts from true wall time if the system clock steps after startup. For log lines, this is the right trade. Use `.real` when you need true wall time.

## Write an RFC 3339 timestamp

`time.writeRfc3339` writes an `Io.Timestamp` as UTC RFC 3339 text. The fractional width is a comptime parameter: `.seconds`, `.milliseconds`, `.microseconds`, or `.nanoseconds`. The value is truncated to that width, so the output has a fixed shape that sorts and parses without a variable fraction.

```zig
{{ load_data(path="examples/time_rfc3339.zig", format="plain") | trim_end }}
```

The full 0000-9999 year range is supported, including dates before 1970. A year outside the range returns `error.TimestampOutOfRange`.

## Limit a repeated log line

A failure that repeats for each connection can write one line per event. `RateLimit` admits one line per interval. It returns the number of lines that it held back, so the one line can report them.

```zig
{{ load_data(path="examples/time_rate_limit.zig", format="plain") | trim_end }}
```

`admit` returns `null` when the caller must hold the line back. Pass it a monotonic sample, such as `clock.now()` from a `CachedClock(.awake)`.

`RateLimit.default` has a one-second interval. `RateLimit.init` takes any `Io.Duration`.

# Timers

One operation does not need a set: every std wait already takes an `Io.Timeout`, and a `.deadline` in that value is the whole story. Use `timers.Timers` when one loop owns many deadlines. Each entry carries a calflback, removal is by handle, and a period repeats the fire.

The collection owns no clock and no wake machinery. The loop samples the clock with `timex.now(.awake)`, calls `expire(now)` to fire everything due, and sleeps until `next()`. The entries are caller-owned: the caller constructs a `Timer`, standalone or embedded in a connection record, and `arm` links it. Nothing is allocated, and the node pointer is the handle. One loop owns the set: no method is thread-safe, and no atomics are involved.

## Drive the loop

`expire(now)` fires every timer due at or before `now`, earliest first. The loop then sleeps toward `next()` with `Io.Timeout{ .deadline = wake }`. A null `next()` means nothing is armed, and the loop sleeps on its other events. A callback runs after the tree surgery on its own entry, so it can arm, reset, or stop any timer, including its own. After every callback, `expire` re-checks the minimum, so a past-due timer armed from inside a callback fires in the same drain.

`stop` and `reset` follow Go's `Timer`: each returns false for a timer that already fired or was stopped. Nothing is delivered outside `expire`, so there is no channel to drain and no stale delivery to reason about.

```zig
{{ load_data(path="examples/timers_loop.zig", format="plain") | trim_end }}
```

## Repeat on a period

A `Timer` with a `period` is Go's `Ticker`: it re-arms on every fire. The next deadline is the fired deadline plus the period, never the wake time. A late `expire` does not shift the schedule, so drift does not accumulate.

The callback decides the next fire: return `.rearm` to keep the timer going, or `.disarm` to let it die from inside its own fire. The callback runs between the fire and the re-arm, so it sees the entry disarmed and the decision pending. A callback that re-arms its own timer wins over its returned `.rearm`.

## Recover the record

A callback is typed. Its first parameter is a pointer to the record that embeds the `Timer`. The wrapper recovers the record with `@fieldParentPtr`, so the record's field must be named `timer`. A `void` first parameter arms a bare timer. `Timer.disarm` is the ready-made callback for a timer whose fire is observed through `armed` and `next()`.

The wrapper inlines the typed body into the erased callback, so a fire costs one function-pointer indirection. A callback that frees its own record must return `.disarm`.

# Filesystem changes

Move a directory with 20 files into a tree. The kernel can report just the directory name. A `.subtree` hint asks you to check everything under that name, including files absent from the notification.

## Watch before the first scan

Open `fswatch.Watcher` on an absolute path. Scan the tree after `init` returns. Call `next` until it returns `null`. Finish each batch before the next call invalidates its paths. This cache only needs to know when to reread one file.

```zig
{{ load_data(path="examples/fswatch.zig", format="plain") | trim_end }}
```

If you own the event loop, poll `readinessFd()` for readability between drains. Leave reads and close to the watcher. Use a finite timeout. Call `checkRoot()` on timeouts and before you commit a scan.

If your scanner keeps a directory open, call `matchesRoot(dir)` after each `init`. The path can change between the two opens. `checkRoot()` alone cannot detect that case. Neither check makes the scan atomic.

## Cancel a watch task

Give one task ownership of the watcher. Use `wait()` instead of a poll loop. It uses the `std.Io` from `init` and checks the root at least once per second while idle. For a shorter idle deadline, pass a `std.Io.Timeout` to `waitTimeout`. After `error.Timeout`, wait again or run a periodic scan.

Cancel the task through `Future.cancel` or `Group.cancel`. Propagate `error.Canceled` and let `defer` close the watcher. Never call `deinit` from another task to interrupt a wait.

`next` also checks for cancellation. Linux checks between directories and between reads of directory entries. A native syscall or callback already in progress can delay shutdown. The timeout limits the idle wait, not the time to register a subtree.

## Recover from loss

| Batch           | Action                                                                                           |
| --------------- | ------------------------------------------------------------------------------------------------ |
| `.changes`      | Check each entry against the filesystem. Reconcile the contents of each `.subtree` recursively.  |
| `.rescan`       | Scan the entire root with this watcher active. If the scan fails, retry it before the next call. |
| `.rebuild`      | Close the watcher. Start another watcher before the next full scan.                              |
| `.root_changed` | Stop. Verify the root before you reopen it. Never interpret a missing root as an empty tree.     |

On Linux, an inotify overflow can hide a new directory. A scan finds it but cannot install its missing watch. On macOS, a slow FSEvents client can lose a batch while the stream still covers the tree. A second loss during a scan requires another recovery pass.

Linux needs `statx`, inotify and `/proc/self/fd`. Each directory uses one watch, including the root. `Options.default.max_dirs` caps the table at 65,536 directories. The kernel also enforces a per-user quota. For an in-tree rename, the watcher can keep coverage and report both subtrees. A split event sequence or an uncertain identity requires a rebuild.

On macOS, a serial dispatch queue receives FSEvents. The stream covers the tree recursively and ignores `max_dirs`. Both backends reserve two batches of up to `max_changes` hints and `max_bytes` path bytes each.

A new FSEvents stream can replay changes from just before startup. Treat repeated hints as requests to check the current state. A removal flag alone cannot prove that a path is absent.

Notifications cannot replace periodic audits. For example, Linux inotify can miss changes through memory maps. Root checks cannot prevent a rename after the check.

# Logging transport

A worker thread that writes a log line cannot block on a slow consumer. `slot_ring.Mpsc` is a bounded, lock-free ring for that shape: many threads `acquire` a slot, write, and `commit`, and one consumer drains in order. Ring producers never block: a refused `acquire` returns `null` and the new message drops. The module is Linux only: it is `void` on other targets. `slot_size` is a comptime option, and it must be a multiple of the cache line. `init` rounds the slot count up to a power of two.

## Pick the wake flavor

The consumer's shape decides the wake mechanism at compile time.

| Flavor     | Consumer                                                                                                                        |
| ---------- | ------------------------------------------------------------------------------------------------------------------------------- |
| `.none`    | The caller drives every drain: a test, or a loop that drains on its own schedule.                                               |
| `.eventfd` | A poll loop. `pollFd()` is the doorbell. Call `ackDoorbell()` when the fd reads ready, before the drain.                        |
| `.futex`   | A dedicated consumer thread. `waitForData` parks it until data or shutdown. `requestShutdown` ends it after the producers join. |

## Pick the loss policy

`.drop_new` is the default and the logging choice. A full ring refuses the new message, so the loss is the newest lines. `.drop_oldest` displaces the oldest committed message instead, so the newest line wins. The displacing ring owns the consumer cursor, and the consumer reads through `read(buf)`, which copies the payload into the caller's buffer. A `read(buf)` that loses the cursor to a displacer returns `null`, and the displacer ticks `displacedCount`.

## Drain in order

The consumer stops at the first `null`, which marks a claim that is not committed yet. A consumer that advances past the first uncommitted claim skips the committed messages behind it. Under `.drop_new`, the caller owns the read position and `release` frees the slot. Under `.drop_oldest`, the ring owns the cursor and `read(buf)` frees the slot inside the window it claims.

## Account the loss

`head()` counts the claims handed out. A refused `acquire` is the caller's drop count. Under `.drop_oldest`, `displacedCount()` counts the lines that producers displaced. Every line is delivered, displaced, or refused, so the counts close the total.

```zig
{{ load_data(path="examples/slot_ring_logging.zig", format="plain") | trim_end }}
```

## Tradeoffs

The ring is not a lossless queue. Overflow drops a message under either policy: `.drop_new` refuses the newest, and `.drop_oldest` displaces the oldest committed message when it can. The loss is always accounted (`head()`, a refused `acquire`, `displacedCount()`) but never prevented. A caller that must not lose a message needs a blocking channel, not this ring.

One consumer thread drains by position, in order. A producer stalled mid-write stalls the drain behind its position: the cost is dropped messages, never corrupted ones. There is no out-of-order drain and no parallel drain.

Ring producers never block. An `acquire` either wins a slot or returns `null`, and the caller drops the message. Under `.drop_oldest`, a full ring displaces the oldest committed message instead, so the newest message wins. A stalled producer still refuses the claim, and so does a displacement that cannot win the cursor.

The policy decides the read shape. Under `.drop_oldest`, the consumer reads through `read(buf)` and gets a copy inside the won cursor window. `.drop_new` hands out a borrowed slice from `read(read_pos)`: the single consumer owns the position, and nothing can take the slot before `release`.

One message costs one CAS on the head, the payload copy into the slot, and one release store of the stamp. The wake flavor adds its own cost. `.none` adds nothing, `.eventfd` writes eight bytes to the fd, and `.futex` bumps the wake word with one RMW. The `.futex` syscall runs only when a waiter is armed. A displacement adds a cursor CAS, a stamp CAS, and one atomic increment of the displaced count. It also wakes the consumer under the two waking flavors.

Linux only. The `.eventfd` and `.futex` flavors wrap Linux syscalls, and the module is `void` on other targets. `slot_size` is comptime and a cache-line multiple. Changing it instantiates a new ring type.

## Log structured entries

`log` layers structured logging over `slot_ring.Mpsc` with no private buffer or privileged path. Every entry carries a level, an optional comptime scope tag, a message, and a tuple of key-value fields. In `.ring` mode producers never block. A full ring refuses the new entry and increments `dropped()`.

Choose the format and the ring wake flavor at compile time in `log.Options`. Format is fixed at compile time. Level changes at runtime through `setLevel`. `.json` writes one JSON object per line with millisecond Unix timestamps. `.logfmt` writes colored lines with microsecond timestamps relative to `init`. `.trace` defaults to `false` so `trace(...)` call sites compile out before field reflection.

`log.Options.mode` selects the delivery path at compile time. `.ring` is the default production path. `.sync` writes each entry on the producing thread to `Config.sink`, under a per-logger lock, and flushes it before the call returns. A producer waits while another holds the lock or while the sink write or flush runs. No ring is allocated, `drain` does nothing, and producer call sites are unchanged. Use it in diagnostic builds that must keep entries when a consumer stalls or the process crashes. The lock serializes logger writes to a shared sink such as `stdio.err`. Other code must not write to the same sink concurrently. A failed sink write or flush counts one `dropped` entry. Bytes the sink had buffered may still come out later. After a failed write, the next entry writes a newline first.

A byte slice field carries a payload preview as structured data in both modes. Newlines and control bytes are escaped, so the entry stays one line in JSON and logfmt. Invalid UTF-8 bytes become U+FFFD, so the preview is lossy. For exact bytes, encode them as hex or `base64` text in the field instead. The emitter serializes the bytes before the call returns, so the caller can reuse the source buffer. Use `log.limit(bytes, max_bytes)` for untrusted or unbounded string fields. JSON escaping expands control bytes and invalid UTF-8 up to six times. `limit` caps the encoded output on a UTF-8 codepoint boundary inside the serializer, so one hostile field cannot overflow the entry buffer.

## Share a tick timestamp

By default, a thread reads `.real` on every log call. An event loop that reads `CLOCK_MONOTONIC` once per tick can reuse that sample for every entry in the tick.

Compute one `time.WallFromAwake` offset at process startup before thread creation. At each tick boundary, convert the loop's monotonic sample with `wall.toWall(...)` and pass it to `log.setTimestamp`. The conversion composes with `time.CachedClock(.awake)` and with `baskingspot/uring`, whose `loop.now()` returns `CLOCK_MONOTONIC` nanoseconds (`wall.toWall(.fromNanoseconds(loop.now()))`). Set `Options.timestamp` to a function that returns derived wall time so cold threads and `init`'s logfmt start time stay on the same clock base. Call `log.clearTimestamp` when a thread leaves the loop and returns to the fallback.

```zig
{{ load_data(path="examples/log_structured.zig", format="plain") | trim_end }}
```

## Install a global logger and std.log hook

`log.Singleton(options)` puts one `Logger(options)` behind free functions and `stdLogFn`. Zig instantiates one namespace per distinct `options` value, so two imports with identical options share one instance with no type erasure. Install `pub const std_options: std.Options = .{ .logFn = app_log.stdLogFn };` in your root file to route `std.log` through the same ring and sink.

Call `init` before you log or start threads, and call `deinit` only after every producer joins. In debug and safe builds, calls before `init` panic with the method name. In fast builds, the init check compiles out completely. Under `zig build test`, uninitialized producer calls serialize into a stack buffer and discard, so unit tests run field formatters with no memory or descriptor leaks.

```zig
{{ load_data(path="examples/log_singleton.zig", format="plain") | trim_end }}
```

Drop to `slot_ring.Mpsc` directly when you need `.drop_oldest`, custom binary payloads, or a format that `log` does not emit.

# Logfmt

Logfmt is one line of `key=value` pairs: a bare key, `key=`, `key=value`, or `key="quoted value"`, separated by spaces or tabs. `log` writes a colored development form of it, and `logfmt` reads and writes the plain grammar with no allocator. The grammar is written out at the top of the module.

## Parse a logfmt line

`logfmt.parse` takes the source bytes, an array of `Entry`, a scratch buffer, and `ParseOptions`, and returns a `Doc`. One source holds several lines separated by LF or CRLF, and a blank line yields no entries. A key, a bare value, and a quoted value without an escape are slices of the source. A quoted value with an escape is decoded into the scratch buffer. Decoding never produces more bytes than the quoted text, so a buffer of `source.len` bytes always suffices.

`Entry.value` is null for a bare key, an empty slice for `key=`, and the value bytes otherwise. Duplicate keys stay in source order, and `Doc.get` returns the last entry for a key. A bare-key entry is present, with `value == null`, and an absent key returns null.

A failed parse returns one of `Error`. Set `diagnostics` in `ParseOptions` to receive a `Diagnostics` value with the original byte `offset`, the 1-based `line`, the 1-based byte `column`, and the `problem`. A successful parse leaves the value untouched. `message` names the problem for a log line, and `lineText` returns the source line without its terminator.

`Error.InvalidKey` covers an empty key, `=`, `"`, 0x7f, and control bytes in a key. `Error.InvalidValue` covers `=` and `"` in a bare value. `Error.InvalidCharacter` covers a control byte in a bare value, and a raw byte below 0x20 inside a quoted value. `Error.InvalidLineEnding` covers a lone CR outside quotes. `Error.UnterminatedQuote`, `Error.InvalidEscape`, and `Error.TrailingCharacters` cover quoted values. `Error.EntriesFull` and `Error.ScratchFull` report caller capacity that is too small.

```zig
{{ load_data(path="examples/logfmt_parse.zig", format="plain") | trim_end }}
```

## Write a logfmt line

`logfmt.writeEntry(w, entry)` writes one entry to an `*Io.Writer`. `logfmt.write(w, entries)` writes one line of entries with a single space between pairs and no trailing newline. A null value writes the bare key, and an empty value writes `key=`. A value is quoted when any byte is at or below 0x20, or is `=`, `"`, or 0x7f. Quoted output escapes `"`, `\`, LF, CR, and tab. Other control bytes and 0x7f become `\u00xx` with lowercase hex digits, and bytes from 0x80 to 0xff pass through raw.

An invalid key returns `error.InvalidKey` before the writer receives a byte. `write` checks every key first and then writes each entry through `writeEntry`, so a bad key leaves the writer untouched.

```zig
{{ load_data(path="examples/logfmt_roundtrip.zig", format="plain") | trim_end }}
```

The written line parses back to the same keys and values. A bare key stays a null value, and `key=` stays an empty value.

# Terminal color

`term` writes ANSI SGR escape sequences around text and decides when to write them. A `Palette` carries one `enabled` flag, so tests construct a palette directly and every write site reads the same decision. The module covers text attributes and foreground colors. It does not move the cursor, lay out columns, or read the terminal size.

## Style a run

`Style` names the palette: `plain`, `bold`, `dim`, `red`, `green`, `yellow`, `cyan`, `magenta`, and `bold_red`. `escape` returns the opening SGR sequence for a style. `term.reset` is the closing sequence.

A `Palette` holds the `enabled` flag. `paint(w, style, text)` writes an opening sequence, the text, and a reset. `begin` and `end` hold one style across several writes, such as a dim label before a value. A disabled palette and the `plain` style write no escape bytes. `Palette.init` is disabled.

```zig
{{ load_data(path="examples/term_style.zig", format="plain") | trim_end }}
```

## Decide whether color is on

`resolve` is the color decision as a pure function. It takes a `Choice`, whether the output file is a terminal, and the values of `NO_COLOR`, `CLICOLOR_FORCE`, and `TERM`. `always` enables color and `never` disables it, with no other input considered.

The `auto` choice applies the inputs in order. A non-empty `NO_COLOR` disables color. A `CLICOLOR_FORCE` value other than empty or `0` enables it. `TERM=dumb` disables it. Any other input leaves the decision to the terminal status.

`Choice.parse` accepts `auto`, `always`, and `never`, and returns `error.InvalidValue` for any other text. `Palette.detect` applies the rule to a live process. It tests the given `Io.File` with `isTty`, reads the three variables from a `*const std.process.Environ.Map`, and returns the resolved `Palette`. A program passes the `environ_map` from `std.process.Init` and calls it once at startup.

```zig
{{ load_data(path="examples/term_color.zig", format="plain") | trim_end }}
```

# Small modules

These modules are small enough that the contract fits in a paragraph. The [module list](#modules) has the one-line summary, and the [API reference](api/) has every symbol.

## Encode JSON strings in one pass

`json.writeString` encodes any byte slice as a quoted JSON string in one pass over an `*Io.Writer`. Plain ASCII spans scan up to 16 bytes at a time via `std.simd.suggestVectorLength(u8)` and copy directly into the writer buffer. Non-ASCII spans validate in bulk through `utf8.validUpTo`, and ill-formed sequences become `\uFFFD` instead of `std.json`'s integer arrays.

Use `json.writeStringLimited` to cap the encoded body at `max_bytes` on a UTF-8 codepoint boundary. Use `json.StringWriter` when a `{f}` format method or streaming caller writes into a JSON string across chunks. Call `finish` to flush buffered bytes and write the closing quote.

```zig
{{ load_data(path="examples/json_string.zig", format="plain") | trim_end }}
```

## Assign ids to strings

`intern.Pool` keeps one copy of each distinct string and hands out a dense `u32` id. Compare ids for the rest of the run instead of comparing bytes, and print the text through `get`.

`intern(gpa, bytes)` copies the bytes into chunk storage and returns the id, or the existing id when the bytes are already present. One allocation serves many names: the copy goes into the tail of the current chunk, and a name longer than a chunk gets a chunk of its own. `lookup(bytes)` finds an id without inserting, and `count` reports the number of distinct strings.

The pool is unmanaged, so `intern` and `deinit` take the allocator. Ids stay valid until `deinit`, there is no deletion, and the pool is not thread-safe.

```zig
{{ load_data(path="examples/intern_pool.zig", format="plain") | trim_end }}
```

## Bound a response

`BoundedWriter` is an accumulating `Io.Writer` over a buffer that it allocates from your allocator. It has the semantics of `Io.Writer.Allocating` with a ceiling: a write that would push the buffered bytes past `limit` returns `error.WriteFailed`. The bytes written before it stay, and the buffer never holds more than the limit.

Use it when input that you do not control feeds a fixed-size response, such as a JSON body. `written` returns the buffered bytes, and `deinit` frees the buffer.

```zig
{{ load_data(path="examples/bounded_writer_response.zig", format="plain") | trim_end }}
```

## Hash a key

`hash.RapidHash` is rapidhash V3: 64-bit, non-cryptographic, and seeded. Its output reproduces upstream's reference values on every host, so a hash is stable across builds.

`hash(seed, input)` is the 7-lane variant and a drop-in for `std.hash.Wyhash.hash`. `hashMicro` and `hashNano` are the smaller variants for short inputs. They return the same value as `hash` up to 80 and 48 bytes, and diverge after that.

`RapidHash.StringContext` and `RapidHash.AutoContext(T)` are std-style contexts. Pass one as the context of `swiss`, `bounded_array_hash_map`, or any std map. `StringContext` hashes string contents. `AutoContext` walks a key the way `std.hash.autoHash` does, and it rejects slices.

```zig
{{ load_data(path="examples/hash_keyed_map.zig", format="plain") | trim_end }}
```

## Check a block

`hash.crc32c` computes CRC-32C, the Castagnoli checksum. Use it to detect a corrupted copy of a block. It is not a signature, because anyone can compute one.

Castagnoli's polynomial is not the IEEE one behind `std.hash.Crc32`. For `"123456789"` this module returns `0xE306_9283` and `std.hash.Crc32` returns `0xCBF4_3926`. The hardware implements Castagnoli: SSE4.2's `crc32` and ARMv8's `crc32c` fold eight bytes per instruction. iSCSI, ext4, btrfs, and the LevelDB family store this checksum, so a format that interoperates with one of them stores this value.

`hash(bytes)` returns the digest of one buffer. `append(digest, bytes)` continues a digest over another buffer, and `0` starts the chain. A chain of `append` calls equals one `hash` over the concatenation, so a writer that checksums chunk by chunk stores one `u32` between calls. Do not seed `std.hash.crc.@"CRC-32/ISCSI"` with that stored value: its `crc` field is the digest in the SSE4.2 kernel and the raw state in the generic one. A value that one kernel continues, the other does not.

The kernel comes from the build target. x86-64 with SSE4.2 and aarch64 with the ARMv8 CRC extension run the instruction. Every other target gets slice-by-16 tables. There is no run-time dispatch, so name the CPU with `-Dcpu=...`.

```zig
{{ load_data(path="examples/hash_crc32c.zig", format="plain") | trim_end }}
```

## Check a file with XXH3

`hash.XxHash3_128.hash(seed, input)` computes XXH3-128, xxHash's 128-bit non-cryptographic hash. Use it for a checksum stored by a tool that writes XXH3-128, such as `xxhsum -H2`. It is not a signature.

The return type is `u128`: the low 64 bits hold libxxhash's `low64` and the high 64 bits hold its `high64`. Pass seed 0 to match `XXH3_128bits`; every other seed matches `XXH3_128bits_withSeed`. The digest matches libxxhash 0.8.4 on every length route and on unaligned input.

```zig
{{ load_data(path="examples/hash_xxh3_128.zig", format="plain") | trim_end }}
```

## Pool fixed-size records

`heap` has two pools for records that come in known sizes.

`SlabAllocator(.{ .size_classes = ... })` has the allocator shape. `alloc` takes the gpa and a size, rounds the size up to the first class that fits, and returns a pointer. `free` takes the same size back. A size above every class is a normal allocation from the same gpa, and `free` returns it the same way. `deinit` takes the gpa, and in debug and safe builds it asserts that every allocation was freed first. `queryCapacity` reports the pooled capacity.

`alloc` panics when the gpa cannot serve it. It has no error return, so a caller that must handle allocation failure uses `SizeClassPool` or a plain allocator.

`SizeClassPool(&.{ 16, 64, 256 })` carves its classes, free lists, and metadata from one caller-owned backing. `create` returns a byte slice of the requested length, and a request above the largest class returns `error.OutOfMemory`. `destroy` takes the slice back unchanged.

```zig
{{ load_data(path="examples/heap_slab_records.zig", format="plain") | trim_end }}
```

## Allocate in bulk

`heap.Bump(.{ ... })` returns an arena type for a job's values. The chunk sizes are part of the type, so an instance carries only its allocator and its chunk list. `create` and `alloc` take memory from a chunk, `free` does nothing, and `deinit` returns every chunk. Pointers stay valid as the arena grows, and the child allocator is called only when a chunk is needed.

Use it instead of `std.heap.ArenaAllocator` when one thread owns the arena and the job allocates in a loop. std's arena is thread-safe, so every allocation takes an atomic operation on the chunk cursor. `Bump` has no atomics, and it must not be shared between threads.

`reset(.retain_capacity)` empties every chunk and keeps the memory for the next job. `reset(.free_all)` returns the chunks to the child allocator. A request above `max_chunk` gets a chunk of its own size.

The arena's `State` type is the chunk list without the allocator, so it holds two pointers. Store it in a struct that gets copied, promote it where the allocations happen, and copy the state back before the promoted value goes out of scope. This is the `std.heap.ArenaAllocator.State` pattern.

```zig
{{ load_data(path="examples/heap_bump_values.zig", format="plain") | trim_end }}
```

## Pool entries with intrusive links

`slot.Pool(Entry, "prev", "next")` holds a fixed set of entries that come and go, with O(1) acquire and release. The two link fields live inside the entry, named at comptime, so a walk of the live entries reads only the entries it visits, not every slot in the table.

Two constructors share one implementation. `Pool(Entry, "prev", "next")` takes a slice at `init`, so its capacity is known at runtime: an allocated connection table, for example. `Array(Entry, "prev", "next", n)` owns an `[n]Entry` and is the form to put in a struct that is copied or returned, because a `Pool` holds a slice into storage it does not own.

The link fields carry the handle type. `u32` is the usual choice, and a narrow type such as `std.math.IntFittingRange` packs a small table.

`acquire` returns a handle and links the entry at the back of the list, or returns `error.NoSpaceLeft` when every entry is live. `acquireFront` links it at the front instead, which is what a recency-ordered cache wants. `release` takes the handle back. The handle is the entry's index, so a caller recovers the index by keeping the handle and never by pointer arithmetic. `get` returns the entry, and `isLive` answers whether a handle is live. `moveToFront` reorders a live entry, and `popFront` and `popBack` remove an end; `lru` is built on the first two.

`iterator` walks the live entries in acquisition order. `next` advances before the body runs, so the body may release the entry it was handed. Releasing any other entry during the walk is not supported.

The pool writes only the two link fields. An acquired entry still holds what the previous occupant left, so initialize every field you read. A handle released twice trips an assert in a safe build.

```zig
{{ load_data(path="examples/slot_pool.zig", format="plain") | trim_end }}
```

## Fixed-size byte values

`mem.Array(N)` wraps `[N]u8`, with the length in the type. `init` takes the bytes, `zero` is an initialized all-zero value, and `secureZero` clears the bytes in a way that the optimizer cannot remove. Use it for keys and other secrets.

The module also adds vectorized scans. `findScalarLast` walks backwards and `findAny` walks forwards; both match the std function of the same name and return the same index. `lastIndexOfNonZero` has no std equivalent.

```zig
{{ load_data(path="examples/mem_secret.zig", format="plain") | trim_end }}
```

## Search bytes

`memchr` returns the exact first or last offset of a byte in a slice. It finds one, two, or three byte values at once. A duplicate value is harmless. Every match is exact: `memchr` does not fold ASCII or return candidates that need a second check.

`find`, `find2`, `find3`, and `count` reuse the vectorized forward paths in `std.mem` and `stdx.mem`. `rfind` reuses `stdx.mem.findScalarLast`. `rfind2` and `rfind3` add vector backwards scans for two and three bytes. The vector width comes from the build target at compile time. A target without vectors gets a scalar scan.

```zig
{{ load_data(path="examples/memchr_scan.zig", format="plain") | trim_end }}
```

## Encode an optional with a sentinel

`sentinel.Optional(T, sentinel)` is an optional `T` that stores the absent state in `T` itself. The type keeps the size and alignment of `T`, where `?T` adds a tag and padding for types such as `u32` or `i32`. `posix.OptionalFd` is `sentinel.Optional(posix.fd_t, -1)`.

The sentinel must be a value the program never stores. `none` is the absent value, `init(value)` maps `null` to `.none`, and `get` returns the stored value or `null`. A present value equal to the sentinel trips an assert in debug and safe builds. A fast build stores it, and `get` reads it as `null`.

Scalars, arrays, structs, tagged unions, and vectors compare against the sentinel. Floats compare by bit pattern, so a NaN sentinel matches itself. A zero-sized type and an untagged union are compile errors.

```zig
{{ load_data(path="examples/sentinel_optional.zig", format="plain") | trim_end }}
```

## Find a name in text

A scan for a name in a script is not a scan for a substring. `source_env` is not a mention of `source`, and `realpath.dirname` is one name rather than two. The bytes that continue a shell name are `[A-Za-z0-9_.]`, which is wider than an alphanumeric run.

`mem.findWord` returns where a whole word starts, or null. `mem.tokenizeWords` walks every word in the buffer. Both take the byte class from the caller, so neither assumes the shell's rule. `shell.isNameByte` is that class for shell names, so the rule is written once.

```zig
{{ load_data(path="examples/mem_words.zig", format="plain") | trim_end }}
```

## Find a byte string

`memmem.find` returns the first index where a byte string occurs, or null. `memmem.rfind` returns the last index. An empty needle matches at index 0 in `find` and at `haystack.len` in `rfind`. Bytes are opaque.

`memmem.Finder.init(needle)` computes the search state once. The finder borrows the needle and allocates nothing. Call `find` for each haystack.

The search uses the Two-Way algorithm, so the worst case is linear in the haystack and needle lengths. Periodic patterns cannot force quadratic work. The search does not read past either slice.

```zig
{{ load_data(path="examples/memmem_find.zig", format="plain") | trim_end }}
```

## Random bytes

`random.fill` writes secure random bytes with no `Io` value and no error. Each thread owns a ChaCha generator, seeded on its first call from the platform's secure source: `getrandom` on Linux, `arc4random_buf` on macOS. Later calls take no syscall and no lock. A failed seed panics, because no fallback keeps the guarantee. The generator is not reseeded after a fork, so a process that forks after random use uses `posix.fillRandom` instead.

The module compiles on Linux and macOS only.

```zig
{{ load_data(path="examples/random_token.zig", format="plain") | trim_end }}
```

## Write to stdio

`stdio.err` and `stdio.out` are ready on import. There is no init and no allocator. `print` formats like `Io.Writer.print` and appends no newline. No method returns an error: the first failed write latches, and later writes on that stream drop.

Output is buffered, so call `stdio.flush()` before exit. A panic never reaches the buffer, so panic reporting stays with `std.debug.print`. The streams ride `std.Options.debug_io`, which supports one thread only.

```zig
{{ load_data(path="examples/stdio_stream.zig", format="plain") | trim_end }}
```

## API reference only

Two modules in the table have no example here. `posix` is described under [Work with a raw socket fd](#work-with-a-raw-socket-fd). `pages` is API reference only: it releases whole kernel pages with `MADV_DONTNEED`, and it depends on the Linux zero-fill guarantee for the next touch. That guarantee has no Darwin equivalent, so the module is Linux only by design.
