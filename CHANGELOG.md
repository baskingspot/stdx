# Changelog

All notable changes to stdx are recorded here. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/).

## [Unreleased]

### Added

- `bounded_array_hash_map` adds `orderedRemoveMany` to remove keys from an iterator without changing the order of the remaining entries.
- `fswatch.Watcher` watches one directory tree on Linux or macOS. Use `next` in a poll loop or `wait` and `waitTimeout` in a cancellable `std.Io` task. `matchesRoot` compares an open directory with the watcher root.
- `hash.XxHash3_128`: one-shot XXH3-128 for digests that interoperate with libxxhash. `hash(seed, input)` takes an explicit seed, returns the low 64 bits in the low half, and matches `XXH3_128bits_withSeed` from xxHash 0.8.4 on every length route and on unaligned input.
- `memchr`: exact byte search with `find`, `find2`, `find3`, `rfind`, `rfind2`, `rfind3`, and `count`. `find`, `find2`, `find3`, `rfind`, and `count` reuse `std.mem` or `stdx.mem`; `rfind2` and `rfind3` add compile-time vector reverse scans. A duplicate needle still returns the first or last matching offset.
- `base64`: `Codec.encodeWriter` encodes through an `Io.Writer` in fixed-size chunks, so a large payload needs no destination buffer for the whole output. It uses the same vector kernel as `encode`.
- `csv`: an RFC 4180 parser and writer with no allocator. `parse` fills caller-owned field and record arrays, `Reader` streams one record at a time through a reused field buffer, and `writeField` and `writeRecord` write fields and records through an `Io.Writer`. Quoted fields, doubled quotes, embedded CR and LF, CRLF and LF record endings, and `Options.delimiter` follow the grammar at the top of the module. Failures return a named error (`error.UnexpectedQuote`, `error.UnterminatedQuote`, `error.TrailingCharacters`, `error.InvalidLineEnding`, `error.InvalidDelimiter`, `error.FieldsFull`, `error.RecordsFull`, and `error.ScratchFull`) and fill `Diagnostics` with the byte offset, line, and column. `lineText` returns the text of a line for a message.
- `log`: `Options.mode = .sync` writes each entry on the producing thread to `Config.sink` under a per-logger lock and flushes before the call returns, for diagnostic builds. It allocates no ring, keeps producer call sites unchanged, makes `drain` a no-op, and counts a sink write or flush failure in `dropped`. After a failed write, the next entry starts on a new line.
- `logfmt`: a strict logfmt parser and writer. `parse` reads one line of `key=value` pairs, bare keys, empty values, and quoted values into caller-owned entries and a scratch buffer with no allocator, keeping keys, bare values, and unescaped quoted values as slices of the source. Quoted values decode `\"`, `\\`, `\/`, `\'`, `\b`, `\f`, `\n`, `\r`, `\t`, and `\uXXXX` with surrogate pairs. `Doc.get` returns the last entry for a key, and `lineText` returns a source line for a message. `Error` names `InvalidKey`, `InvalidValue`, `InvalidCharacter`, `InvalidLineEnding`, `UnterminatedQuote`, `InvalidEscape`, `TrailingCharacters`, `EntriesFull`, and `ScratchFull`, and `Diagnostics` carries the byte offset, line, column, and message. `writeEntry` and `write` write entries back as one line, quoting where needed and checking every key before writing.
- `memmem`: exact byte-string search with a linear worst-case for every byte pattern, including periodic adversaries. `find` and `rfind` are one-shot, and `Finder.init(needle).find(haystack)` reuses preprocessing over a borrowed needle with no allocation.

### Changed

