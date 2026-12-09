# Duration.parse: Go is the specification

Working notes for `baskingspot/stdx#42`, 2026-12-10. The parser is
`Duration.parse` in `src/time/Duration.zig`.

## What Go does

`src/time/format.go` in Go 1.27.4 is the source:

- `ParseDuration` strips one `-` or `+`, special-cases `"0"`, then loops over
  components.
- Each component is `leadingInt`, an optional `.` and `leadingFraction`, then a
  unit matched in `unitMap`: `ns`, `us`, `µs` (U+00B5), `μs` (U+03BC), `ms`,
  `s`, `m`, `h`.
- A fraction is allowed on **every** component, not only the last. Go's doc
  says "each with optional fraction", and `time_test.go` has
  `{"10.5s4m", 4*Minute + 10*Second + 500*Millisecond}`. The issue's "fraction
  allowed on the last component" is wrong; the parser follows Go.
- The fraction is `uint64(float64(f) * (float64(unit) / scale))`. Integer parts
  and the running total are capped at `1<<63`, Go's `int64` nanosecond range.
- Go's own test tables are `parseDurationTests` and
  `parseDurationErrorTests` in `src/time/time_test.go`.

## Decisions

- **Entry point.** `Duration.parse` as a method beside `format`, following
  `Uuid.parse`. The type owns its text form, and both directions sit together.
  `parseComptime` follows `Ip4.parseComptime` and reports the text and error.
  A free `parseDuration` would add a second spelling for one type.
- **Error set.** `Duration.ParseError` is separate from `Duration.Error` (which
  stays about range): `InvalidSyntax`, `MissingUnit`, `InvalidUnit`,
  `Negative`, `Overflow`.
- **Negative input.** Go returns a signed `Duration`; this type is `u64`. A
  leading `-` is accepted only when the exact value is zero: `-0`, `-0s`, and
  `-0.9999999999999999999ns` are zero, while `-5s` is `error.Negative`. That is
  the largest set of Go-valid inputs the type can represent.
- **Range.** The full `u64`, not Go's `int64` clamp. The type stores `u64` and
  `toStd` widens every value to `std.Io.Duration`'s `i96`; rejecting values the
  type can hold would make `parse` narrower than `fromNanoseconds`. Values Go
  rejects as overflow are accepted when they fit `u64`.
- **Comptime.** `parse` is comptime-callable as written: integer arithmetic,
  slices, and switches, no allocation or runtime table. A test evaluates
  `comptime Duration.parse("1h2m3.5s")`; there is no second runtime path.
- **No trimming.** Go rejects whitespace, so this does too. zirenv's `parseMs`
  trims spaces and tabs; a caller that wants that trims first.

## Differential oracle

`docs/slop/parse-duration/compare.go` builds 49,980 cases: Go's two test
tables, zirenv's cases, every unit with a range of number and fraction forms,
every prefix of representative strings, every 1-3 byte string over a
syntax-sized alphabet, 30,000 random token strings, and 20,000 random byte
strings. It runs Go's `time.ParseDuration` and the Zig oracle
(`oracle.zig`) over the same lines and classifies every disagreement. A
third `math/big` parser computes the exact value, so a disagreement can be
labelled instead of guessed.

Run it from the repo root:

```sh
just oracle
```

Result:

```
cases: 49980 (go ok 4891, go err 45089; zig ok 3649, zig err 46331)
both accept, equal value: 3166
intentional: negative (unsigned type): 1307
intentional: fits u64, above Go's int64: 61
intentional: exact fraction differs from Go float64: 422
intentional: unit error vs Go's integer cap: 2
error-class mismatches: 0
unintended disagreements: 0
```

Zero unintended accept/reject or value disagreements. The intentional
categories:

- **Negative, 1307.** Go accepts `-5s`; the unsigned type returns
  `error.Negative`. The oracle checks the exact value is negative for each.
- **Above Go's int64, 61.** `9223372036854775808ns`, `3000000h`,
  `9223372036854775.808us`, and similar fit `u64` and parse.
- **Exact fraction vs `float64`, 422.** Go's rounding can go either way.
  `0.3333333333333333333h` is `20m` in Go and `20m - 1ns` exactly.
  `1.9999999999999999999ns` is 2ns in Go and 1ns exactly. At the cap,
  `9223372036854775807.9999999999999999999ns` is an overflow in Go and
  `maxInt(i64)` exactly here.
