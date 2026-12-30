module msgpack

const default_framer_buf_cap = 4096

// FrameSpan locates a complete, validated MessagePack value returned by Framer.feed.
// When `is_chunk` is true, the value lies zero-copy inside `chunk[start..end]`.
// Otherwise it lies in the framer's internal reusable carry buffer `[start..end]`.
pub struct FrameSpan {
pub:
	is_chunk bool
	start    int
	end      int
}

// FrameStatus reports whether Framer.feed produced a complete value or needs
// more input bytes.
pub enum FrameStatus {
	value
	need_more
}

// FrameStep is the result of one Framer.feed step.
pub struct FrameStep {
pub:
	status   FrameStatus
	span     FrameSpan
	consumed int
}

// Framer incrementally splits arbitrary MessagePack byte chunks (including
// 1-byte reads and concatenated multi-value streams) into complete, validated
// MessagePack frames with bounded memory:
// - Values contained inside a single chunk are returned as zero-copy `FrameSpan`
//   slices pointing directly into `chunk` (0 copies, 0 heap allocations).
// - Values spanning chunk boundaries accumulate only the active in-flight
//   frame in a pre-sized reusable carry buffer.
// (Inspired by Blood's `std.json.Framer` / `msgpack.Framer`.)
pub struct Framer {
	opts DecodeOpts
mut:
	buf         []u8
	scan        int
	pending     i64
	in_progress bool
}

// new_framer creates a Framer with a pre-sized carry buffer.
pub fn new_framer(opts DecodeOpts) Framer {
	cap := if opts.max_buffer_size > 0 && opts.max_buffer_size < default_framer_buf_cap {
		opts.max_buffer_size
	} else {
		default_framer_buf_cap
	}
	return Framer{
		opts: opts
		buf:  []u8{cap: cap}
	}
}

// reset returns the framer to its idle state while retaining the carry buffer's
// allocated capacity.
pub fn (mut f Framer) reset() {
	f.buf.clear()
	f.scan = 0
	f.pending = 0
	f.in_progress = false
}

// pending_bytes returns the number of buffered bytes for an in-flight split frame.
@[inline]
pub fn (f &Framer) pending_bytes() int {
	return if f.in_progress { f.buf.len } else { 0 }
}

// value returns the zero-copy byte slice corresponding to `span` from the most
// recent `feed` call.
@[inline]
pub fn (f &Framer) value(chunk []u8, span FrameSpan) []u8 {
	if span.is_chunk {
		if span.start >= 0 && span.start <= span.end && span.end <= chunk.len {
			return unsafe { chunk[span.start..span.end] }
		}
		return []u8{}
	}
	if span.start >= 0 && span.start <= span.end && span.end <= f.buf.len {
		return unsafe { f.buf[span.start..span.end] }
	}
	return []u8{}
}

// feed advances framing across `chunk`. Callers should slice `chunk = chunk[step.consumed..]`
// whenever `step.status == .value` to drain any remaining frames in `chunk`.
pub fn (mut f Framer) feed(chunk []u8) !FrameStep {
	if chunk.len == 0 {
		return FrameStep{
			status: .need_more
		}
	}
	max_buf := f.opts.max_buffer_size
	if !f.in_progress {
		mut u := Unpacker{
			data:    chunk
			opts:    f.opts
			cur:     0
			pending: 1
		}
		u.skip_pending() or {
			if err !is UnexpectedEofError {
				return err
			}
			if err is UnexpectedEofError {
				if max_buf > 0 && i64(u.cur) + err.need > i64(max_buf) {
					return error('msgpack: a value exceeds max_buffer_size (${max_buf} bytes)')
				}
			}
			if max_buf > 0 && chunk.len >= max_buf {
				return error('msgpack: a value exceeds max_buffer_size (${max_buf} bytes)')
			}
			f.buf.clear()
			unsafe { f.buf.push_many(chunk.data, chunk.len) }
			f.scan = u.cur
			f.pending = u.pending
			f.in_progress = true
			return FrameStep{
				status:   .need_more
				consumed: chunk.len
			}
		}
		if max_buf > 0 && u.cur > max_buf {
			return error('msgpack: a value exceeds max_buffer_size (${max_buf} bytes)')
		}
		return FrameStep{
			status:   .value
			span:     FrameSpan{
				is_chunk: true
				start:    0
				end:      u.cur
			}
			consumed: u.cur
		}
	}

	prev_len := f.buf.len
	unsafe { f.buf.push_many(chunk.data, chunk.len) }
	mut u := Unpacker{
		data:    f.buf
		opts:    f.opts
		cur:     f.scan
		pending: f.pending
	}
	u.skip_pending() or {
		if err !is UnexpectedEofError {
			f.reset()
			return err
		}
		if err is UnexpectedEofError {
			if max_buf > 0 && i64(u.cur) + err.need > i64(max_buf) {
				f.reset()
				return error('msgpack: a value exceeds max_buffer_size (${max_buf} bytes)')
			}
		}
		if max_buf > 0 && f.buf.len >= max_buf {
			f.reset()
			return error('msgpack: a value exceeds max_buffer_size (${max_buf} bytes)')
		}
		f.scan = u.cur
		f.pending = u.pending
		return FrameStep{
			status:   .need_more
			consumed: chunk.len
		}
	}
	if max_buf > 0 && u.cur > max_buf {
		f.reset()
		return error('msgpack: a value exceeds max_buffer_size (${max_buf} bytes)')
	}
	f.in_progress = false
	f.scan = 0
	f.pending = 0
	return FrameStep{
		status:   .value
		span:     FrameSpan{
			is_chunk: false
			start:    0
			end:      u.cur
		}
		consumed: u.cur - prev_len
	}
}
