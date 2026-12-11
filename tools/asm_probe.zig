//! C-ABI probes for `just asm` and the barrier check. Each pair computes the
//! same select; the second passes its mask through `ct.valueBarrier`. The check
//! reads the emitted instruction lines, not their count: a barriered select
//! can be the same size as a plain one and still differ.

const ct = @import("stdx").ct;

export fn ct_plain(a: u32, b: u32, x: u32, y: u32) u32 { // ziglint-ignore: Z001
    return ct.select(ct.eq(a, b), x, y);
}

export fn ct_barriered(a: u32, b: u32, x: u32, y: u32) u32 { // ziglint-ignore: Z001
    return ct.select(ct.valueBarrier(ct.eq(a, b)), x, y);
}
