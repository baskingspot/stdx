//! The bech32 module's benchmarks: encode and decode at the size of an
//! age recipient and identity key string.

const stdx = @import("stdx");
const bech32 = stdx.bech32;
const testingx = @import("testingx");

var key: [32]u8 = undefined;

fn fillKey() void {
    for (&key, 0..) |*byte, i| byte.* = @truncate(i *% 37 +% 11);
}

pub fn benchmarkBech32EncodeKey(b: *testingx.B) !void {
    fillKey();
    var buf: [128]u8 = undefined;
    var sink: u8 = 0;
    defer b.keepAlive(sink);
    while (try b.loop()) {
        key[0] = @truncate(sink);
        const encoded = try bech32.encode(&buf, "age", &key);
        sink +%= encoded[encoded.len - 1];
    }
    b.keepAlive(&key);
}

pub fn benchmarkBech32DecodeKey(b: *testingx.B) !void {
    fillKey();
    var buf: [128]u8 = undefined;
    const encoded = try bech32.encode(&buf, "age", &key);
    const hidden = b.blackBox(encoded);
    var hrp_buf: [16]u8 = undefined;
    var out_key: [32]u8 = undefined;
    var sink: u8 = 0;
    defer b.keepAlive(sink);
    while (try b.loop()) {
        const decoded = try bech32.decode(&hrp_buf, &out_key, hidden);
        sink +%= decoded.data[0];
    }
    b.keepAlive(&out_key);
}

pub fn benchmarkBech32EncodeIdentity(b: *testingx.B) !void {
    fillKey();
    var buf: [128]u8 = undefined;
    var sink: u8 = 0;
    defer b.keepAlive(sink);
    while (try b.loop()) {
        key[0] = @truncate(sink);
        const encoded = try bech32.encode(&buf, "AGE-SECRET-KEY-", &key);
        sink +%= encoded[encoded.len - 1];
    }
    b.keepAlive(&key);
}

pub fn benchmarkBech32DecodeIdentity(b: *testingx.B) !void {
    fillKey();
    var buf: [128]u8 = undefined;
    const encoded = try bech32.encode(&buf, "AGE-SECRET-KEY-", &key);
    const hidden = b.blackBox(encoded);
    var hrp_buf: [32]u8 = undefined;
    var out_key: [32]u8 = undefined;
    var sink: u8 = 0;
    defer b.keepAlive(sink);
    while (try b.loop()) {
        const decoded = try bech32.decode(&hrp_buf, &out_key, hidden);
        sink +%= decoded.data[0];
    }
    b.keepAlive(&out_key);
}