- `btree` reuses search windows when the smallest or largest key changes but the prefix length stays the same.
- Bounded sets compact entries at most once per `subtract` or `intersect` call.
- `sort.radix` skips digits that all items share.
- `utf8.validate` checks ASCII inputs of 8 to 32 bytes with four word reads and no byte loop.
- `hash.XxHash3_128`: LLVM builds use NEON on AArch64 and AVX2 or AVX-512F on x86-64 for inputs above 240 bytes. Other targets retain the scalar path.
  - The six NEON lanes and two scalar lanes improved throughput by 1.7x on Neoverse V3 and 2x on M1 Max for 1 MiB inputs.
  - The x86-64 paths improved throughput by 3x to 7x on c8i and c8a for 4 KiB to 64 KiB inputs.

### Fixed

- `swiss` clears tombstones in place to keep misses short as callers replace keys at a steady size. Insertion can move entries even when the map has spare capacity.
- `shell.expand.write` and `dotenv.parseExpanded` scan repeated unclosed `${` references in linear time.
- `btree.Auto` keeps integer keys in numeric order even when the most significant byte is partial.
- `btree` no longer retains removed keys or new keys from failed insertions.
- `sort.radix` no longer writes past `items` when `scratch` is longer than `items`.

## [0.12.0] - 2026-12-28

### Added

- `base32`: `rfc4648` is the unpadded RFC 4648 section 6 codec (`A`-`Z`, `2`-`7`) for any byte length. `encode`, `decode`, `encodedLen`, `decodedLen`, and `decodedUpperBound` take caller buffers and allocate nothing. `decode` returns `error.InvalidSymbol` for a byte outside the alphabet, `error.InvalidLength` for a length of 1, 3, or 6 modulo 8, `error.InvalidPadding` for nonzero unused bits in the final symbol, and `error.NoSpaceLeft` before writing when the destination is too small. NEON kernels run on aarch64 and AVX2 kernels on x86-64 with AVX2.

## [0.11.0] - 2026-12-26

### Added

- `sentinel`: `sentinel.Optional(T, sentinel)` packs an optional `T` into `T`'s own representation. The type keeps `T`'s size and alignment, stores the sentinel in `raw`, and exposes it through `none`, `init`, and `get`. Floats compare by bit pattern, so a NaN sentinel matches itself; zero-sized types and untagged unions are compile errors.
- `term`: ANSI SGR styling and the color decision. `Style` is the escape palette, `Palette` writes styled text when `enabled`, `resolve` applies `NO_COLOR`, `CLICOLOR_FORCE`, `TERM`, and the terminal status under a `Choice`, and `Palette.detect` reads the variables and terminal status. `log`'s logfmt format takes its escape codes from `term.Style`.

### Changed

- `random`: `fill` copies from the current ChaCha block on an inline fast path, with seeding and refills in `noinline` cold helpers. A 32-byte fill measures 9 ns/op, down from 11 ns/op.
- `sync`: the uncontended `Mutex.lock`, `Mutex.unlock`, and `Once.callCtx` paths stay in the caller, and the contended path lives in a `noinline` cold helper. A completed `Once` call is one acquire load and branch.
- `posix.OptionalFd`: now `sentinel.Optional(posix.fd_t, -1)`. The raw field moved from `.fd` to `.raw`; `none`, `init`, and `get` are unchanged.

### Fixed

- `static_map`: a `String` or `Custom` table with more than a few dozen entries now compiles, instead of failing at comptime on the 1000-branch evaluation quota.

## [0.10.0] - 2026-12-25

### Added

