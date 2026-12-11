# ct against Zig master's timing_safe

Checked 2026-12-11 on Zig 0.17.1, against
<https://codeberg.org/ziglang/zig/src/branch/master/lib/std/crypto/timing_safe.zig>.
The file is 664 lines on master and 281 lines in 0.17.1, so the public
constant-time layer is unreleased.

## What master adds

`valueBarrier`, `mask`, `signMask`, `Choice.fromBool`, `select`,
`conditionalSwap`, `lessThan`, `greaterThan`, a branchless `compare`, and
`eql`/`isZero` extended to integers, vectors, and runtime slices. `eql`,
`lessThan`, and `isZero` still return `bool`; `select` and `conditionalSwap`
take a `Choice`, not a mask.

Implementation is selected by `std.options.side_channels_mitigations`:
`.none` compiles `Plain` (plain `if`, `mem.eql`, `mem.order`), and the default
`.medium` compiles `Protected`.

## Why the surface differs

- The predicates return a mask. `std.crypto.timing_safe.eql` returns a bool,
  and combining two bools goes through `and` (short-circuit) or a second
  conversion. A mask composes with `&` and `|` before any branch.
- `select` and `swap` take the mask directly. `Choice` is a newtype with no
  operator overloading; every combined condition costs a `Choice.fromBool`
  call. The issue chose plain integers for that reason.
- The barrier is always applied. `side_channels_mitigations = .none` removes
  it in std; a silent opt-out is the failure mode this module exists to avoid.
- `lookup` and `selectBytes` have no std counterpart. `select` on master is an
  integer or a fixed array, not a runtime slice.

## What was taken

`valueBarrier`'s body, adapted to integers and the always-on policy, in
`src/ct.zig`. Attribution in `THIRD_PARTY.md`. It is strictly better than the
first version for a value wider than a machine word because it barriers each
word in a register instead of taking the address.

Measured on 0.17.1, ReleaseFast, a `u128` select:

| Target  | Original `barrier`                                      | Master `valueBarrier`              |
| ------- | ------------------------------------------------------- | ---------------------------------- |
| aarch64 | `sub sp, sp, #64`; both words stored and reloaded       | both words in registers, no stack  |
| x86_64  | two words written to `[rbp-8]`/`[rbp-16]` and reloaded  | both words in registers, no stack  |

The register asm compiles on wasm32 and spills to memory there. SPIR-V has no
register to name, so it returns the value unchanged, which is master's
carve-out.

## Naming

`valueBarrier` is aligned with master. The function has the same meaning and
will forward to `std.crypto.timing_safe.valueBarrier` when the minimum Zig
version provides it.

`eq`, `ne`, `lt`, `isZero`, and `isNonZero` stay different on purpose. Master
spells the corresponding predicates `eql`, `lessThan`, and `isZero`, and all
three return `bool`. Reusing those names for mask-returning functions would
make the return type a trap. `ct_eq` and `ct_lt` are the field spellings, and
`ct.eq(mask)` reads as the operator the module implements.

`swap` stays. Master calls it `conditionalSwap`; in `ct` the mask parameter
already states the condition, and there is no unconditional swap to confuse it
with.

## When 0.18 lands

Forward `valueBarrier` to `std.crypto.timing_safe.valueBarrier`. Keep the
mask-first predicates, `selectBytes`, and `lookup`: std still has no mask
return, no slice select, and no masked table read. Revisit only if std grows a
mask-returning comparison or a mask-taking select, which would make the layer
a thin re-export.
