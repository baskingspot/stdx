# Third-party code

stdx is MIT (`LICENSE`). This file lists every piece adapted from code
under another license, so those terms travel with the package, and it credits
the designs that were reimplemented without code crossing over.

## Zig standard library

Upstream: Zig 0.16.0 `std`.
License: MIT, "Copyright (c) Zig contributors". The full license text is
reproduced in `LICENSE-ZIG`, per its terms.

| File                  | Upstream                                                            | Adaptation                                                                                                                                                                      |
| --------------------- | ------------------------------------------------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `src/multi_array.zig` | `std.MultiArrayList`                                                | The `Element` tagged-union representation, the `SortContext` adapter, and the struct-of-arrays design. Storage here is embedded and comptime-shaped rather than heap-allocated. |
| `src/posix.zig`       | `std.Io.Threaded` (private `address4FromPosix` / `address4ToPosix`) | The `sockaddr_in` ↔ `Ip4Address` conversion: network-endian port, `@bitCast` octets.                                                                                            |
| `src/random.zig`      | `std.Random.ChaCha.fill`, Zig 0.17.1                                | The in-block fast path: copy and zero the bytes from the current block and advance `offset`. The refill delegates to std `fill`.                                                |
| `src/ct.zig`          | `std.crypto.timing_safe.valueBarrier`, Zig master after 0.17.1      | The value barrier: the word split, the register asm, and the SPIR-V and stage2_c/msvc carve-outs. Adapted to the always-on policy of `ct`.                                      |

## direnv shell escaping

Upstream: <https://github.com/direnv/direnv> (`internal/cmd/shell_bash.go` and
`shell_fish.go`).

The byte class tables for the `.bash` and `.fish` dialects in `src/shell.zig`
are direnv's `BashEscape` and `FishEscape` classes, byte for byte, including
the ACK special case, the geometry of the bare sets, and fish's `\Xnn`
spelling. The writer-shaped API, the run scan, the vector predicate, and the
`.posix` class table are this repository's. The tables were checked against
dash, bash, zsh, and fish by `docs/slop/shell-quote/`.

MIT License, Copyright (c) 2019 zimbatm and contributors.

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.

## UTF-8 shift-DFA

Upstream: <https://orlp.net/blog/utf8-dfa/> (Orson Peters, "UTF-8 DFA").

The 256-entry transition table and the two bit vectors that carry validity and
the pending byte count in `src/utf8.zig` are transcribed from that post, which
is the only published form of the packed encoding. The post states no license,
and the constants are a bit-packing of the standard UTF-8 automaton rather than
anything specific to the post's implementation. The snippet in the post is the
shift and the two lookups. The API, the ASCII skip, the error position, and the
resumable `State` are this repository's.

## rapidhash

Upstream: https://github.com/Nicoshev/rapidhash (`rapidhash.h`, tag `rapidhash_v3`, commit `bc4b4ba`).
License: MIT, Copyright (C) 2025 Nicolas De Carli — notice reproduced below; also carried at the top of the ported file.

The algorithm structure and all constants in `src/hash/rapidhash.zig` are
transcribed verbatim from upstream's `rapidhash.h`. Adaptations: Zig
`readInt(.little)` reads (endian-independent), `u128` multiply for the
64×64→128 fold, per-variant internal functions. The widely mirrored
rapidhash snippet (smhasher, Chromium V8) is an older 3-secret version
that produces different outputs; this port is V3, pinned to the tag.

Copyright (C) 2025 Nicolas De Carli

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.

## xxHash

Upstream: https://github.com/Cyan4973/xxHash (`xxhash.h` at the repository
root, tag `v0.8.4`).
License: BSD-2-Clause, Copyright (C) 2012-2023 Yann Collet. The notice is
reproduced below and carried at the top of the ported file.

The XXH3-128 algorithm, constants, default secret, and branch structure in
`src/hash/xxhash3_128.zig` are transcribed from upstream's `xxhash.h`. Zig
adaptations: `std.mem.readInt(.little)` and `writeInt` for unaligned,
endian-independent access; Zig `u128` for the 64x64 widening multiply; the
one-shot scalar route split. Every expected digest in the tests was produced
by libxxhash 0.8.4.

Copyright (C) 2012-2023 Yann Collet