- `sync`: `sync.Mutex`, a non-reentrant three-state lock without an `Io` (Linux `futex`, macOS ulock, spin fallback), and `sync.Once` (also `once.Once`), a void initializer run at most once across threads. Both take `.{}` as a zero-initialized value and are for C-ABI libraries and threads that cannot carry an `Io`.
- `posix.fillRandom`: one direct OS CSPRNG fill of a byte slice, returning `error.RandomUnavailable` on failure and keeping no per-thread generator, so a forked child cannot repeat its parent's bytes. `posix.monotonicNs`, `posix.wallSec`, and `posix.clockNs` read clocks without an `Io`; Linux uses libc `clock_gettime` when libc is linked and the raw syscall otherwise, and each returns 0 on failure.
- `ct.wipeNonZeroPrefix`: wipe a mutable buffer through its last non-zero byte with `std.crypto.secureZero`, leaving trailing zero bytes unwritten so untouched pages of a lazily mapped buffer stay unfaulted.
- `bech32`: Bech32 (BIP173) encoding and decoding without the 90-character limit, for checksummed key strings such as age recipients and identities. `encode` and `decode` convert bytes, `encodeWords` and `decodeWords` expose the 5-bit data part, the checksum covers the lowercase form, an all-uppercase or all-lowercase string decodes, and every function allocates nothing.
- `base64.Codec.decodeExact`: decode canonical base64 that must encode exactly `N` bytes into a `[N]u8` by value. Any other size returns `error.InvalidLength`, including the `N - 1` and `N + 1` inputs that share a padded encoded length with `N`.

### Changed

- `utf8`: 16-byte ASCII checks and a scalar high-bit scan before the shift-DFA, so ASCII strings shorter than 32 bytes and ASCII tails skip the table path in `validate`, `validUpTo`, and `State.feed`.

## [0.9.0] - 2026-12-14

The `dotenv` changes below are source breaks:
`Entry` gains a required `quote` field, `Doc.entries` becomes `[]Entry`, `Doc`
gains `dialect`, `expand` now takes `*Doc`, and `Error` gains `InvalidLine`.
`mem.isShellNameByte` also moved, to `shell.isNameByte`.

### Added

- `ct`: constant-time operations over secret integers. `eq`, `ne`, `lt`, `gt`, `le`, `ge`, `isZero`, and `isNonZero` return a mask instead of a `bool`, for integers, arrays, and runtime-length slices. `mask` and `signMask` widen a bit into a mask, `select`, `swap`, and `selectBytes` move values without a conditional jump over integers or vector lanes, `valueBarrier` stops the backend from folding the select into a conditional move, and `lookup` reads a small table by a secret index. `classify` and `declassify` forward `std.crypto.timing_safe`, and `declassifyValue` returns a declassified value at a rejection boundary.
- `time.Duration.parse` and `parseComptime`: Go's `time.ParseDuration` text (`300ms`, `1.5h`, `2h45m`), integer-only and exact, with `ParseError` naming `InvalidSyntax`, `MissingUnit`, `InvalidUnit`, `Negative`, and `Overflow`. It accepts the full `u64` range and rejects a negative value the type cannot hold.
- `dotenv.Dialect.ruby`, the `.env` grammar bkeepers/dotenv and direnv accept: dotted keys, `:` separators, `#` ending an unquoted value, greedy quoted values, multiline values, and direnv's double-quote decoding. `dotenv.expand` and `parseExpanded` add `$VAR`, `${VAR}`, and `${VAR:-fallback}` through a caller-supplied environment lookup while `parse` stays allocation-free. Records already parsed take precedence, a single-quoted value is literal, and an empty environment value takes the fallback. `Error.InvalidLine` names a line the ruby grammar rejects. `dotenv.Entry` has `quote`, `Doc` has `dialect`, and `Doc.entries` is `[]Entry`, so `expand` can repoint values at its buffer. `expand` takes `*Doc` and returns `error.WrongDialect` for a strict document; `parseExpanded` returns `ParseExpandedError`, the union of parse and expansion errors. `parse` with the default `.strict` dialect returns the same values as before. `dotenv.Doc.get` reads through `*const Self`, because a `Doc` is larger than a machine word.
- `shell.expand`: shell-style parameter substitution as a module of its own, inside `shell`. `next` finds one `$name`, `${name}`, `$$`, or `$-` reference without allocating, and `write` substitutes every reference in a string through a caller-supplied lookup, leaving a name the lookup does not know as written. `dotenv.expand` and `parseExpanded` layer their entry-first precedence on the same scan, with the same values, signatures, and errors. `expand` was moved here from a top-level module before the release.
- `shell`: quote a byte string as one shell word. `quote(dialect, w, bytes)` writes to an `Io.Writer` without allocating, and `word` is the same value for a `{f}` format string. `Dialect.posix` is single quotes for `sh`, dash, ash, ksh, bash, and zsh. `Dialect.bash` (bash and zsh) and `Dialect.fish` are byte-identical to direnv's `BashEscape` and `FishEscape`. A conformance oracle evaluates every output in dash, bash, zsh, and fish. `isNameByte` is the shell-source name class for `mem.findWord` and `mem.tokenizeWords`. `mem.isShellNameByte` lives at `shell.isNameByte`: `mem.findWord` and `mem.tokenizeWords` are unchanged, so a caller passes `shell.isNameByte` where the old name was. `shell.expand` keeps its narrower variable-name class private, so a name in source text and a variable name stay distinct. `shell.Word.format` reads through `*const Self`, because a `Word` is larger than a machine word.

