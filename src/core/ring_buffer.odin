package core

import "core:sync"

RING_BUFFER_CAPACITY :: 16384
RING_BUFFER_MASK     :: RING_BUFFER_CAPACITY - 1

Ring_Buffer :: struct {
	data:      [RING_BUFFER_CAPACITY]f32,
	write_pos: u32,
	read_pos:  u32,
}

ring_init :: proc(rb: ^Ring_Buffer) {
	sync.atomic_store_explicit(&rb.write_pos, 0, .Relaxed)
	sync.atomic_store_explicit(&rb.read_pos, 0, .Relaxed)
}

ring_reset :: proc(rb: ^Ring_Buffer) {
	w := sync.atomic_load_explicit(&rb.write_pos, .Acquire)
	sync.atomic_store_explicit(&rb.read_pos, w, .Release)
}

ring_available_read :: proc "contextless" (rb: ^Ring_Buffer) -> u32 {
	w := sync.atomic_load_explicit(&rb.write_pos, .Acquire)
	r := sync.atomic_load_explicit(&rb.read_pos, .Relaxed)
	return w - r
}

ring_available_write :: proc "contextless" (rb: ^Ring_Buffer) -> u32 {
	w := sync.atomic_load_explicit(&rb.write_pos, .Relaxed)
	r := sync.atomic_load_explicit(&rb.read_pos, .Acquire)
	return RING_BUFFER_CAPACITY - (w - r)
}

ring_write :: proc "contextless" (rb: ^Ring_Buffer, src: [^]f32, count: u32) -> u32 {
	if count == 0 {
		return 0
	}
	w := sync.atomic_load_explicit(&rb.write_pos, .Relaxed)
	r := sync.atomic_load_explicit(&rb.read_pos, .Acquire)
	free_space := RING_BUFFER_CAPACITY - (w - r)
	to_write := min(count, free_space)
	if to_write == 0 {
		return 0
	}

	idx := w & RING_BUFFER_MASK
	first_chunk := min(to_write, RING_BUFFER_CAPACITY - idx)
	for i in 0 ..< first_chunk {
		rb.data[idx + i] = src[i]
	}
	second_chunk := to_write - first_chunk
	for i in 0 ..< second_chunk {
		rb.data[i] = src[first_chunk + i]
	}

	sync.atomic_store_explicit(&rb.write_pos, w + to_write, .Release)
	return to_write
}

ring_read :: proc "contextless" (rb: ^Ring_Buffer, dst: [^]f32, count: u32) -> u32 {
	n := ring_peek(rb, dst, count)
	ring_skip(rb, n)
	return n
}

// Copies samples without removing them. Only the reading thread may call this.
ring_peek :: proc "contextless" (rb: ^Ring_Buffer, dst: [^]f32, count: u32) -> u32 {
	to_read := min(count, ring_available_read(rb))
	if to_read == 0 {
		return 0
	}

	r := sync.atomic_load_explicit(&rb.read_pos, .Relaxed)
	idx := r & RING_BUFFER_MASK
	first_chunk := min(to_read, RING_BUFFER_CAPACITY - idx)
	for i in 0 ..< first_chunk {
		dst[i] = rb.data[idx + i]
	}
	second_chunk := to_read - first_chunk
	for i in 0 ..< second_chunk {
		dst[first_chunk + i] = rb.data[i]
	}
	return to_read
}

// Removes samples. Only the reading thread may call this, with at most ring_available_read samples.
ring_skip :: proc "contextless" (rb: ^Ring_Buffer, count: u32) {
	r := sync.atomic_load_explicit(&rb.read_pos, .Relaxed)
	sync.atomic_store_explicit(&rb.read_pos, r + count, .Release)
}

ring_trim_backlog :: proc "contextless" (rb: ^Ring_Buffer, max_buffered: u32) -> u32 {
	w := sync.atomic_load_explicit(&rb.write_pos, .Acquire)
	r := sync.atomic_load_explicit(&rb.read_pos, .Relaxed)
	avail := w - r
	if avail <= max_buffered {
		return 0
	}
	drop := avail - max_buffered
	sync.atomic_store_explicit(&rb.read_pos, r + drop, .Release)
	return drop
}