- **Unit error vs Go's integer cap, 2.** `18446744073709551615` and
  `18446744073709551615n`: Go's `leadingInt` fails on the number before it
  looks for a unit, so it says "invalid duration"; this parser reaches the
  unit and says `MissingUnit`/`InvalidUnit`. Both reject.

The third `math/big` oracle also checked every accepted Zig value against the
exact value, not only the cases where Go disagreed. No mismatches.

## Found while fuzzing

`Duration.format` delegates to `std.Io.Duration.format`, which is not Go's
syntax: it emits `y`, `w`, and `d`, uses `us` rather than `µs`, and writes at
most three decimal places. `parse(format(x))` therefore loses sub-microsecond
precision and does not accept a value of a day or more. That is a pre-existing
formatter gap, not a parser bug; `parse` itself matches Go. Changing
`format`'s output is a separate change.

## Benchmarks

`src/time_bench.zig`, `just bench`, aarch64-linux on Neoverse V3, ReleaseFast,
minimum of ten runs at 250-300ms. `Go` is a straight port of Go's algorithm;
`zirenv` is `parseMs` from zirenv's `warn.zig`.

| case          | stdx | Go port | zirenv | vs Go | vs zirenv |
| ------------- | ---: | ------: | -----: | ----: | --------: |
| `5s`          | 4 ns |   13 ns |  16 ns | 3.3x  |      4.0x |
| `1m30s`       | 10 ns |   26 ns |  32 ns | 2.6x  |      3.2x |
| `1.5s`        | 6 ns  |   15 ns |  18 ns | 2.5x  |      3.0x |
| `2h45m`       | 10 ns |   28 ns |  35 ns | 2.8x  |      3.5x |
| `0`           | 3 ns  |    3 ns |   3 ns | 1.0x  |      1.0x |
| 30 components | 130 ns |  301 ns | 417 ns | 2.3x  |      3.2x |
| invalid       | 12 ns |   38 ns |  48 ns | 3.2x  |      4.0x |

The floor is the function call and error union: the `0` special case is 3 ns,
and `5s` measured 3-4 ns across runs. The general loop is about 4.3 ns per component; a 30-component
string is a stress case, not a config value. The easiest further win would be
an inlined one-component parser for the 2-3 digit shapes (`500ms`, `30s`), but
it duplicates the grammar and does nothing for the multi-component case.

## Tricks kept and dropped

Kept:

- One-digit plus one-letter fast path (`5s`, `1m`, `2h`): `5s` 5 -> 3-4 ns.
  The 30-component stress case pays about 2 ns of code layout for it; the
  common single-component value wins.
- `fraction_scales[unit][digits]` table: the fraction is a multiply, not a
  divide, whenever the digit count fits the unit's decimal exponent. `1.5s` is
  `5 * 10^8`.
- `integer_limit` per unit, so the overflow check is a compare rather than a
  runtime `max / nanos` division.
- Early return from the component when there is no fraction (the common case),
  and `has_dot` removed from the loop.
- `m` checked as a minute before `ms`: `1m30s` has one fewer compare.

Dropped, with the number that dropped it:

- **`@min`-based digit bound** instead of the nineteen-digit counter:
  `5s` 5 -> 6 ns, `1m30s` 10 -> 12 ns, `1.5s` 6 -> 7 ns.
- **Comptime unit dispatch** (`switch (unit) { inline else => |u| ... }`):
  `5s` 5 -> 6, `1m30s` 10 -> 11, `1.5s` 6 -> 7, 30 components 130 -> 132 ns.
  Six copies of the component code cost more than the table lookups.
- **`@branchHint(.unlikely)` on the fraction and overflow branches**: `1.5s`
  6 -> 9 ns, 30 components 130 -> 134 ns. The hints moved the fraction work
  and cost the fraction path outright.
- **`@addWithOverflow` for the running total** instead of `total > max -
  component`: 30 components 130 -> 132 ns, invalid 12 -> 14 ns.
- No 8-byte-at-a-time digit load. Values are 1-3 digits in every realistic
  input; the load, mask, and validity check cost more than the scalar loop,
  and the unchecked first nineteen digits already have no overflow branch.