### Changed

- Method receivers larger than a machine word now take `*const Self` when they only read: `prefix_map.Map` lookups and `slot_ring.Mpsc.Lease.writer`/`index` and `Read.release`. Method calls on a variable are source-compatible; a direct call or a call on a temporary needs `&`. The audit and the kept-by-value decisions are in `docs/slop/receivers.md`.

## [0.8.0] - 2026-12-09

### Added

- `json`: single-pass JSON string encoding (`writeString`, `writeStringLimited`, `writeEscaped`, `writeEscapedLimited`, `comptimeString`, and streaming `StringWriter`) with 16-byte SIMD ASCII scanning, bulk UTF-8 validation through `stdx.utf8`, `\uFFFD` replacement for ill-formed UTF-8, and output-byte caps on codepoint boundaries.
- `log`: structured logging over `slot_ring.Mpsc`. `Logger(options)` is a value type whose producers never block; a full ring refuses the new entry and counts it. `Singleton(options)` puts one instance behind free functions and `stdLogFn`, which installs as `std_options.logFn` to route `std.log` through the same sink. Entries are JSON or logfmt, chosen at compile time; `Options.trace` gates `.trace` call sites at compile time; `limit` caps serialized field bytes on UTF-8 codepoint boundaries; a thread calls `setTimestamp` once per tick, and a cold thread falls back to `Options.timestamp` (or `.real` when null).
- `net.Ip4Endpoint.fromSockaddrIn`: the inverse of `toSockaddrIn`, for a kernel `sockaddr.in` that a call such as `accept` or `getsockname` filled.
- `set.Growing`: the set vocabulary and algebra over `std.hash_map.HashMapUnmanaged`, for a key count that is known only at runtime. `Custom`, `Auto`, and `String` match the bounded constructors. `add` and `unite` take the allocator, `empty` holds no storage, and `deinit` frees the table. One algebra serves both forms, so they answer alike on the same keys.
- `mem.findWord` and `mem.tokenizeWords`: a whole-word search and a word walk, where the caller supplies the byte class that continues a word. `mem.isShellNameByte` is the class for shell names, so `source_env` is not a mention of `source` and `realpath.dirname` is one name.

## [0.7.0] - 2026-12-02

### Added