BSD 2-Clause License (https://www.opensource.org/licenses/bsd-license.php)

Redistribution and use in source and binary forms, with or without
modification, are permitted provided that the following conditions are
met:

- Redistributions of source code must retain the above copyright notice,
  this list of conditions and the following disclaimer.
- Redistributions in binary form must reproduce the above copyright notice,
  this list of conditions and the following disclaimer in the documentation
  and/or other materials provided with the distribution.

THIS SOFTWARE IS PROVIDED BY THE COPYRIGHT HOLDERS AND CONTRIBUTORS "AS
IS" AND ANY EXPRESS OR IMPLIED WARRANTIES, INCLUDING, BUT NOT LIMITED TO,
THE IMPLIED WARRANTIES OF MERCHANTABILITY AND FITNESS FOR A PARTICULAR
PURPOSE ARE DISCLAIMED. IN NO EVENT SHALL THE COPYRIGHT HOLDER OR
CONTRIBUTORS BE LIABLE FOR ANY DIRECT, INDIRECT, INCIDENTAL, SPECIAL,
EXEMPLARY, OR CONSEQUENTIAL DAMAGES (INCLUDING, BUT NOT LIMITED TO,
PROCUREMENT OF SUBSTITUTE GOODS OR SERVICES; LOSS OF USE, DATA, OR PROFITS;
OR BUSINESS INTERRUPTION) HOWEVER CAUSED AND ON ANY THEORY OF LIABILITY,
WHETHER IN CONTRACT, STRICT LIABILITY, OR TORT (INCLUDING NEGLIGENCE OR
OTHERWISE) ARISING IN ANY WAY OUT OF THE USE OF THIS SOFTWARE, EVEN IF
ADVISED OF THE POSSIBILITY OF SUCH DAMAGE.

## fast_float

Upstream: https://github.com/fastfloat/fast_float
(`src/fast_float/ascii_number.h`).
License: Apache-2.0 OR MIT — stdx takes the MIT option.

The SWAR digit-processing constants and steps in `src/fmt/atoi.zig` are
transcribed from `ascii_number.h` (credit @aqrit; the technique is Daniel
Lemire's SWAR digit parsing, an extension of Wojciech Muła's). The credit
and technique links are kept in the file header.

## bbtree

Upstream: https://github.com/XiangpengHao/bbtree (tag `v0.1.5`), `bbtree/src/tree/node/vector_count.rs`.
License: MIT or Apache-2.0, at our option; stdx takes MIT, "Copyright (c)
2026 Xiangpeng Hao". The MIT terms are those reproduced below for rapidhash,
with that copyright line.

`btree`'s window count follows their `NeonCount` (their decision D56): each
compare yields all-ones lanes, subtracting a lane from a counter adds one, and
the counters are added up once at the end. Zig's `@Vector` over the whole node
compiles the sum into a widening and a shuffle chain, which their note and our
disassembly both describe; the per-register form is the fix.

## swift-endpoint

Upstream: https://github.com/swift-dns/swift-endpoint
(`Sources/IPAddress/IPv4Address/String+IPv4Address.swift`, commit
`c030b658`).
License: Apache-2.0; the full text is in `LICENSE-APACHE`.

`src/net/ip4.zig` ports the fixed-window parser by Mahdi Bahrami, described
in "A Very Fast IPv4 Parser, in Swift"
(https://blog.mahdibm.com/posts/a-very-fast-ipv4-parser-in-swift/). Zig
adaptations: `std.mem.readInt` windows, `@ctz`/`@clz`, the `ParseError`
boundary, and a leading-zero rejection that upstream does not perform. The
SWAR validation, segment folds, and constants are upstream's.

## libbase64

Upstream: https://github.com/aklomp/base64 (`lib/arch/neon64/enc_loop.c`,
`enc_reshuffle.c`, `dec_loop.c`, master, commit `1ac2f0e`).
License: BSD-2-Clause, Copyright (c) 2005-2007 Nick Galbreath, 2015-2018
Wojciech Muła, 2016-2017 Matthieu Darbois, 2013-2022 Alfred Klomp — terms
reproduced below.

`src/base64.zig` reimplements their aarch64 NEON codecs. The instruction
sequence of the block kernels is theirs: `ld3` deinterleave, the shift/insert
reshuffle, a 64-byte `tbl` alphabet translation, `st4` on encode; `ld4`, a
saturating subtract into a second 64-byte `tbx` table, the shift-or pack, and
`st3` on decode, with the split at character 63 that makes one combined value
above 63 mean invalid. Zig adaptations: the tables are generated at comptime
from the alphabet, the tables and the structure loads are pinned to fixed
registers because Zig has no `tbl`/`ld3` builtins, the block loops return the
byte count they consumed so one scalar tail serves every codec, and the
padding and trailing-bit checks are Zig's own.

Copyright (c) 2005-2007, Nick Galbreath
Copyright (c) 2015-2018, Wojciech Muła
Copyright (c) 2016-2017, Matthieu Darbois
Copyright (c) 2013-2022, Alfred Klomp
All rights reserved.

Redistribution and use in source and binary forms, with or without
modification, are permitted provided that the following conditions are
met:

- Redistributions of source code must retain the above copyright notice,
  this list of conditions and the following disclaimer.

- Redistributions in binary form must reproduce the above copyright
  notice, this list of conditions and the following disclaimer in the
  documentation and/or other materials provided with the distribution.

THIS SOFTWARE IS PROVIDED BY THE COPYRIGHT HOLDERS AND CONTRIBUTORS "AS
IS" AND ANY EXPRESS OR IMPLIED WARRANTIES, INCLUDING, BUT NOT LIMITED
TO, THE IMPLIED WARRANTIES OF MERCHANTABILITY AND FITNESS FOR A
PARTICULAR PURPOSE ARE DISCLAIMED. IN NO EVENT SHALL THE COPYRIGHT
HOLDER OR CONTRIBUTORS BE LIABLE FOR ANY DIRECT, INDIRECT, INCIDENTAL,
SPECIAL, EXEMPLARY, OR CONSEQUENTIAL DAMAGES (INCLUDING, BUT NOT LIMITED
TO, PROCUREMENT OF SUBSTITUTE GOODS OR SERVICES; LOSS OF USE, DATA, OR
PROFITS; OR BUSINESS INTERRUPTION) HOWEVER CAUSED AND ON ANY THEORY OF
LIABILITY, WHETHER IN CONTRACT, STRICT LIABILITY, OR TORT (INCLUDING
NEGLIGENCE OR OTHERWISE) ARISING IN ANY WAY OUT OF THE USE OF THIS
SOFTWARE, EVEN IF ADVISED OF THE POSSIBILITY OF SUCH DAMAGE.

## hash4j

Upstream: https://github.com/dynatrace-oss/hash4j (`UltraLogLog.java`, main branch).
License: Apache-2.0; the full text is in `LICENSE-APACHE`.

`src/ultraloglog.zig` implements Otmar Ertl's UltraLogLog algorithm (PVLDB
2024, arXiv:2308.16862), using `hash4j`'s `+4p - 8` shifted register encoding
(so register saturation always lands at byte `255`), bit-packing (`pack` /
`unpack`), downsizing formula, and Optimal FGRA estimator structure. Zig
adaptations: comptime generation of the per-precision scaling factor and
register contribution table, unsigned register validation in `fromBytes`, and
the `Sketch` / `Custom` / `Auto` / `String` layering.

