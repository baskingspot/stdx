//! Every example the guide embeds. Each file is a complete program
//! that `zig build test` compiles and runs, so a guide page cannot
//! show code that does not build.

const std = @import("std");
const builtin = @import("builtin");

const stdx = @import("stdx");

const fswatch_example = @import("fswatch.zig");

// log is Linux only, because its transport (`slot_ring`) is.
const log_singleton_example = @import("log_singleton.zig");
const log_structured_example = @import("log_structured.zig");
// slot_ring is Linux only, so its example is too: elsewhere the module is
// `void`. The import is lazy, so the file is not analyzed off Linux.
const slot_ring_logging_example = @import("slot_ring_logging.zig");

pub const fswatch = if (stdx.fswatch != void) fswatch_example else struct {};
pub const base32_rfc4648 = @import("base32_rfc4648.zig");
pub const base32_token = @import("base32_token.zig");
pub const base64_codec = @import("base64_codec.zig");
pub const bech32_key = @import("bech32_key.zig");
pub const bounded_writer_response = @import("bounded_writer_response.zig");
pub const btree_ordered_map = @import("btree_ordered_map.zig");
pub const containers_bit_set_scratch = @import("containers_bit_set_scratch.zig");
pub const containers_bloom = @import("containers_bloom.zig");
pub const containers_bounded_map = @import("containers_bounded_map.zig");
pub const containers_buffer_array = @import("containers_buffer_array.zig");
pub const containers_buffer_queue = @import("containers_buffer_queue.zig");
pub const containers_buffer_slice = @import("containers_buffer_slice.zig");
pub const containers_config_field = @import("containers_config_field.zig");
pub const containers_count_min = @import("containers_count_min.zig");
pub const containers_cuckoo = @import("containers_cuckoo.zig");
pub const containers_multi_array = @import("containers_multi_array.zig");
pub const containers_priority_queue = @import("containers_priority_queue.zig");
pub const containers_set = @import("containers_set.zig");
pub const containers_set_growing = @import("containers_set_growing.zig");
pub const containers_static_map = @import("containers_static_map.zig");
pub const containers_swiss_map = @import("containers_swiss_map.zig");
pub const containers_ultraloglog = @import("containers_ultraloglog.zig");
pub const ct_check = @import("ct_check.zig");
pub const csv_parse = @import("csv_parse.zig");
pub const csv_roundtrip = @import("csv_roundtrip.zig");
pub const csv_stream = @import("csv_stream.zig");
pub const dotenv_diagnostic = @import("dotenv_diagnostic.zig");
pub const dotenv_direnv = @import("dotenv_direnv.zig");
pub const dotenv_load = @import("dotenv_load.zig");
pub const enums_classify = @import("enums_classify.zig");
pub const expand_scan = @import("expand_scan.zig");
pub const hash_crc32c = @import("hash_crc32c.zig");
pub const hash_keyed_map = @import("hash_keyed_map.zig");
pub const hash_xxh3_128 = @import("hash_xxh3_128.zig");
pub const heap_bump_values = @import("heap_bump_values.zig");
pub const heap_slab_records = @import("heap_slab_records.zig");
pub const intern_pool = @import("intern_pool.zig");
pub const json_string = @import("json_string.zig");
pub const jsonc_config = @import("jsonc_config.zig");
pub const jsonc_diagnostics = @import("jsonc_diagnostics.zig");
pub const logfmt_parse = @import("logfmt_parse.zig");
pub const logfmt_roundtrip = @import("logfmt_roundtrip.zig");
pub const lru_cache = @import("lru_cache.zig");
pub const mem_secret = @import("mem_secret.zig");
pub const mem_words = @import("mem_words.zig");
pub const memchr_scan = @import("memchr_scan.zig");
pub const memmem_find = @import("memmem_find.zig");
pub const net_classify = @import("net_classify.zig");
pub const net_host_port = @import("net_host_port.zig");
pub const net_key = @import("net_key.zig");
pub const net_parse = @import("net_parse.zig");
pub const net_prefix = @import("net_prefix.zig");
pub const net_range = @import("net_range.zig");
pub const net_std_types = @import("net_std_types.zig");
pub const once_lazy = @import("once_lazy.zig");
pub const parsing_atoi = @import("parsing_atoi.zig");
pub const parsing_bool = @import("parsing_bool.zig");
pub const parsing_leading_zeros = @import("parsing_leading_zeros.zig");
pub const prefix_map_routes = @import("prefix_map_routes.zig");
pub const probabilistic_shared_hash = @import("probabilistic_shared_hash.zig");
pub const random_token = @import("random_token.zig");
pub const sentinel_optional = @import("sentinel_optional.zig");
pub const shell_quote = @import("shell_quote.zig");
pub const slot_pool = @import("slot_pool.zig");
pub const sort_radix = @import("sort_radix.zig");
pub const stdio_stream = @import("stdio_stream.zig");
pub const term_color = @import("term_color.zig");
pub const term_style = @import("term_style.zig");
pub const time_cached_clock = @import("time_cached_clock.zig");
pub const time_deadline = @import("time_deadline.zig");
pub const time_parse = @import("time_parse.zig");
pub const time_rate_limit = @import("time_rate_limit.zig");
pub const time_rfc3339 = @import("time_rfc3339.zig");
pub const time_values = @import("time_values.zig");
pub const time_wall_from_awake = @import("time_wall_from_awake.zig");
pub const timers_loop = @import("timers_loop.zig");
pub const utf8_stream = @import("utf8_stream.zig");
pub const utf8_validate = @import("utf8_validate.zig");
pub const uuid_roundtrip = @import("uuid_roundtrip.zig");
pub const wire_backpatch = @import("wire_backpatch.zig");
pub const wire_varint = @import("wire_varint.zig");

pub const log_singleton = if (builtin.os.tag == .linux)
    log_singleton_example
else
    struct {};
pub const log_structured = if (builtin.os.tag == .linux)
    log_structured_example
else
    struct {};
pub const slot_ring_logging = if (builtin.os.tag == .linux)
    slot_ring_logging_example
else
    struct {};

test {
    std.testing.refAllDecls(@This());
}