- `hash.crc32c`: CRC-32C (Castagnoli), one-shot with `hash` and resumable from a stored digest with `append`. SSE4.2 on x86-64, the ARMv8 CRC instructions on aarch64, and slice-by-16 tables elsewhere, picked from the target at compile time.
- `utf8`: a UTF-8 validator that carries its state. `validUpTo` returns the length of the longest valid prefix in one pass, so the offset of the first ill-formed sequence needs no second scan, and `State` holds the position across chunks so a codepoint split between two reads is checked once. `State` carries `init`, `step`, `feed`, `ok`, `partial`, and `complete`; `validate` is the whole-buffer form.
- `count_min`: fixed-capacity Count-Min Sketches (`Sketch`, `Custom`, `Auto`, `String`) with comptime sizing by explicit dimensions or `Config.fromError`, saturating counters, `addConservative`, `merge`, and `halve`.
- `cuckoo`: fixed-capacity Cuckoo filters (`Filter`, `Custom`, `Auto`, `String`) with deletion, `u8`/`u16`/`u32` fingerprints, SIMD 4-slot bucket probing, and full rollback on `error.FilterFull`.
- `ultraloglog`: UltraLogLog distinct-count sketches (`Sketch`, `Custom`, `Auto`, `String`) in `[1 << precision]u8` storage, with the Optimal FGRA estimator, `merge`, lossless `downsize`, and validated `asBytes`/`fromBytes`.
- `wire`: `Reader.peek`, `peekSlice`, and `peekUntil` return what the read forms would and leave the cursor alone, so a decoder can route on a tag or test a delimiter before it commits.
- `wire`: LEB128 varints. `Writer.appendLeb128` and `Reader.readLeb128` take the sign from the type, so an unsigned type writes ULEB128 and a signed one writes SLEB128. `readLeb128` returns `error.Overflow` for an encoding that does not fit its type and `error.UnexpectedEof` for a missing terminator, and a failed read leaves the cursor where it was.
- `wire`: `append` and `read` take a packed struct as its backing integer, so a flags byte or a bitfield has one store and no padding.
- `wire`: `Writer.appendSliceEndian` and `Reader.readSliceEndian` write and read a run of integers or packed structs in the byte order, where `appendSlice` would copy bytes. `readSliceEndian` fills a buffer the caller owns.
- `wire`: `Writer.undo` drops the last `n` bytes from the output, for a field the caller writes and then decides against.

## [0.6.0] - 2026-11-16

### Changed

- stdx builds with Zig 0.17. `minimum_zig_version` is `0.17.0`, and the 0.16
  compatibility lane and source shims are gone.

## [0.5.0] - 2026-11-13

### Added

- `base64`: RFC 4648 encoding and decoding, with a comptime codec (`standard`, `standard_no_pad`, `url_safe`, `url_safe_no_pad`) over caller-owned bytes. `decode` validates padding and the unused trailing bits. The kernel is picked from the target CPU at compile time: NEON on aarch64, AVX2 on `x86_64_v3`, AVX-512 VBMI on `x86_64_v4`. A build for the x86-64 baseline falls back to `std.base64`. No CPUID probe and no run-time dispatch: build with the target you want.
- `fmt.atoi`: `Options` gains `plus_sign` and `negative_zero`. `.plus_sign = .reject` makes `"+1"` an `error.InvalidCharacter`, and `.negative_zero = .reject` does the same for `"-0"`. Both default to today's behavior.
- `intern`: `intern.Pool` keeps one copy of each string in chunk storage and hands out dense `u32` ids. `intern`, `lookup`, `get`, and `deinit` take the allocator, and an id stays valid until `deinit`.
- `slot`: `slot.Pool(Entry, prev_field, next_field)` is a fixed-capacity pool over a caller-owned entry slice, and `slot.Array(Entry, prev_field, next_field, n)` owns its entry array for a comptime capacity. The two link fields live in the entry, and their unsigned integer type is the handle type. `acquire`, `acquireFront`, `release`, `get`, `isLive`, `moveToFront`, `popFront`, and `popBack` are O(1), and `iterator` walks the live entries front to back.
- `swiss`: `rehash` rebuilds the table at its current bucket count and clears every tombstone. Use it on a long-lived map that removes entries without growing. Pointers into the table are invalidated.
- `time.Timestamp`: `Timestamp.now(clock)` reads a clock into the compact value with no error union, so a field takes a decl literal. `Timestamp.elapsed(clock)` returns the `Duration` to a fresh reading, and rejects `.real` at compile time because wall time can step backwards.
- `wire`: `Reader.readUntil(delimiter)` returns the bytes before a delimiter and consumes it, for a field with no length prefix. A missing delimiter is `error.UnexpectedEof`, and the cursor does not move.

