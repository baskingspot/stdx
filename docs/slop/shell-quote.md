# Shell quoting

Issue #55: no std support for shell quoting, and zirenv carries a copy of
direnv's escape tables so its output can be `eval`ed. A single wrong byte
turns a value into executed code.

## What was surveyed

The problem is solved many times, in two camps.

**Single-quote wrapping.** A value that contains a byte outside a safe set is
wrapped in `'...'`, and a single quote is written by closing the quote,
escaping the quote, and opening it again.

- Python `shlex.quote`: bare `[A-Za-z0-9_@%+=:,./-]`, and `'` becomes
  `'"'"'`.
- Rust `shell-escape`: bare `[A-Za-z0-9-_=/,+.]`, and `'` and `!` take a
  backslash outside a quote break.
- Rust `shlex`: POSIX rules, plus a warning that NUL cannot be quoted and that
  raw control bytes are dangerous when the output goes to an interactive pty.
- Git's `sq_quote_buf`: the same single-quote form for `sh`.

**ANSI-C quoting.** bash and zsh accept `$'...'`, where a control byte and any
byte above ASCII have a one-line spelling.

- direnv's `BashEscape` (Go, MIT), based on Haskell's
  `Text.ShellEscape.Bash`. A value whose bytes are all in `[,-./0-9@A-Z_]` is
  written bare. Anything else takes `$'...'`, where `'` and `\` get a
  backslash, `\t`, `\n`, `\r` are named, and everything else is `\xNN`.
- fish has no `$'...'`. direnv's fish form wraps every value in single quotes,
  escapes `'` and `\` inside the quote, and writes a control or non-ASCII byte
  as `\Xnn` between two empty quotes: `''\Xc3''\Xa9''`. Fish's own
  `string escape` produces equivalent, not identical, output; the `\Xnn`
  spelling is the same.

zirenv ports direnv's two tables exactly, because its parity suite compares
evaluated environments and its output is meant to diff cleanly against direnv.
The port allocates: one pass counts the escaped length, then an exact-sized
buffer is filled byte by byte.

## What stdx took

One module, `stdx.shell`, for shell text in both directions:

- `shell.quote(dialect, w, bytes)` writes one word to an `Io.Writer`. No
  allocator.
- `shell.expand` is the `$name`, `${name}`, `$$`, and `$-` scan and
  substitution, moved here from the top-level `stdx.expand` before 0.9.0:
  reading a reference is the other half of the same domain. It is a near
  transcription of Go's `os.Expand` (see `THIRD_PARTY.md`).

`Dialect` has three members:

- `.posix`: single quotes and `'\''`. The class table is Python's safe set.
  This is the form `sh`, dash, ash, ksh, bash, and zsh all accept.
- `.bash`: direnv's `BashEscape`, byte for byte, for bash and zsh.
- `.fish`: direnv's fish form, byte for byte.

The zirenv-facing dialects keep direnv's exact bytes. The `.posix` dialect
exists because a library that emits `sh -c` text cannot assume bash: dash
rejects `$'...'` outright. The writer API replaces zirenv's count-and-allocate
path.

Interactive shells are the other reason for the `$'...'` form: history
expansion acts before parsing, and a `!` inside single quotes or `$'...'`
is not expanded. Both dialects keep `!` inside the quote, and `.posix`
does the same with its single quote.

What stays with the caller:

- **Fish `PATH`.** Fish stores `PATH` as a list, and a component containing
  `:` stays one component only if the caller splits it and quotes each piece.
  Whether a variable is a list is environment policy, not quoting policy.
- **NUL.** A shell word cannot carry a NUL byte. bash's `$'\x00'` truncates the
  string, and zsh truncates on export. `.bash` and `.fish` spell the byte
  because direnv does, and the shell drops it; `.posix` writes it inside the
  quote. A caller must not expect a NUL to survive.

## Conformance

The unit tests carry direnv's vectors. The live check is
`docs/slop/shell-quote/`: a Zig emitter writes 3,394 cases — every byte 1
through 255, each byte before and after a plain byte and doubled, a 17×17 grid
of special bytes, curated edge cases, and 2,000 generated strings — and three
scripts per dialect: command position, a plain assignment, and an `export`
with both the name and the value quoted. Each script turns a case into a word
and prints the word the shell read back, NUL-separated. The runner evaluates
`.posix` in dash, `.bash` in bash and zsh, and `.fish` in fish:

```
3394 cases
ok   dash-argv  ok   dash-var  ok   dash-export
ok   bash-argv  ok   bash-var  ok   bash-export
ok   zsh-argv   ok   zsh-var   ok   zsh-export
ok   fish-argv  ok   fish-var  ok   fish-export
```

Run it with `just shell-oracle`. The four shells come from the
`shell-oracle` devShell; nothing is added to the default shell.

The corpus excludes NUL, because no shell can carry it. The unit test records
the bytes each dialect writes for it.

## Performance

The first implementation scanned for a copyable run and copied it, which beat
the byte-per-call port on long values and lost nothing on short ones. Two
changes followed, both measured on Neoverse-V3, fast mode, Zig 0.17.1:

1. A 16-byte vector scan for the copyable run, capped the way `json` caps its
   scans. The SVE suggestion is 32 bytes there and regresses short strings.
2. A direct fill of the writer's own buffer when it has room for the worst
   case (`6 × len + 3`). The common case is a handful of values in a buffered
   writer, so the word lands in one memcpy pass instead of one writer call per
   escape.

Medians of two runs, `--benchtime=500ms`, 72-byte input unless noted:

| Benchmark                    |      ns/op | note                                        |
| ---------------------------- | ---------: | ------------------------------------------- |
| `BashPath`                   |         13 | writer, run copies, vector scan             |
| `BashPathBytewise`           |        213 | one writer call per byte                    |
| `BashPathAlloc`              |        431 | count, allocate, fill (zirenv's old path)   |
| `BashEscaped`                |         23 | 19-byte value with quote, backslash, control |
| `BashEscapedBytewise`        |         47 | same value, one call per byte               |
| `BashLong` (4 KiB)           |        345 | 11.9 GB/s                                   |
| `BashLongBytewise` (4 KiB)   |     11,100 | 0.37 GB/s                                   |
| `PosixPath`                  |         15 | vector bare scan                            |
| `FishPath`                   |         10 | always quoted, two calls                    |
| `FishEscaped`                |         24 | hex escapes break the quote                 |

The byte-wise baseline uses the same class table, so the difference is the
algorithm, not the classification. The allocation baseline counts the escaped
length and fills an exact-sized buffer, which is the zirenv path before this
module.

The vector bare scan moved `.posix` paths from 27 ns to 15 ns. The direct fill
moved `.bash` paths from 34 ns to 10–13 ns and the escaped cases from 38–43 ns
to 23–24 ns. `BashLong` stays on the writer-call path, because a 4 KiB value
cannot reserve 24 KiB of buffer; it writes two slices and runs at memcpy
speed for the scan.

## Open

- zirenv still carries its tables. The adoption is a separate change: map its
  `Kind` to `Dialect`, and keep `PATH` splitting in zirenv.
- PowerShell and tcsh are not dialects here. direnv supports both, and neither
  is a zirenv target. A consumer that needs one should bring the byte classes
  and the conformance cases.
