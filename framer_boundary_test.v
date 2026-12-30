module main

import msgpack

struct BenchPerson {
	name  string
	age   int
	score f64
	tags  []string
}

fn test_framer_single_chunk_is_zero_copy() {
	p1 := BenchPerson{'Ada', 36, 9.5, ['math', 'code']}
	p2 := BenchPerson{'Linus', 55, 8.0, ['kernel']}
	mut combined := msgpack.encode(p1)!
	p1_len := combined.len
	combined << msgpack.encode(p2)!

	mut f := msgpack.new_framer()
	mut rest := combined
	step1 := f.feed(rest)!
	assert step1.status == .value
	assert step1.span.is_chunk == true
	assert step1.consumed == p1_len
	slice1 := f.value(rest, step1.span)
	assert slice1.data == rest.data
	assert msgpack.decode[BenchPerson](slice1)! == p1

	rest = rest[step1.consumed..]
	step2 := f.feed(rest)!
	assert step2.status == .value
	assert step2.span.is_chunk == true
	slice2 := f.value(rest, step2.span)
	assert slice2.data == rest.data
	assert msgpack.decode[BenchPerson](slice2)! == p2
	assert step2.consumed == rest.len
}

fn test_framer_one_byte_chunks_and_buffer_reuse() {
	payload := msgpack.encode(BenchPerson{'Grace', 85, 10.0, ['cobol', 'compiler']})!
	mut stream := payload.clone()
	stream << payload

	mut f := msgpack.new_framer()
	mut decoded := []BenchPerson{}
	for i := 0; i < stream.len; i++ {
		chunk := unsafe { stream[i..i + 1] }
		step := f.feed(chunk)!
		if step.status == .value {
			assert step.consumed == 1
			frame := f.value(chunk, step.span)
			decoded << msgpack.decode[BenchPerson](frame)!
			assert f.pending_bytes() == 0
		}
	}
	assert decoded.len == 2
	assert decoded[0].name == 'Grace'
	assert decoded[1].tags == ['cobol', 'compiler']
}

fn test_framer_and_unpacker_reject_malformed_wire_boundaries() {
	// 1. Unused format byte 0xc1
	mut f := msgpack.new_framer()
	if _ := f.feed([u8(0xc1)]) {
		assert false, '0xc1 must be rejected'
	} else {
		assert err is msgpack.MalformedError
	}

	// 2. Huge declared str/bin/array/map headers fail immediately against max_buffer_size
	for hdr in [
		[u8(0xdb), 0xff, 0xff, 0xff, 0xff], // str32 4 GiB
		[u8(0xc6), 0x00, 0x01, 0x00, 0x00], // bin32 64 KiB
		[u8(0xdd), 0x00, 0x01, 0x00, 0x00], // array32 65536 elems
		[u8(0xdf), 0x00, 0x01, 0x00, 0x00], // map32 65536 pairs
	] {
		mut bounded := msgpack.new_framer(max_buffer_size: 256)
		if _ := bounded.feed(hdr) {
			assert false, 'oversized header ${hdr.hex()} must fail early'
		} else {
			assert err.msg().contains('max_buffer_size')
		}
	}

	// 3. Truncated integer, float, str, and ext headers in Unpacker
	for truncated in [
		[u8(0xcc)], // uint8 missing byte
		[u8(0xcf), 1, 2, 3], // uint64 truncated
		[u8(0xca), 0, 0], // float32 truncated
		[u8(0xcb), 0, 0, 0, 0], // float64 truncated
		[u8(0xa5), `a`, `b`], // fixstr len 5 with 2 bytes
		[u8(0xd4), 0], // fixext1 missing payload
	] {
		mut u := msgpack.new_unpacker(truncated)
		if _ := u.skip_value() {
			assert false, 'truncated input ${truncated.hex()} must fail'
		} else {
			assert err is msgpack.UnexpectedEofError
		}
	}

	// 4. Timestamp ext (-1) with invalid nanoseconds (> 999_999_999)
	bad_ts := [u8(0xd7), 0xff, 0xff, 0xff, 0xff, 0xff, 0, 0, 0, 1]
	mut u_ts := msgpack.new_unpacker(bad_ts)
	if _ := u_ts.unpack_timestamp() {
		assert false, 'timestamp nanoseconds > 999999999 must fail'
	} else {
		assert err is msgpack.MalformedError
	}

	// 5. Invalid UTF-8 rejected in unpack_str_view, zero-copy views valid for good data
	bad_utf8 := [u8(0xa2), 0xed, 0xa0] // truncated surrogate
	mut u_utf8 := msgpack.new_unpacker(bad_utf8)
	if _ := u_utf8.unpack_str_view() {
		assert false, 'invalid UTF-8 must be rejected by unpack_str_view'
	} else {
		assert err is msgpack.InvalidUtf8Error
	}

	// 6. Unpacker.reset + zero-copy unpack_bin_view / unpack_str_view
	raw := msgpack.encode('hello')!
	mut u_reuse := msgpack.new_unpacker(raw)
	s_view := u_reuse.unpack_str_view()!
	assert s_view == 'hello'
	assert s_view.str == unsafe { &u8(raw.data) + 1 }

	bin_msg := msgpack.encode([u8(10), 20, 30, 40])!
	u_reuse.reset(bin_msg)
	b_view := u_reuse.unpack_bin_view()!
	assert b_view == [u8(10), 20, 30, 40]
	assert b_view.data == unsafe { &u8(bin_msg.data) + 2 }
}

fn test_deny_duplicate_keys_bitmask_and_unknown_key() {
	// Duplicate known field rejected by u64 bitmask
	dup_known := [u8(0x82), 0xa3, `a`, `g`, `e`, 10, 0xa3, `a`, `g`, `e`, 20]
	if _ := msgpack.decode[BenchPerson](dup_known, deny_duplicate_keys: true) {
		assert false, 'duplicate known key must be rejected'
	} else {
		assert err is msgpack.DuplicateKeyError
	}

	// Duplicate unknown field rejected via lazy map
	dup_unknown := [u8(0x82), 0xa3, `f`, `o`, `o`, 1, 0xa3, `f`, `o`, `o`, 2]
	if _ := msgpack.decode[BenchPerson](dup_unknown, deny_duplicate_keys: true) {
		assert false, 'duplicate unknown key must be rejected'
	} else {
		assert err is msgpack.DuplicateKeyError
	}
}
