# IDEAS

Parking lot for stdx candidates. The bar (AGENTS.md): std genuinely
lacks it, general purpose, pasted in ≥2 projects. An idea leaves this
file when it ships or dies.

## Queues

The one family std has nothing for — verified against 0.16: `std`
has priority queues and nothing concurrent.

### MPSC slot ring — SHIPPED as `slot_ring.Mpsc` (2026-10-15)

Landed beyond the port: Vyukov per-slot stamps replace the originals'
fetchAdd+written-word core (a stamp = lap<<32|len is the lease, the
commit, and the release in one word — the originals could hand the same
physical slot to two producers and torn-read a lapped consumer); the
claim is a CAS so a refused claim burns no position; `on_full` is a
comptime policy (.drop_new, .drop_oldest with CAS-before-copy reads —
the two-reviewer consensus, crossbeam pop verbatim); the wake is a
comptime flavor (.none/.eventfd/.futex), and the eventfd poke is gated
on an armed waiter bit (zero syscalls disarmed, ~19ns RMW). Twelve-13ns
round trip, asm-diffed stable across every change; perf stat counters;
44 tests + Smith fuzzers + seeded chaos hammers; two clean 5M soaks.
Integration into handoff (.eventfd, main's poll loop) and exosphere
(.futex, dedicated consumer thread) landed clean on 2026-10-15 —
both consumers integrated without stdx changes, which was the port's
acceptance test.

`AtomicRingBuffer` in exosphere (`src/AtomicRingBuffer.zig`, 633
lines, std-only in that copy), pasted in psbouncer and the red-team
harness. The strongest ≥2-projects case in the package.

Shape: fixed slot array, power of two. Producers acquire a slot by
atomic fetchAdd on a monotonically increasing head, write into the
slot (which hands out an `Io.Writer`), commit with a release store
of the length into the slot's `written` word. One consumer reads
sequentially by slot index, clears slots with release stores. The
wake protocol carries an armed-waiter bit inside the wake generation
word itself — the Linux futex waiter-bit pattern, so wakes cannot be
lost. Hot state gets its own cache-line-aligned struct.

Open questions:

- Allocator retention: the slot array is allocated once at `init`;
  the slab precedent says pass the allocator per call instead.
- Io coupling: futex wait/wake lives behind `Io` in 0.16; the
  exosphere ring takes the caller's `Io.Threaded` at init.
- Naming and home: a queue package with flavors, or one file named
  for the type.

### SPSC ring — design when needed

Single-producer ring with no atomic slot allocation at all (the one
producer owns the head); acquire/release fences only. The MPSC ring
degenerates to this with one producer, but a dedicated SPSC is
faster. No pasted user yet — design it when something needs it.

### MPMC — not yet

Vyukov's bounded MPMC array. Real work, no user. Parked.

## pages — SHIPPED as `pages` (from handoff)

The strongest handoff bring-in: `allocator`/`size`/`reserve`/
`unreserve`/`whole`/`release`, exactly the "low-level primitives Zig
is missing" framing. Four general contracts: page-exact geometry
(no heap header offset, pages share no tenants), lifetime past cleanup
(no state to deinit behind a detached thread), a free that returns pages
(munmap hands a scratch page back; arena frees do nothing non-LIFO),
and ceiling-scale untouched reservation (no allocator undefined-fill
touching a slot-space-sized mapping wholesale). Tests already generic:
4-page block, edge bytes preserved, zero-refill. Composes with
heap.SlabAllocator (page-backed slab story).

Porting: strip the D13/D20/D38/D43/D44 and handoff-specific references
(watchdog, log ring, sink, Server) — state the four contracts in stdx
terms. `release` is raw `linux.madvise(MADV.DONTNEED)` — Linux-only
as written; the portability pass time got: the comptime platform
guard, plus a macOS verification of MADV_DONTNEED's zero-refill
semantics on anonymous memory (Darwin's man page wording needs
checking; if Darwin does not guarantee zero-fill, the doc must say
what it does guarantee per-OS).

## RateLimit — SHIPPED as `time.RateLimit` (from handoff)

`admit(now: Io.Timestamp) ?u32`: null = hold the line, a count = log
it with the lines held back since the last. ~40 lines, saturation
tested (u32 saturating, i64 interval math). Every long-running process
logs recurring conditions; the smallest genuine win. Home: next to
time — `src/time/rate_limit.zig`, re-exported from time.zig; the
`Io.Timestamp` parameter composes with `time.now(.awake)` and
`CachedClock` samples directly. `interval_ms: i64` default 1000,
next_ms/suppressed fields — file-as-a-struct, nearly as-is.

## Set — SHIPPED as `set`

`V = void` works in both maps today; what's missing is set
vocabulary and algebra. Thin wrapper composing
bounded_array_hash_map (the bloom precedent), in-place algebra
needs no allocation: `intersect(other)`, `unite(other)`,
`subtract(other)` — iterate self, contains-check against other.
Queries: `subsetOf` / `supersetOf` / `disjointWith`.
`set.Custom/Auto/String` family shape over the map's primitives.

## Static map — SHIPPED as `static_map`

std covers strings (`StaticStringMap(V)` — `initComptime`, length-
bucketed, comptime-generated, zero runtime init; `StaticStringMap(void)`

- `has` IS the static string set — don't build it) and dense enums
  (`EnumMap`); sparse non-string keys (opcode tables, protocol
  constants) have nothing. The stdx version: a comptime instantiation
  of the bounded map's own Robin Hood probe logic — the table built at
  comptime from a literal, immutable, in `.rodata`, zero init. Same
  algorithm, built during compilation — the StaticBitSet pattern bloom
  already composes with.

## BTree — SHIPPED as `btree` (2026-10-25)

Zig 0.16 has no ordered map that owns its nodes: `std.Treap` takes a
caller-allocated node per element and chases pointers, and neither map
family orders. `btree` is the sorted-iteration and range container.

Ported from the design in "bbtree: fastest ordered map" (Xiangpeng Hao, 2026) to a Zig layout: 15-key nodes, a dense array of window words in
front of the keys so one vector compare and a popcount answer "how many
keys are smaller", and per-node prefix stripping from the fences. The
map keeps its smallest and largest keys as the outer fences, so the
spines strip too; a key outside that range widens the fences before the
search. Ties compare real keys from the byte after the window
(`compareFrom`), and `[]const u8` keys compare eight bytes at a time
instead of calling `memcmp`.

Measured on launchpad (aarch64, ReleaseFast), 1M u64 entries, 4096
probes: get 50 ns, miss 39 ns. Sorted array + binary search: 35 and 38.
`std.AutoHashMap`: 6 and 2.3. Build (20k inserts): 80 ns/insert versus
34 for the hash map. Scan of 1M: 3.8 ns/entry, level with the hash map.
200K 40-byte string keys: 102 ns per hit and 71 per miss, against 309
and 318 for sorting the keys and binary searching them. Memory: 30.7
bytes/entry for u64 keys against 53.5 for `std.AutoHashMap`.

The first string miss numbers were a benchmark bug, not a result: every
miss key sorted past the stored range, so all 4096 probes walked one
path and the number measured that hot path (88 ns, against 309 for the
hit). With near misses the array is symmetric, and the tree is still
faster on a miss than a hit because a miss usually ends without the
leaf's full key compare or the value read.

Growing and owning entries means a returned pointer can dangle. The map
carries the std `pointer_stability` guard: `lockPointers` takes a shared
borrow, and every mutator asserts nobody holds one. Zig 0.16's
`std.debug.SafetyLock` is exclusive, so `src/stability.zig` vendors the
shared form from master (see THIRD_PARTY.md); `swiss` and
`bounded_array_hash_map` hand out pointers from storage that relocates
too, and are the next two candidates for it.

Against `swiss.Auto`, the fastest unordered map in the package, on the
same 1M u64 workload: 6.2 ns per hit and 1.9 ns per miss, so 8x and 20x
faster than `btree` at 50 ns and 39 ns. On 200K 40-byte strings, 11.7 ns
per hit against 102. Build is closer than lookups suggest (39 ns per
insert against 80), and `btree` scans faster (3.8 vs 4.15 ns per entry)
because a leaf is contiguous while a Swiss table skips. That gap is the
price of order: a hash map compares one key per lookup, a B+tree
compares one per level.

Why the static array stays ahead on integers at 1M: binary search's
first dozen probes are the same lines for every query, so they stay
resident, while every tree level costs two lines (windows, then the
child or entry) and a query descends into a different subtree each
time. Measured, perf: 9.3 cache misses per probe for the tree against
5.7 for the array at 1M (53 against 36 ns), and 13.4 against 7.9 at
10M (70 against 64 ns), where the gap narrows to 1.09x as the array
stops being able to keep its top levels resident. Node counts at 1M:
depth 5, 95k leaves at 10.5 average fill, 9.7k internal nodes.

Layout, from matching bbtree's node shape (2026-10-25): internal nodes
now carry no key array. A child's own `low` key is the separator to its
left, so an internal node is a header, one key, windows and edges, 176
bytes at 15 keys against 416 before, and an edge is a tagged 8-byte
pointer instead of a tagged union. Node size became a per-context knob:
15 keys for integers, 31 for byte strings, where 31 is 22% faster (81 ns
against 102 for a string hit) because the tree drops a level. The lean
internals alone bought nothing measurable (u64 hit 53 against 52, inside
noise): a level costs two cache lines either way, so what pays is fewer
levels, not smaller nodes.

Where the remaining hit gap was (perf, per lookup, 1M u64): theirs 328
instructions, 5.9 cache misses, 128 cycles; ours 268, 10.5 and 174. We
executed fewer instructions and took more misses, so the gap was depth:
our tree was 6 levels at 1M, theirs 4 or 5. But buying a level back
failed every way we tried (max 31 at 63.9 ns, 8-lane chunks at 66.8,
exact-lane vectors at 160) because of one thing the disassembly showed:
a 16-lane u16 compare lowered to eight `cmhi.4s` plus uzp1/ext/zip1
shuffles into `addv`, about 22 instructions on a serial chain, where
NEON has a native 8-lane u16 compare.

Porting bbtree's count (its D56) fixed it, and it is in THIRD_PARTY.md
under MIT: compare a register at a time, subtract all-ones lanes into a
counter of the lanes' own width, and add the lanes up once at the end.
The chunk is `std.simd.suggestVectorLength`, 16 u16 lanes on an SVE core
and 8 on plain NEON.

`std.simd.countTrues` is the same idea and not the same code: it
accumulates in `VectorCount`, which is `u4` for sixteen lanes, and LLVM
pays for a `@Vector(16, u4)` — measured 330 instructions a lookup
against 258, 63.7 ns against 42.0. The counters stay in the lanes' own
width, which is why this is hand-rolled. At max 15 it cut a lookup from 268 to 234
instructions and 53.4 to 49.1 ns; with the level cheaper, max 31 finally
paid: 41.0/39.5 on u64 and 70.4/59.2 on 200K strings, against their
39.3/39.0 and 64.7/60.2. Misses are at parity, string misses ahead, and
hits are 4% (integers) and 9% (strings) behind. 31 is now the default
node size for both key types; 47 and 63 measured worse.

The lesson: against a static sorted array the tree wins only where a
comparison reads the heap (strings), and elsewhere it is within 1.4x
while supporting inserts, removals, and ordered iteration. Node width 2
is right for integers and 4 for byte strings; 8 costs a cache line per
node and loses. A concurrent version (version locks, a node free list)
is not built.

## Timer set — SHIPPED as `timers` (2026-10-16)

Go's `time.Timer`/`Ticker`/`AfterFunc` mirrored onto Zig without
goroutines, backed by `std.Treap` (intrusive caller-owned entries,
cancel by node, `getMin` for the sleep-until query, equal deadlines
tie-broken by a monotone seq so ties fire in arm order). The libxev
steals: typed inlined callbacks (the wrapper derives the record type
from the callback's first parameter and does the `@fieldParentPtr`
recovery; one function-pointer indirection per fire, verified by
disassembly) and `Action = enum { disarm, rearm }` — the callback
decides the ticker's re-arm and can let it die from inside. Ember's
adversarial round caught two blockers before landing: the
self-rearm-plus-returned-.rearm double-insert (ReleaseFast hung the
loop forever; fixed with the pre-callback hoist of the fired anchor
and the conditional re-arm — the callback's own arm wins) and the
zero-period ticker (one `expire` call = 10M fires, a spin forever;
Go panics on `NewTicker(0)`, we assert). Single-threaded by design:
one loop owns the set.

Not the clock — that's `std.Io.Timestamp`. Not per-op deadlines —
that's `Io.Timeout`, which every std wait already takes. The missing
piece is a collection: insert N deadlines, cancel by handle, pop
expired as the clock advances. Go's runtime carries one internally;
the red-team harness `timer_set` is 18K lines welded to xev. A stdx
version is a pure data structure over `Io.Timestamp` values — the
caller drives ticks from whatever owns the clock. Design from
scratch.

## InternPool — Go `unique` (1.23)

Go added `unique.Handle[T]` for hash-consing: intern a value,
compare handles by identity. The red-team harness has one (fastmem
and tracy coupled). Exosphere's refcounting/unique-ing may not be
general enough to extract — look before deciding.

## Smaller

- Read-cursor buffer: pos+len over caller storage (the harness
  `IoBuffer` shape), `buffer.Slice`'s cousin. Mechanical port when
  wanted.
- base32: SHIPPED as `base32` (2026-10-15) — generalized fixed-shape
  Crockford codec over any positive multiple-of-5 byte count,
  lowercase-only both directions, decode-is-the-validation (#4).
- Ip6 variant of net: open, deliberately deferred.
- Compile-fail test steps for the `@compileError` paths (build
  test infra, not a data structure).

## memchr (the Rust crate) — split verdict

Checked against 0.16: std's `findScalarPos` is already vectorized for
int/float elements (the block-loop `@Vector` pattern), so the crate's
headliners are half covered.

- memrchr: real gap — std's `findScalarLast` is a scalar backwards
  loop. Same std pattern as `trimEnd`/`lastIndexOfNonZero`: forward
  vectorized, backwards forgotten. A vectorized memrchr is
  `lastIndexOfNonZero` with the predicate generalized to
  equals-this-byte. mem-sized.
- memchr2/memchr3 (first of 2-3 alternative bytes, the parser-delimiter
  workhorse): verified gap — std's `findAnyPos` is a nested scalar
  loop, O(n·k). The general vectorization: per block, one broadcast
  compare per alternative, OR the masks — works for any k, not just
  2-3; the crate special-cases 2-3 because that is what parsers need.
- memmem (substring search, SIMD prefilters, Two-Way fallback):
  fastmem-shaped — arch-named impls, thin dispatch, the bench/asm
  infrastructure fastmem already has. Belongs beside memcpy/memset,
  not in mem.

License check if ported: BurntSushi's memchr is permissive dual
(verify the exact pair before transcribing any constants).

## Allocators (checked)

std 0.16 covers the C canon already: `DebugAllocator` (GPA —
malloc-with-debugging), `ArenaAllocator` (region), `FixedBufferAllocator`
(bump over caller storage), `PageAllocator`, `MemoryPool` (fixed-T
pools), and `SmpAllocator` — the important one: tcmalloc-shaped, so
the fast-general-purpose lane is std's, not ours. heap.SlabAllocator
builds on the pools.

Genuine C-classic gaps, zero users — bench-idea parking only:

- TLSF: two-level segregated fit, O(1) alloc/free with fragmentation
  bounds — the embedded/console allocator.
- Buddy: power-of-two split/merge — kernel-shaped.

From our repos:

- handoff `SlotStack` (LIFO free-index stack): clean and tested, but
  `seed`/`retainBelow` are connection-table vocabulary (D42/D43).
  The generalizable core is the pool-bookkeeping primitive slotmap
  wants — revisit with slotmap, not a port now.
- handoff `Slab` is a different concept entirely (page-backed per-slot
  kernel mappings), not a divergent copy of heap.SlabAllocator — no
  rot to converge.

## Swiss hash map — SHIPPED, measured slower than the incumbent

`swiss.Custom`/`Auto` landed: Abseil's control-byte encoding,
comptime group width, triangular probes with mirrored control bytes,
always-tombstone removal, Abseil's swap-and-repeat compaction,
differential anchors vs std. But the bench this entry demanded
measured the opposite of the pitch: at 83% load, u64 and 32-byte
keys, `bounded_array_hash_map.Auto` wins — hit 2.39 vs 2.76 ns, miss
1.59 vs 2.00 ns (u64), same ratios at 32-byte keys. Structural:
robin's index header carries a 64-bit hash fingerprint per slot, so
probes promote to key compares ~never; swiss's 7-bit H2 promotes on
~1/128 candidates and SIMD screening of 16 lanes does not pay for
it. The niches that remain: slot-order iteration (not insertion
order), no per-entry hash storage (less memory), and workloads not
yet measured. Do not assume swiss is the fast one.

std has no SwissTables anywhere (verified): std.hash_map is
tombstone-based open addressing with per-slot fingerprint metadata;
std.array_hash_map is the Robin Hood we just shipped bounded.

The design: control groups (7 bits of hash + state tag per byte),
SIMD byte-match screens a whole group per probe step, tombstone
deletion kept cheap by the same walk. References to pull from:

- hashbrown (Rust std's map — the Group/ctrl SIMD core)
- Go 1.24's runtime swiss map (runtime/internal/swiss — its
  8-byte groups and the reasons for half-size)
- Abseil flat_hash_map (the original — growth and probe policy)

Two variants, both worth having:

- Bounded (the bounded_array_hash_map.Auto sibling): fixed capacity — but
  Swiss has no distance field, so backward-shift deletion is
  impossible and tombstones would rot a never-rehashed table; the
  bounded variant needs in-place rebuild-on-tombstone-threshold.
  That rebuild policy is the genuinely new design work.
- Resizable (unmanaged, allocator-per-call, the std.hash_map
  sibling).

The bar before shipping: differential anchors vs std (behavioral)
and a probe-bound bench vs array_hash_map.Auto (performance) —
group screening has to beat the Robin Hood walks we already have,
measured, not assumed. Composes with the repo's existing SIMD
idioms — the compare-and-find-bits pattern already shipped in mem
three times.

## Bloom filter — SHIPPED as `bloom`

Needed before (real user, predates stdx). Nothing in std (verified
against the container surface audit). The heapless family's purest
member: fixed capacity, allocation-free, and the best comptime
showcase in the pile — optimal-parameter math (`m =
-n·ln p/(ln 2)^2`, `k = (m/n)·ln 2`) computed at comptime from
`Bloom(T, expected_items, false_positive_rate)`, storage an
embedded `std.StaticBitSet(m)` (std composition, not a hand-rolled
bit array). Double hashing (Kirsch–Mitzenmacher: index_i =
h1 + i·h2) for k probes from two hash halves — one Wyhash call,
split. API: `add`, `contains`, `clear`, `count`, comptime `p`
surfaced as a constant. Probabilistic contract documented: no
false negatives, `p` false positives at capacity.

## rapidhash — SHIPPED as stdx.hash.RapidHash

The current fast non-crypto general-purpose hash (wyhash lineage,
SMHasher-verified) — the one projects adopt over xxhash3 when
hash throughput matters. std's default is `std.hash.Wyhash`, and
`AutoContext` hashes everything through it, so the comparison
baseline is in-tree: bench-first — a port must beat Wyhash on the
probe-bound workloads (the swiss maps above are exactly that
consumer) before it earns a hashx module. Verify the upstream
license before porting any constants.

## SlabArena — malloc over a fixed region (memcached's model)

The sharpened spec: a general-purpose `mem.Allocator`-shaped allocator
working entirely from a caller-owned region — "here is `[100MB]u8`,
work with this space." No OS reclamation ever: the economy is closed,
pages move between size classes only, insight comes from exposed
metrics instead. This is memcached's actual model, minus its object
semantics.

Verified shape:

- Class ladder generated at init, runtime not comptime: `chunk =
  base × factor^i` (base ~64, factor ~1.25) up to page/2, then
  single-chunk pages; oversize → honest `error.OutOfMemory`. Kills
  the comptime-tier granularity complaint against heap.SlabAllocator.
- Per-page free lists threaded through free chunks; per-page live
  counts; page becomes reclaimable at count zero. No per-chunk
  headers needed for routing — Zig's typed `free` hands back size and
  alignment; `page_id` from address math (the SlotSpace trick).
- Self-hosted tables: the page table lives in the first pages of the
  region. Zero external state, no retained allocator, no deinit story.
- Alignment manufactured, not inherited: comptime alignment param,
  strides rounded to it, storage declared `align(N)` — the
  buffer.Array aligned pattern at allocator scale. Page size a comptime
  param (power-of-two stride over the array).

The fork, stated:

- vtable face is non-moving — the mem.Allocator contract promises
  stable addresses, so evacuation can never happen through it.
  Empty-page reclaim only; the slab trap (immortal sprinkled items
  pinning pages) accepted.
- engine face owns the mover, memcached 2009 inheritance: drain a
  sparse page (free-list walk → bitmap, complement is live), evacuate
  same-class destinations (plain memcpy — every chunk in a page is
  the same size), caller move-hook fixes pointers. The cache engine
  cooperates; the vtable cannot.

Open: mover or empty-pages-only (does the use case churn or
accumulate immortals?); thread model (single-owner first is a very
different cut); metrics surface shape. First cut without the mover is
a few hundred lines in patterns this repo has already shipped.

## testingx — checked off, rejected

std.testing 0.16 already covers the would-be pitch: `tmpDir`, string
diffing inside `expectEqualSlices` (`BytesDiffer`),
`checkAllAllocationFailures` (fault-injection testing, better than
Go's), `Smith` structured fuzz input, and mock `Io.Reader` doubles with
call recording.

The one real gap was benchmarks — no `std.bench` — and that home is
already taken: github.com/mattrobenolt/zig-benchmark (the fastmem
precedent: specialist packages stay separate, stdx stays thin).

testify: rejected — its assert/require split exists because Go's
helpers don't return errors; Zig's `try` is `require`. The mock/suite
machinery fights the inline-test idiom.

## From the Rust ecosystem

Rust's std is thin by design, so the crate ecosystem is a decade's
worth of evidence about what a std lacks. The extraction bar still
applies at port time — most of these have no user in our repos yet.

### Channel family beyond MPSC (tokio)

Once the MPSC slot ring lands, the reference set is tokio's:

- oneshot: single-use, single-value, completes once. The natural
  sibling — every handshake/result-wait shape is a oneshot.
- broadcast: fan-out to many consumers, each with its own cursor;
  slow consumers skip rather than block. The notification pattern
  Go's runtime uses internally.
- watch: single latest value plus change notification — a condvar
  with content. Setters never block, laggards converge.
- crossbeam's ArrayQueue/SegQueue: the parked MPMC, bounded and
  unbounded, Vyukov's flavors.

### once_cell (the sneaky one)

Zig 0.16 removed `std.once` outright. `OnceCell` — set once, read
many — and `Lazy` — init on first use — have no std story at all,
and once_cell is one of the most-downloaded crates in Rust. Design
question: plain single-threaded cells vs thread-safe versions
over `Io.Event`.

### slotmap — generational arena

Key = slot index plus generation, so freed handles can't alias live
ones (no ABA). Fixed capacity, no allocation, fits stdx DNA — and
the style guide already blesses generations as deliberate
wraparound semantics. The games/entity world runs on these.

### Chase-Lev work-stealing deque (crossbeam-deque)

Each worker owns a deque and steals from others' tails — the
worker-pool shape (the red-team harness `worker.zig` is this
shape). Design-heavy, no user yet.

### heapless — fixed-capacity everything

The crate closest to stdx's DNA: fixed-capacity, allocation-free
containers. Status after the std-overlap audit:

- Deque: ABSORBED BY STD — `std.Deque` with `initBuffer` (caller
  storage) plus `pushFrontBounded`/`pushBackBounded` is the whole
  fixed-capacity deque. Do not build a copy.
- BinaryHeap: SHIPPED as `priority_queue.Custom` — std.PriorityQueue's
  exact surface (Order comparator + context, pop/popIndex/update,
  storage-order iterator) with the capacity comptime and the array
  embedded; `NoSpaceLeft` on full. Differential anchors against
  std.PriorityQueue drain identically, min and max comparators.
- IndexMap/IndexSet: SHIPPED as `array_hash_map.Auto` (auto
  context) and `array_hash_map.Custom` (custom context) — a
  faithful Robin Hood port of std.ArrayHashMap: same index-slot
  layout, backward-shift deletion, ordered/swap entry compaction,
  insertion-order iteration; `V = void` covers the set. Differential
  anchors run identical op sequences against std's and assert
  equivalence after every step.

## Codecs

### base64 — SHIPPED (2026-11-12)

std has it and it is scalar: a `u128` read, 16 shifted table lookups per
12 bytes. The shipped module keeps std's four RFC 4648 codecs as comptime
values and adds aarch64 kernels built out of `ld3`/`st4` (the 3-in/4-out
interleave as an addressing mode), a 64-byte `tbl` alphabet permute, and
on decode a saturating subtract into a second `tbx` table split at
character 63.

Measured on neoverse_v3, 64 KiB, against `std.base64`: encode 4284 ns
vs 33530 (7.8x), decode 7740 ns vs 25798 (3.3x). memcpy of the same
64 KiB is 687 ns, so encode runs at 16% of a memory copy and decode at
9%.

Rejected, with the measurements that rejected them:

- 16-entry offset table for the encode translation (`uqsub`, `cmgt`,
  `sub`, `tbl1`, `add`) instead of the 64-byte permute: 12.1 GB/s
  against 15.6. A four-register `tbl` is cheaper than five ordinary ops
  on this core.
- Unrolling the encode loop by 2 or 4: no change. It has no reducing
  branch to amortize.
- A 12-byte-window encoder (plain `ldr` at 12-byte strides, two constant
  `tbl1` gathers, per-lane variable shifts) that avoids `ld3` and `st4`
  entirely: more instructions than it saves. `ld3` and `st4` are cheap in
  throughput even though they are slow by latency.
- Unrolling the decode loop by 4 did help, 8.25 us to 7.74 us, and
  shipped. The validity test ends in a vector reduction and a branch,
  which is dead time per block.

x86-64 landed the same day, specialised by target CPU rather than by a
CPUID probe (Matt's call: "I don't want runtime dispatching on CPUID").
`-Dcpu` or a native build decides; there is no indirect call.

- AVX-512 VBMI (`x86_64_v4`, icelake/server): `vpermb` + `vpmultishiftqb`
  - `vpermb` encode 48 bytes to 64 characters in three instructions, and
    `vpermt2b` is a 128-entry decode table in one. Six instructions per
    decode block.
- AVX2 (`x86_64_v3`, haswell): 24 bytes to 32 characters, one `vpshufb`
  for the in-lane reshuffle, `vpmulhuw`/`vpmullw` to pack the fields, and
  a 16-entry offset table for the alphabet. Decode uses Muła's nibble
  classifier.
- Baseline x86-64 still hands the whole job to std. A hand-written scalar
  loop measured 12% faster than std on encode and 36% slower on decode,
  because std pre-shifts four 256-entry `u32` tables and writes three
  bytes with one `u32` store. 4 KiB of tables to match was not worth it.

The AVX2 tables are generated at comptime from the alphabet, not copied:
MUła's published constants are standard-alphabet-only, and aklomp's SIMD
paths are too. The classifier clearing bits per high nibble works for any
alphabet, and one character per alphabet (the one that shares a high
nibble with letters: `/` for standard, `_` for url-safe) takes an
explicit correction. The AVX-512 tables need nothing clever: `vpermt2b`
indexes 128 entries, so the table is the character space.

Verification, since this box is aarch64: qemu-user (11.1) emulates AVX2
but not AVX-512, so `zig test -target x86_64-linux-musl -mcpu=haswell`
run under `qemu-x86_64 -cpu Haswell` is the correctness gate for every
x86 path that can be executed, including all four alphabets and the
error classification. The AVX-512 kernels cannot run anywhere we have,
so their constants and the instruction semantics are checked by a
portable model in the test suite (one test per direction, run on
aarch64), and the operand order was taken from LLVM's own output for the
same intrinsics through `zig cc -S -masm=att`. Before anyone relies on
the AVX-512 path, run the suite once on Sapphire Rapids or Icelake.

The one thing that gate could not reach was AVX-512, until CI answered
it: the first CI run on the x86 path failed inside `encodeBlocksAvx512`,
which is only compiled if the target CPU has VBMI. The `ubuntu-26.04`
pool handed out AVX-512 hardware on the first try, so CI is the machine
we were going to go looking for.

The failure was not the CPU. Zig's self-hosted x86-64 backend is the
default for a Debug build, and it rejects any vector register in inline
assembly, 256-bit included:

    zig build-obj -O Debug -target x86_64-linux -mcpu=icelake_server   -> invalid constraint: '=v'
    zig build-obj -O Debug -fllvm ...                                  -> fine

`builtin.zig_backend` is `stage2_x86_64` in that build and `stage2_llvm`
in every other. So the x86 kernels are selected only under LLVM, and our
build passes `use_llvm = true` on the test steps, which puts `-fllvm` on
the command line and keeps the kernels in the Debug lane. A consumer who
builds stdx in Debug on x86-64 without that flag gets std's codec; the
alternative was a compile error they could not read.

Open: qemu-user is not in the devshell, so that check is a copy-pasted
command. Putting `qemu` in the devshell and adding `just test-x86` would
make it repeatable; it is a flake-shape change, so it waits on Matt.

## log — proposed 2026-11-24 (from handoff and exosphere)

The one piece of handoff's logging stack that stayed behind. stdx already
holds every part it is built from: `slot_ring.Mpsc` (transport, ported from
exosphere's AtomicRingBuffer), `time.CachedClock` and `time.WallFromAwake`
(the entry timestamp), `stdio` (the sink), `time.RateLimit` (repeated
lines), `pages` (the ring's lifetime). The glue is the only thing copied
twice: handoff `src/log.zig` (835 lines) and exosphere `src/log.zig` (1106
lines). Same levels, same serializer, same drain, already divergent.

The bar reads clean — general purpose (levels, comptime scopes, key/value
fields, JSON and logfmt), pasted in two projects, standalone tests — but
only after the singleton goes. Both copies prove it is the problem: handoff
carries `initForTest`, a BSS `test_ring_buffer`/`test_ring_writer`, and a
"production never does" assert; exosphere carries `use_sync_log`,
`test_discard_writer`, `ensureInit`, `test_initialized`. Every one exists
because the logger owns `var ring` and `var log_level`. stdx has no build
options and no hidden globals; `stdio` is the one singleton and it is a
static writer with nothing to configure.

Shape, one file, value type:

    const Log = stdx.log.Logger(.{
        .format = build_options.log_format, // comptime: the serializer differs
        .trace = build_options.log_trace,   // comptime: trace call sites vanish
        .slot_size = 640,                   // comptime: ring type
        .wake = .eventfd,                   // comptime: ring type
    });
    var log: Log = undefined;               // the app owns the instance

    try log.init(gpa, 128, .{ .sink = &stdio.err.writer(), .level = .info });
    log.info(.server, "listening", .{ .addr = addr }); // producer path
    log.drain();                                      // consumer path
    _ = log.dropped();                                // metrics delta

The timestamp is a threadlocal in the Logger, set by the owning thread once
per tick (`log.setTimestamp(app_clock.timestamp(.cached))`); zero means
never set, and a cold thread reads `time.now(.real)` direct — handoff's
cold-clock rule, with no race and no clock call on the warm path. The scope
moves from the `scoped(.x)` type factory to a comptime parameter on each
method, which removes the free-function surface and keeps tags comptime.

What stays in the apps, as their vocabulary: exosphere's `LogContext` and
`withContext`/`MergedType` field fusion, `events.observe`, `CappedString`,
the metrics counter the drain updates, handoff's process-lifetime pages
choice (the library has `deinit`; a caller can decline it, and handoff's
watchdog can push after cleanup), and the `-Dlog-trace`/`-Dlog-format`
switches, which become the two comptime fields above.

Decisions, with the defaults taken:

- Sink and drain: primitives only (`pollFd`/`armDoorbell`/`disarmDoorbell`/
  `hasUndrained`/`drain`), no spawned consumer thread, no default stderr.
  The app owns its loop, which is both apps' shape today. A turnkey
  `install()` is a follow-on if a third consumer asks.
- `.drop_oldest` is not exposed. It needs a second drain path (`read(buf)`
  with a copied buffer) and no logger has asked for it. `.drop_new` only.
- Invalid UTF-8 in a field becomes U+FFFD instead of std.json's
  integer-array encoding (exosphere #360). Port that, without
  `CappedString`'s length cap — the slot size is the cap.

Layering test, per the org rule: `log` writes through `slot_ring` only, and
a test asserts the bytes of `log.info(...)` equal a hand `acquire`/`commit`
of the same entry. `slot_ring` imports nothing from `log`.

Guide: extend the existing "Logging transport" chapter rather than adding
one. The ring is the primitive; `log` is the layer above it, and the chapter
says when to take the lower one.

### Prototype, same day: the singleton is an instantiation, not erasure

Branch `log` (unmerged) carries `src/log.zig`: `Logger(options)` as proposed,
plus `Singleton(options)`, which returns a namespace holding one `var
instance` and the free functions. That is the whole trick for keeping the
global: Zig instantiates the namespace per distinct `options`, so every app
declares its own concrete singleton type, and nothing is type-erased. Two
call sites with identical options share one instance; the caller never
passes a pointer.

    const log = stdx.log.Singleton(.{ .format = .json });
    pub const std_options: std.Options = .{ .logFn = log.stdLogFn };
    // log.scoped(.server).info("listening", .{ .addr = addr });

Before `Singleton.init` and after `deinit`, both the free functions and the
hook forward to `std.log.defaultLog`: a program that never installs gets
std's output, not silence, and a std.log call at startup cannot vanish. The
free functions drop the fields there, because a format string has no field
names; the hook renders `fmt` into the entry's message, keeping the head of a
long line and appending `...`.

Findings from building it:

- `hasFormatMethod(T)` must be called as `comptime hasFormatMethod(T)`.
  A helper call returns a runtime bool even with comptime arguments, so both
  branches get analyzed and `"{f}"` fails on every non-format field type. The
  original inline `@hasDecl` folded; the extracted helper did not.
- Two `const Self = @This();` in nested type functions are an "ambiguous
  reference", so the scoped wrapper is a file-level
  `ScopedLogger(LoggerType, scope)`, not a nested `Logger.Scoped`.
- The std.log hook needs no lock and cannot deadlock: it enqueues. That is
  the hook's argument over `std.log`'s own synchronous writer.
- `zig build-exe` against `src/root.zig` with `.{ .logFn = log.stdLogFn }`
  runs: scopes survive, `std.log.scoped(.tls).warn` lands as
  `"scope":"tls"`, and the pre-install path prints std's own `info:` lines.

Open: an eventfd poll-loop integration test (handoff is the consumer to
prove it, the unit tests use `.wake = .none`); a multithread hammer through
the serializers; darwin (the module is pruned like `slot_ring`); logfmt
quoting of `"` and newlines inside a field, which handoff and exosphere both
leave raw and this prototype matches byte for byte so a consumer swap does
not change output.

### Settled 2026-12-08: safety-gated Singleton, `stdx.json`, futex wake, and benchmarks

Review and benchmarking on Neoverse-V3 reshaped the branch before merge:

- `Singleton` drops `up: atomic.Value(bool)` and the `std.log.defaultLog`
  fallback. `tracks_init = builtin.mode.runtimeSafety() or builtin.is_test`:
  in non-test ReleaseFast `initialized` is `void` (zero overhead; filtered
  calls match `Logger` at 2.0 ns/op); in Debug/ReleaseSafe uninitialized
  calls panic with the method name; in `builtin.is_test` uninitialized
  producer calls serialize into a stack buffer and discard with no leaks.
- Extracted `src/json.zig` (`writeString`, `writeStringLimited`,
  `writeEscaped`, `writeEscapedLimited`, `comptimeString`, `StringWriter`)
  with `std.simd.suggestVectorLength(u8)` capped at 16 bytes (Neoverse-V3
  suggests 32 via SVE, which regressed short/escaped strings from 65 ns to
  97 ns) and bulk non-ASCII validation through `stdx.utf8.validUpTo`.
  `LogFormatJsonWarm` dropped from 234 ns to 69 ns (matching logfmt at
  67–68 ns); `LogRoundTripJson` dropped from 215 ns to 77 ns.
- Added `Options.trace` comptime gate, `Limited`/`limit` output-byte caps,
  logfmt string escaping through `stdx.json`, `.wake = .futex` consumer
  methods (`waitForData`, `requestShutdown`, `isShutdown`), `slot_size >=
  256` comptime check, eventfd/futex/multithread tests, and guide docs.

Future follow-ups noted by Matt (2026-12-08):

- Runtime-selectable format: `Options.format` is comptime today (one
  serializer compiled in), while `level` changes at runtime. A CLI or
  config-flag consumer that wants `--log-format=json|...` at runtime will
  eventually want either a runtime-format mode or a runtime variant.
- Naming of `.logfmt`: the format is ANSI-colored pretty dev output, not
  plain logfmt. Consider renaming it (for example `.pretty` or `.console`)
  before locking the 1.0 API.

### Settled 2026-12-11: `shell` owns shell text in both directions

Issue #55 asked for shell quoting. The survey found two families: POSIX
single-quote wrapping (Python `shlex.quote`, Rust `shell-escape`, Rust
`shlex`, Git's `sq_quote_buf`) and ANSI-C `$'...'` quoting (direnv's
`BashEscape`, from Haskell's `Text.ShellEscape`). direnv's fish form is a
third: single quotes, `\Xnn` between two quoted runs for control and
non-ASCII bytes.

What shipped:

- `shell.quote(dialect, w, bytes)` writes one word to an `Io.Writer` with no
  allocator. Dialects: `.posix` (Python's safe set, `'\''`), `.bash` (bash and
  zsh, direnv byte for byte), `.fish` (direnv byte for byte). zirenv can drop
  its two escape tables and keep its dispatch.
- `stdx.expand` moved to `stdx.shell.expand`. It is the `$name` and `${name}`
  scan and substitution, and it is unreleased in 0.9.0, so the move costs no
  compatibility. `dotenv.expand` still layers entry precedence on it. One
  module now covers reading a reference and writing a word.
- NUL has no shell representation and is documented, not handled. Fish `PATH`
  splitting stays with the caller: the split is environment policy.

Performance work, all measured on Neoverse-V3 in fast mode:

- Run scanning and bulk copy replaced one writer call per byte.
- A 16-byte vector scan for the copyable run, capped like `json`'s scans
  (SVE's 32-byte suggestion regresses short inputs).
- A direct fill of the writer buffer when it holds the worst case
  (`6 × len + 3`), which removes the per-escape writer calls for the common
  short value.

Results: a 72-byte `.bash` path is 13 ns against 213 ns for the byte-wise port
and 431 ns for zirenv's count-allocate-fill path. A 4 KiB value is 345 ns
against 11.1 µs. The escaped 19-byte value is 23 ns against 47 ns.

Conformance: `docs/slop/shell-quote/` emits 3,394 cases and evaluates them in
dash, bash, zsh, and fish, at command position and as an assignment. All pass.
The research write-up is `docs/slop/shell-quote.md`.

Open: adopt it in zirenv, which is a separate change. PowerShell and tcsh
stay out until a consumer needs them; each one is a table and a corpus.

Same day, `mem.isShellNameByte` moved to `shell.isNameByte`, because the rule
is about shell source, not about `mem`. It shipped in 0.8.0 and zirenv imports
it, so 0.9.0 carries the migration: one imported name. `mem.findWord` and
`mem.tokenizeWords` stay generic and take the class from the caller.
`expand`'s private variable-name class is now `isVariableNameByte`; the dot is
the difference between a name in source text and a variable name.