## [0.4.0] - 2026-11-12

### Added

- `posix.OptionalFd`: an optional POSIX descriptor in four bytes. `none` stores `-1`, and `get` is explicitly inlined. The value carries no ownership.
- Compact time values provide `fromNanosecondsComptime`, `fromMicrosecondsComptime`, `fromMillisecondsComptime`, and `fromSecondsComptime`. These return plain values and reject out-of-range values at compile time. Optional values expose the same constructors without a sentinel or `try` step.
- `time.Duration` and `time.Timestamp`: nonnegative nanosecond values in eight bytes, with checked arithmetic and lossless conversion to the wider std values.
- `time.OptionalDuration` and `time.OptionalTimestamp`: eight-byte optional values. `none` uses the highest `u64` value without a separate tag.

## [0.3.0] - 2026-11-02

### Changed

- stdx builds with Zig 0.16 and 0.17. `minimum_zig_version` stays `0.16.0`,
  and CI runs the Debug, ReleaseSafe, and ReleaseFast suites on both.

## [0.2.1] - 2026-11-01

### Fixed

- `BoundedWriter`: grow the buffer with the same super-linear growth as
  `ArrayList`, clamped to `limit`, instead of to the exact size of each write.
  Byte-at-a-time writes no longer reallocate and copy the whole buffer per
  byte.
- `BoundedWriter`: a `writeSplat` call with a splat count of zero drops the
  final pattern as specified and no longer copies it into the buffer first.

## [0.2.0] - 2026-10-31

### Added

- `heap.Bump(.{ ... })`: a single-threaded bump arena over chunks from a
  child allocator, with the chunk sizes fixed at comptime. `allocator()` hands
  out an `Allocator` with no atomics, `free` is a no-op, and `deinit` releases
  every chunk. `reset(.retain_capacity)` keeps the chunks for the next job, and
  a request above `max_chunk` gets a chunk of its own size. The type's `State`
  holds only the chunk list and the cursor, for a struct that stores an arena
  and gets copied.
- `jsonc`: read JSON with `//` and `/* */` comments and a trailing comma.
  `scrub` and `scrubInPlace` blank the comments and the comma to spaces and
  keep every byte offset, so `std.json` parses the copy and reports the
  caller's line and column. `parseFromSlice` returns a value that owns the
  scrubbed copy.
- `dotenv.parse`: a `.env` parser with one documented grammar. Keys match
  `[A-Za-z_][A-Za-z0-9_]*`, an `export` prefix is accepted, and comments and
  the three quoting forms follow one set of rules. Key and value slices are
  borrowed from the caller's source, except the escape bytes of a
  double-quoted value, which go into a caller-owned scratch buffer. A bad line
  returns `Error` and fills the `Diagnostics` the caller passed; `lineText`
  returns that line. Duplicate keys are kept in order and `Doc.get` returns the
  last. No variable expansion.

- `lru.Custom`, `lru.Auto`, and `lru.String`: a fixed-capacity LRU cache.
  `get` and `peek`; `put` returns the replaced value or the evicted entry;
  `remove`, `popLru`, `popMru`, an iterator, and `clear`. No allocator and no
  eviction callback.

- `fmt.parseBool`: the boolean spellings of Go's `strconv.ParseBool` (`1`,
  `t`, `T`, `TRUE`, `true`, `True`, and the false set). Returns null for
  anything else.

- `sort.radix`: a stable LSD radix sort for signed and unsigned integers,
  with a caller-owned scratch slice. `sort.nth` and `sort.select` partition a
  slice around the n-th element with a 3-way quickselect and a depth fallback.

- `once.Cell` and `once.Lazy`: a value set at most once, with `get`,
  `getOrInit`, `getOrTryInit`, `set`, and `take`. `once.SyncCell` and
  `once.SyncLazy` add an atomic fast path and an `Io.Mutex` for the first
  initialization.