## direnv

Upstream: https://github.com/direnv/direnv (`pkg/dotenv/parse.go`, tag `v2.38.2`).
License: MIT, Copyright (c) 2019 zimbatm and contributors — terms reproduced below.

`src/dotenv.zig`'s `Dialect.ruby` scanner is a port of direnv's `pkg/dotenv`.
The `LINE` regexp and its whitespace folding, the `[\w.]+` key and separator
rules, the greedy quoted values, the multiline collector, and `parseValue`'s
double-quote decode are direnv's. Zig adaptations: a hand-written matcher
instead of Go's `regexp`, caller-owned scratch buffers instead of Go strings.
Expansion is a second layer: it runs the same `os.Expand` scan direnv calls
over `os.Getenv`, with a caller-supplied lookup instead of the environment. The
ruby tests include fixtures from `pkg/dotenv/parse_test.go` at the same tag.

Copyright (c) 2019 zimbatm and contributors

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.

## Go standard library

Upstream: https://github.com/golang/go (`src/os/env.go`, `go1.27.5`).
License: BSD-3-Clause, Copyright (c) 2009 The Go Authors — terms reproduced
below.

`src/shell/expand.zig`'s `write` and `next` are a near line-for-line transcription of
Go's `os.Expand` and `getShellName`, quirks included: the `len(s) > 2` fast
path for a one-byte special name, `""` with 3 for the malformed `${}` against
`""` with 2 for an unterminated `${`, the branch that eats the malformed
`${`, and the `j += reference.consumed; i = j` advance. `isShellSpecial`
and `isNameByte` are `isShellSpecialVar` and `isAlphaNum`. Zig adaptations: a
caller-owned writer instead of a `[]byte` append, the caller-supplied lookup
instead of the `mapping` callback, and direnv's `${VAR:-fallback}` and
entry-first precedence layered on the same scan.

