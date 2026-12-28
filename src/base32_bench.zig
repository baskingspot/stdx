//! The base32 module's benchmarks: encode and decode of a 10-byte key.

const stdx = @import("stdx");
const base32 = stdx.base32;
const testingx = @import("testingx");

pub fn benchmarkBase32Encode(b: *testingx.B) !void {
    var key: [10]u8 = undefined;
    for (&key, 0..) |*byte, index| byte.* = @truncate(index * 31);

    var sink: u8 = 0;
    defer b.keepAlive(sink);
    var i: u8 = 0;
    while (try b.loop()) : (i +%= 1) {
        key[0] = i;
        const token = base32.encode(10, &key);
        sink +%= token[0];
    }
    b.keepAlive(&key);
}

pub fn benchmarkBase32Decode(b: *testingx.B) !void {
    const token: [16]u8 = "0123456789abcdef".*;
    const hidden = b.blackBox(&token);

    var sink: u8 = 0;
    defer b.keepAlive(sink);
    while (try b.loop()) {
        const bytes = try base32.decode(10, hidden);
        sink +%= bytes[0];
    }
}

const rfc4648 = base32.rfc4648;

const digest_len = 32;
const large_len = 1 << 16;

var digest: [digest_len]u8 = undefined;
var digest_text: [rfc4648.encodedLen(digest_len)]u8 = undefined;
var large_source: [large_len]u8 = undefined;
var large_text: [rfc4648.encodedLen(large_len)]u8 = undefined;
var large_decoded: [large_len]u8 = undefined;

fn fill() void {
    for (&digest, 0..) |*byte, i| byte.* = @truncate(i *% 37 +% 11);
    for (&large_source, 0..) |*byte, i| byte.* = @truncate(i *% 151 +% 7);
}

pub fn benchmarkRfc4648EncodeDigest(b: *testingx.B) !void {
    fill();
    var sink: u8 = 0;
    defer b.keepAlive(sink);
    while (try b.loop()) {
        const hidden = b.blackBox(&digest);
        const text = try rfc4648.encode(&digest_text, hidden);
        sink +%= text[text.len - 1];
    }
}

pub fn benchmarkRfc4648DecodeDigest(b: *testingx.B) !void {
    fill();
    const text = try rfc4648.encode(&digest_text, &digest);
    const hidden = b.blackBox(text);
    var sink: u8 = 0;
    defer b.keepAlive(sink);
    while (try b.loop()) {
        const bytes = try rfc4648.decode(&digest, hidden);
        sink +%= bytes[0];
    }
}

pub fn benchmarkRfc4648EncodeLarge(b: *testingx.B) !void {
    fill();
    var sink: usize = 0;
    defer b.keepAlive(sink);
    while (try b.loop()) {
        const hidden = b.blackBox(&large_source);
        const text = try rfc4648.encode(&large_text, hidden);
        sink +%= text.len;
    }
}

pub fn benchmarkRfc4648DecodeLarge(b: *testingx.B) !void {
    fill();
    const text = try rfc4648.encode(&large_text, &large_source);
    const hidden = b.blackBox(text);
    var sink: usize = 0;
    defer b.keepAlive(sink);
    while (try b.loop()) {
        const bytes = try rfc4648.decode(&large_decoded, hidden);
        sink +%= bytes[bytes.len - 1];
    }
}
