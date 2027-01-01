<h1>
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/static/logo-dark.svg">
    <img src="docs/static/logo.svg" alt="stdx" height="48">
  </picture>
</h1>

Extensions to the Zig 0.17 standard library: fixed-capacity containers, strict parsers, IPv4 types, and the primitives std lacks.

The same helpers kept showing up copy-pasted across projects: strict number parsing, IPv4 and CIDR handling, fixed-capacity buffers, a bounded writer, a slab allocator. stdx is where they live. Each module is tested on its own, and the library imports only `std`.

## What is in it

- [Modules](https://baskingspot.dev/stdx/#modules): every export of `src/root.zig`, one row each, with the reason to reach for it.
- [Choosing a container](https://baskingspot.dev/stdx/#choosing-a-container): which fixed-capacity type fits a need, and when to use std, `swiss`, or `set.Growing` instead.
- [Fixed-capacity containers](https://baskingspot.dev/stdx/#fixed-capacity-containers): lists, queues, bitsets, maps, sets, and comptime lookup tables. No allocator and no `deinit`; `Array` owns its storage, and `Slice` and `Queue` borrow it.
- [Probabilistic data structures](https://baskingspot.dev/stdx/#probabilistic-data-structures): `bloom`, `cuckoo`, `count_min`, and `ultraloglog` answer membership, frequency, and distinct-count questions in fixed memory with bounded error.
- [Ordered maps](https://baskingspot.dev/stdx/#ordered-maps): `btree.Auto` and `btree.String` keep the keys sorted for iteration and lookups by key.
- [Strict parsing](https://baskingspot.dev/stdx/#strict-parsing): `fmt.atoi` accepts one grammar for machine-written integers and rejects the rest. `fmt.parseBool` accepts Go's boolean spellings.
- [Configuration files](https://baskingspot.dev/stdx/#configuration-files): `dotenv.parse` reads a `.env` file against the strict grammar or the `.ruby` dialect direnv accepts, returns borrowed slices, and reports the line that does not fit. `parseExpanded` adds direnv variable expansion through a caller-supplied lookup.
- [Shell text](https://baskingspot.dev/stdx/#shell-text): `shell.quote` writes one value as one shell word for POSIX `sh`, bash and zsh, or fish, and `shell.expand` substitutes `$name` references through a caller-supplied lookup. The bash and fish output is byte-identical to direnv.
- [JSON with comments](https://baskingspot.dev/stdx/#json-with-comments): `jsonc.parseFromSlice` reads a config file with `//` and `/* */` comments and trailing commas, and keeps every byte offset so `std.json` errors point at the right line and column in the source.
- [CSV](https://baskingspot.dev/stdx/#csv): `csv.parse` and `csv.Reader` read RFC 4180 quoting with a configurable delimiter into caller-owned storage, and `csv.writeField` and `csv.writeRecord` write the same form back.
- [String dispatch](https://baskingspot.dev/stdx/#string-dispatch): `enums.Open` and `enums.Closed` turn a byte-string list into an enum for a `switch`. `stringToEnum` matches an existing enum with fixed-length compares.
- [Prefix matching](https://baskingspot.dev/stdx/#match-a-prefix): `prefix_map.Map` is a compressed radix tree over byte strings. It builds at comptime or runtime and returns the longest stored prefix.
- [Initialize once](https://baskingspot.dev/stdx/#initialize-once): `once.Cell` and `once.Lazy` set a value at most once. The `Sync` variants share it across threads with a lock-free read, and `sync.Once` and `sync.Mutex` need no `Io`.
- [Sort](https://baskingspot.dev/stdx/#sort): `sort.radix` is a stable integer radix sort. `sort.nth` and `sort.select` find the k-th element without sorting the rest.
- [Cache the recent](https://baskingspot.dev/stdx/#cache-the-recent): `lru.String` and `lru.Auto` keep a fixed number of entries. `get` moves a hit to the front; `put` evicts the tail.
- [Binary encoding](https://baskingspot.dev/stdx/#binary-encoding): `wire.Writer` writes integers, enums, and slices into caller-owned bytes, in big or little endian selected at comptime, with a reserved slot for a length or checksum written later.
- [Base64](https://baskingspot.dev/stdx/#base64): `base64` encodes and decodes RFC 4648 with `standard`, `standard_no_pad`, `url_safe`, and `url_safe_no_pad`, `encodeWriter` streams encoded bytes to an `Io.Writer`, and `decodeExact` returns a fixed-size value. The kernels use NEON or AVX2/AVX-512 when the build target has it.
- [Base32](https://baskingspot.dev/stdx/#base32): a Crockford codec for fixed-shape machine tokens, where the decode itself is the validation, and an unpadded RFC 4648 section 6 codec for any byte length. The RFC codec uses NEON on aarch64 and AVX2 on x86-64.
- [Bech32](https://baskingspot.dev/stdx/#bech32): BIP173 checksummed key strings with no 90-character limit. `encodeWords` and `decodeWords` are the 5-bit data layer; `encode` and `decode` convert bytes.
- [UTF-8](https://baskingspot.dev/stdx/#utf-8): `utf8.validUpTo` finds the first bad byte in one pass, and `utf8.State` carries the state across chunks, so a codepoint split between two reads is checked once.
- [IP addresses](https://baskingspot.dev/stdx/#ip-addresses): `net.Ip4` and `net.Prefix4`, following Go's `net/netip`: classification, ordering, canonical prefixes, and overlap checks. `HostPort` splits `host:port` config text.
- [UUIDs](https://baskingspot.dev/stdx/#uuids): `Uuid` generates version 4 and version 7 values, formats them, and parses the canonical text form.
- [Constant-time masks](https://baskingspot.dev/stdx/#constant-time-masks): comparisons answer a mask instead of a bool, `ct.mask` and `ct.signMask` build one from a bit, `ct.select`, `ct.swap`, and `ct.selectBytes` move values without a conditional jump, and `ct.wipeNonZeroPrefix` erases a secret prefix without faulting untouched pages.
- [Timekeeping](https://baskingspot.dev/stdx/#timekeeping): clock reads with no `Io` value, a per-tick cached clock, wall time for log lines, RFC 3339 formatting, Go-style duration text, and a log rate limiter.
- [Timers](https://baskingspot.dev/stdx/#timers): a caller-driven set of deadlines over `Io.Timestamp`, with callbacks, removal by handle, and period re-arm without drift.
- [Filesystem changes](https://baskingspot.dev/stdx/#filesystem-changes): `fswatch.Watcher` reports paths and subtrees to check again on Linux and macOS.
- [Logging transport](https://baskingspot.dev/stdx/#logging-transport): `slot_ring.Mpsc` moves log lines from worker threads to one consumer with non-blocking claims, and `log` layers structured JSON and logfmt logging, `Singleton`, a `std.log` hook, and a build-time synchronous mode for diagnostic builds over it.
- [Logfmt](https://baskingspot.dev/stdx/#logfmt): `logfmt.parse` reads one line of `key=value` pairs into caller-owned entries and reports the byte that does not fit. `logfmt.write` writes entries back as one line.
- [Terminal color](https://baskingspot.dev/stdx/#terminal-color): `term` writes ANSI-styled text through a `Palette` that carries one on/off flag. `resolve` and `Palette.detect` set the flag from the color choice, the terminal, and the `NO_COLOR`, `CLICOLOR_FORCE`, and `TERM` variables.
- [Small modules](https://baskingspot.dev/stdx/#small-modules): single-pass JSON string encoding, a bounded writer, rapidhash, XXH3-128, and CRC-32C, the heap pools and bump arena, fixed-size byte values, exact byte search, exact substring search, sentinel-packed optionals, secure random, and buffered stdio.

`ct` is not a proof. It does not defend cache timing, speculation, instructions whose latency depends on an operand value, or division and modulo on secrets. Its table read is for a table that fits in one or two cache lines. The type system does not stop a branch on a mask, so every `ct.declassify` or `ct.declassifyValue` call is the review point.

## Install

```sh
zig fetch --save https://baskingspot.dev/stdx/v0.12.0.tar.gz
```

Add the module to your build:

```zig
const stdx = b.dependency("stdx", .{ .target = target, .optimize = optimize });
exe.root_module.addImport("stdx", stdx.module("stdx"));
```

stdx builds with Zig 0.17.

## Documentation

- The [guide](https://baskingspot.dev/stdx/) says which piece to use for a task, with examples that compile.
- The [API reference](https://baskingspot.dev/stdx/api/) documents every symbol.

## Work on it

```sh
just ci
```

Direnv loads the dev shell from `.envrc`, which provides the toolchain and the site tools. `just` lists the recipes, and `just ci` runs what CI runs. `just guide` serves the guide with live reload, and `just doc` builds the whole site into `zig-out/site/stdx/`.

## License

MIT. See `LICENSE`. Parts are adapted from other code; `THIRD_PARTY.md` says which, and under what terms. The logo files in `docs/static/` are baskingspot marks and are not covered by it. See `docs/static/LICENSE`.

## How it's made

Built with LLM assistance. [How, in detail](https://github.com/baskingspot/.github/blob/main/docs/AI.md).

<a href="https://github.com/baskingspot"><img src="https://raw.githubusercontent.com/baskingspot/.github/main/brand/assets/badge.svg" alt="baskingspot" height="24"></a>