Copyright 2009 The Go Authors.

Redistribution and use in source and binary forms, with or without
modification, are permitted provided that the following conditions are
met:

- Redistributions of source code must retain the above copyright notice,
  this list of conditions and the following disclaimer.

- Redistributions in binary form must reproduce the above copyright
  notice, this list of conditions and the following disclaimer in the
  documentation and/or other materials provided with the distribution.

- Neither the name of Google LLC nor the names of its contributors may be
  used to endorse or promote products derived from this software without
  specific prior written permission.

THIS SOFTWARE IS PROVIDED BY THE COPYRIGHT HOLDERS AND CONTRIBUTORS "AS
IS" AND ANY EXPRESS OR IMPLIED WARRANTIES, INCLUDING, BUT NOT LIMITED
TO, THE IMPLIED WARRANTIES OF MERCHANTABILITY AND FITNESS FOR A
PARTICULAR PURPOSE ARE DISCLAIMED. IN NO EVENT SHALL THE COPYRIGHT
OWNER OR CONTRIBUTORS BE LIABLE FOR ANY DIRECT, INDIRECT, INCIDENTAL,
SPECIAL, EXEMPLARY, OR CONSEQUENTIAL DAMAGES (INCLUDING, BUT NOT LIMITED
TO, PROCUREMENT OF SUBSTITUTE GOODS OR SERVICES; LOSS OF USE, DATA, OR
PROFITS; OR BUSINESS INTERRUPTION) HOWEVER CAUSED AND ON ANY THEORY OF
LIABILITY, WHETHER IN CONTRACT, STRICT LIABILITY, OR TORT (INCLUDING
NEGLIGENCE OR OTHERWISE) ARISING IN ANY WAY OUT OF THE USE OF THIS
SOFTWARE, EVEN IF ADVISED OF THE POSSIBILITY OF SUCH DAMAGE.

## age bech32

Upstream: https://github.com/FiloSottile/age (`internal/bech32`, main branch).
License: MIT-style notice in `internal/bech32/bech32.go`, Copyright (c) 2017
Takatoshi Nakagawa and Copyright (c) 2019 The age Authors — terms reproduced
below.

`src/bech32.zig` implements BIP173 with the rules age uses for its key strings:
no 90-character limit, the checksum over the lowercase form, an encoder that
follows the HRP case, and a decoder that accepts all-uppercase or
all-lowercase input. The long test vectors are from the age bech32 tests.

Copyright (c) 2017 Takatoshi Nakagawa
Copyright (c) 2019 The age Authors

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in
all copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN
THE SOFTWARE.

## Design references

These are designs stdx implemented on its own. No code was copied, so no
license terms from these works attach to stdx; the credit is here because the
ideas are theirs.

`btree` is Xiangpeng Hao's design, from "bbtree: fastest ordered map" at
[bbtree.xiangpeng.systems/post](https://bbtree.xiangpeng.systems/post/), with
the Rust implementation at
[github.com/XiangpengHao/bbtree](https://github.com/XiangpengHao/bbtree). The
cache-miss cost model, inline keys, prefix stripping between a node's fences,
and the rule that the smallest and largest keys fence the spines are his.
Inline keys and prefix keys themselves trace further back, to Graefe and
Larson (ICDE 2001) and Bayer and Unterauer (TODS 1977).

`count_min` implements the Count-Min Sketch by Graham Cormode and S.
Muthukrishnan (Journal of Algorithms, 2005) and the conservative update rule
by Cristian Estan and George Varghese (SIGCOMM 2002).

`cuckoo` implements the Cuckoo Filter by Bin Fan, Dave G. Andersen, Michael
Kaminsky, and Michael D. Mitzenmacher (CoNEXT 2014).

Copyright (c) 2026 Xiangpeng Hao

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.

`memchr` follows BurntSushi's Rust `memchr` crate for the API shape and the split into one-, two-, and three-byte scans. No code was copied. The crate is Unlicense or MIT.
