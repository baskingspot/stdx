# shell quoting conformance oracle

Checks that `shell.quote` output reads back unchanged in the shells it targets.

`emit.zig` writes the corpus and three scripts per dialect. `run.sh`
evaluates each script and compares the bytes with `expected.bin`.

Run it from the repo root:

```sh
just shell-oracle
```

The `shell-oracle` devShell carries dash, fish, zsh, and bash next to the Zig
toolchain, so nothing is added to the default shell.

## What it generates

- Every byte from 1 through 255 on its own.
- Every byte before and after `A`, and every byte doubled.
- A 17×17 grid of special bytes: space, quote, backslash, `$`, backtick, `!`,
  newline, tab, CR, ESC, DEL, 0x80, 0xff, `a`, `Z`, `-`, `:`, `/`.
- Curated cases: empty, paths, UTF-8, `$(...)`, `${...}`, globs, and quotes.
- 2,000 strings from a fixed xorshift seed, lengths 0 through 64.

Each case appears three times. At command position the script is
`printf '%s\0' <word>`, so a word that splits into two arguments shifts the
stream. A plain assignment is `X=<word>; printf '%s\0' "$X"`, or
`set -l X <word>; printf '%s\0' "$X"` for fish. The export form quotes the
name too: `export <name>=<word>`, or `set -x -g <name> <word>` for fish. That
is the zirenv shape, and it checks that a quoted variable name still assigns.

`expected.bin` is the corpus, NUL after each case. A correct run reproduces it
byte for byte. `cases.hex` gives the failing case when a run fails.

NUL is not in the corpus. A shell cannot store it, so no quoting can round trip
it. The unit tests in `src/shell.zig` record the bytes each dialect writes for
it.

## Wiring

`emit.zig` is compiled against the module file alone:

```sh
zig run --dep shell \
  -Mroot=docs/slop/shell-quote/emit.zig \
  -Mshell=src/shell.zig
```

It imports `shell/expand.zig` through `shell.zig`, so the whole module must
compile; only `quote` is exercised.

This is a development tool. It is not part of the package and does not ship in
the tarball.
