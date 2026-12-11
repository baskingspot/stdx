# dotenv differential oracle

The Go side of the `dotenv` ruby-dialect correctness check. `compare.go` runs
direnv's own `pkg/dotenv` parser at tag `v2.38.2` on every case, runs the Zig
parser and expansion through `oracle.zig`, and compares the resulting maps.
The first 90 cases are the fixture corpus (direnv's `parse_test.go`, the four
disagreements from the issue, and edge cases around quotes, line endings,
escapes, and expansion). The next 3,000 cases are generated from a fixed seed.

Run it from the repo root:

```sh
just dotenv-oracle
```

The `oracle` devShell carries Go next to the Zig toolchain, so nothing is added
to the default shell or installed globally. `go run` fetches direnv at the
pinned tag on first use.

The summary and the result are in `docs/slop/dotenv-direnv.md`. A nonzero exit
means an unintended disagreement in accept/reject, value, or error class.

`oracle.zig` is compiled with the package module on the command line:

```sh
zig run --dep dotenv \
  -Mroot=docs/slop/dotenv-direnv/oracle.zig \
  -Mdotenv=src/dotenv.zig
```

The input is one `<hex environment>:<hex source>` case per line. The
environment is a newline-separated `NAME=VALUE` list, so both parsers see the
same names. The output is `K <hex key> <hex value>` per entry, `E <name>` on
failure, and `--` after every case.

This is a development tool. It is not part of the package and does not ship in
the tarball.