- `prefix_map.Map`: a compressed radix tree over byte strings, with `get` and
  `getLongestPrefix`. Build at comptime with `initComptime`, or at runtime with
  `init` and `deinit`. A duplicate key is a compile error at comptime and
  `error.DuplicateKey` at runtime.

- `enums.Open` and `enums.Closed`: turn a comptime list of byte strings into
  an enum, then switch on the tags. `Open` is non-exhaustive with an unnamed
  miss value and an `else` arm. `Closed` adds a named fallback tag and is
  exhaustive. `enums.stringToEnum` matches enum field names like
  `std.meta.stringToEnum`, with fixed-length loads.

- `set.Custom`, `set.Auto`, and `set.String` expose `capacity`, the bound
  every other fixed-capacity container already publishes.

- `btree` and `lru` gain `init`: a value with a default-initialized
  context, beside `empty` (undefined context) and `initContext` (caller's
  context). `priority_queue` keeps `empty` and `initContext`, because its
  usual context is `void`, which has no default to initialize.
  `lru.PutResult.empty` is the result of a put that replaced and evicted
  nothing.

### Changed

- Public structs no longer accept a bare `.{}`. A value type names its
  constructor (`init`, `empty`, `zero`, or `default`) and requires every
  field, so `btree.Iterator`, `slot_ring.Lease`, `stdio.Stream`,
  `time.RateLimit`, `jsonc.Diagnostics`, and `lru.PutResult` lost their
  field defaults. A struct literal must now set every field; use the
  constructor. Options bags (`jsonc.Options`, `dotenv.ParseOptions`) keep
  their defaults, runtime or comptime: a call site overrides one knob and
  leaves the rest.

- `net.Ip4.parse` takes a fixed-window SWAR fast path for canonical dotted
  quads. On a 1M-address random corpus the fast path measured 6.8 ns per
  address against 15.2 ns for the std parser. Results, the error set, and
  non-canonical behavior are unchanged; anything the fast path rejects goes
  through the std parser.
- `dotenv.parse` returns `Error!Doc` instead of a `Result` union with `.doc`
  and `.diagnostic` arms. A failed parse fills a caller-owned `Diagnostics`
  through `ParseOptions.diagnostics`, which gained the column of the offending
  byte. A successful parse leaves that value untouched.

## [0.1.0] - 2026-10-26

The first release. Everything the guide documents ships here.

### Added

- `stdx`: extensions to the Zig 0.16 standard library, as one module with a
  namespace per idea: fixed-capacity containers, a resizable Swiss hash map,
  the ordered `btree`, strict parsing, a forward-only `wire` format, base32,
  IPv4 and CIDR prefixes, UUIDs, timekeeping, a caller-driven timer set, an
  MPSC log ring, and the small pieces (`BoundedWriter`, `hash.RapidHash`, the
  heap pools, `mem` byte values, secure random, and buffered stdio).
- `btree`: an ordered map. `btree.Auto` takes integer keys, `btree.String`
  takes `[]const u8` keys, and `btree.Custom` takes any key type with a
  comparison context. Iteration is in key order. `lockPointers` makes an
  insertion or removal that invalidates a held pointer assert in Debug and
  ReleaseSafe.
- `wire.Reader(.big)` and `wire.Reader(.little)`: forward-only decoding of
  caller-owned bytes, the inverse of `wire.Writer`, with checked and `assume`
  forms.
- `time.writeRfc3339`: UTC RFC 3339 text with the fractional width fixed at
  comptime, from `.seconds` through `.nanoseconds`.
- `net.HostPort.parse`: split `host`, `host:port`, `[host]`, and `[host]:port`
  config text with a default port.
- `bit_set.Scratch(capacity)`: a fixed-capacity bitset for reused workspaces;
  reset clears only the validity map.
- `heap.SizeClassPool`: a fallible byte pool over caller-owned storage, with
  per-class live accounting.
