# Duration.parse differential oracle

The Go side of the `Duration.parse` correctness check. `compare.go` builds the
case list, runs Go's `time.ParseDuration` on every case, runs the Zig parser
through `oracle.zig`, and classifies each disagreement. `math/big` computes the
exact value so a disagreement between Go and Zig can be labelled instead of
guessed.

Run it from the repo root:

```sh
just oracle
```

The `oracle` devShell carries Go next to the Zig toolchain, so nothing is added
to the default shell or installed globally.

The summary and the intentional categories are in
`docs/slop/parse-duration.md`. A nonzero exit means an unintended disagreement
in accept/reject, value, or error class.

`oracle.zig` is compiled with the package module on the command line:

```sh
zig run --dep duration \
  -Mroot=docs/slop/parse-duration/oracle.zig \
  -Mduration=src/time/Duration.zig
```

This is a development tool. It is not part of the package and does not ship in
the tarball.
