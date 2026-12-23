package main

import "core:log"
import "core:slice"
import "core:sys/linux"
import "core:testing"
import "core:thread"

import lib "src:libclipbender"
import ext_dc "wayland:ext-data-control"
import wlr_dc "wayland:wlr-data-control"

// `read_pipe_blob` tests. This loop is the one part of the capture path that needs no compositor -- the compositor's
// only contribution is the fd -- and it is where two hangs and a buffer-padding bug have lived while the whole suite
// passed. Driving it with an ordinary `pipe2` makes all of that reachable.

// Write `chunks` into a fresh pipe from a worker thread, closing the write end when done, and return the read end.
// Threaded because a payload larger than the kernel's pipe buffer (~64 KiB) blocks the writer until a reader drains it.
pipe_with :: proc(chunks: [][]byte) -> linux.Fd {
    fds: [2]linux.Fd
    if linux.pipe2(&fds, {.CLOEXEC}) != nil {return -1}

    Writer :: struct {
        fd:     linux.Fd,
        chunks: [][]byte,
    }
    write_chunks :: proc(w: Writer) {
        for chunk in w.chunks {
            sent := 0
            for sent < len(chunk) {
                n, err := linux.write(w.fd, chunk[sent:])
                if err != .NONE || n <= 0 {break}
                sent += n
            }
        }
        linux.close(w.fd)
    }

    // `Writer` goes by value and `self_cleanup` releases the thread, so nothing here is freed by hand. Freeing either
    // one from the thread leaked: its default context frees through a different allocator than the test runner's
    // tracking one allocated from.
    thread.create_and_start_with_poly_data(Writer{fd = fds[1], chunks = chunks}, write_chunks, self_cleanup = true)

    return fds[0]
}

@(test)
test_read_pipe_blob_single_chunk :: proc(t: ^testing.T) {
    payload := transmute([]byte)string("hello world")
    buf: [dynamic]byte
    defer lib.zero_and_delete(buf)
    testing.expect(t, read_pipe_blob(pipe_with({payload}), &buf, "text/plain"))
    testing.expect(t, slice.equal(buf[:], payload), "payload should round-trip")
}

@(test)
test_read_pipe_blob_reassembles_short_reads :: proc(t: ^testing.T) {
    // Several writes arrive as separate reads, so the loop must concatenate rather than keep only the last chunk.
    buf: [dynamic]byte
    defer lib.zero_and_delete(buf)
    testing.expect(
        t,
        read_pipe_blob(
            pipe_with(
                {transmute([]byte)string("one "), transmute([]byte)string("two "), transmute([]byte)string("three")},
            ),
            &buf,
            "text/plain",
        ),
    )
    testing.expect_value(t, string(buf[:]), "one two three")
}

@(test)
test_read_pipe_blob_has_no_trailing_padding :: proc(t: ^testing.T) {
    // The loop resizes by `PIPE_READ_SIZE` then trims to what arrived. An earlier version never trimmed, so every blob
    // carried up to 64 KiB of zeroes -- which `slice.equal` dedup and every consumer would have seen as real content.
    payload := transmute([]byte)string("tiny")
    buf: [dynamic]byte
    defer lib.zero_and_delete(buf)
    testing.expect(t, read_pipe_blob(pipe_with({payload}), &buf, "text/plain"))
    testing.expect_value(t, len(buf), len(payload))
}

@(test)
test_read_pipe_blob_spans_kernel_buffer :: proc(t: ^testing.T) {
    // Larger than both `PIPE_READ_SIZE` (64 KiB) and the kernel's pipe buffer, so this genuinely exercises multiple
    // read iterations against a writer that has to block partway.
    size := lib.PIPE_READ_SIZE * 3 + 7
    payload := make([]byte, size)
    defer delete(payload)
    for &b, i in payload {b = byte(i % 251)}

    buf: [dynamic]byte
    defer lib.zero_and_delete(buf)
    testing.expect(t, read_pipe_blob(pipe_with({payload}), &buf, "application/octet-stream"))
    testing.expect_value(t, len(buf), size)
    testing.expect(t, slice.equal(buf[:], payload), "a multi-chunk payload should reassemble byte-exactly")
}

@(test)
test_read_pipe_blob_empty_payload_is_nil :: proc(t: ^testing.T) {
    // A source that closes without writing offered nothing, which is distinct from offering zero-length content: the
    // caller skips the repr rather than storing an empty one.
    buf: [dynamic]byte
    defer lib.zero_and_delete(buf)
    testing.expect(t, !read_pipe_blob(pipe_with({}), &buf, "text/plain"), "an empty payload is not a representation")
    testing.expect_value(t, len(buf), 0)
}

@(test)
test_read_pipe_blob_terminates_on_eof :: proc(t: ^testing.T) {
    // The regression guard that matters most: an earlier version resized back on EOF but never `break`ed, so it spun
    // forever after every successful read. If this test hangs rather than fails, that bug is back.
    buf: [dynamic]byte
    defer lib.zero_and_delete(buf)
    for _ in 0 ..< 20 {
        testing.expect(t, read_pipe_blob(pipe_with({transmute([]byte)string("x")}), &buf, "text/plain"))
    }
}

@(test)
test_read_pipe_blob_times_out_on_silent_writer :: proc(t: ^testing.T) {
    // Write end left open with nothing written: `poll` must time out rather than block forever. Deliberately not
    // closing the fd here is the point -- a hung source app is exactly this shape.
    //
    // The logger is silenced because the timeout logs at error level by design, and Odin's test runner fails any test
    // that emits one. Takes `READ_TIMEOUT_MS`, so this is the slowest test in the suite.
    context.logger = log.nil_logger()

    fds: [2]linux.Fd
    if linux.pipe2(&fds, {.CLOEXEC}) != nil {
        testing.fail_now(t, "pipe2 failed")
    }
    defer linux.close(fds[1])

    buf: [dynamic]byte
    defer lib.zero_and_delete(buf)
    testing.expect(t, !read_pipe_blob(fds[0], &buf, "text/plain"), "a silent writer should time out, not block")
    testing.expect_value(t, len(buf), 0)
}

// `write_pipe_blob` tests. The mirror of the above, and the place a bug hid twice: passing the whole slice to every
// write yields the correct byte *count* with the wrong bytes, so these assert content rather than length.

// `write_pipe_blob` tests. Worker writes, test reads: whichever side writes a payload larger than the pipe buffer
// blocks until the other drains. Arguments go by value because the runner installs a per-test tracking allocator, so
// allocating on one thread and freeing on another wedges it.
send_async :: proc(mime: string, data: []byte) -> (read_fd: linux.Fd, worker: ^thread.Thread, ok: bool) {
    fds: [2]linux.Fd
    if linux.pipe2(&fds, {.CLOEXEC}) != nil {return -1, nil, false}

    worker = thread.create_and_start_with_poly_data3(
    fds[1],
    mime,
    data,
    proc(write_fd: linux.Fd, mime: string, data: []byte) {
        // `uds_serve` installs this in the daemon; the test runner never calls it, and without it a write to a
        // closed reader kills the test binary with exit 141.
        ignore_sigpipe()
        write_pipe_blob(write_fd, mime, data)
        linux.close(write_fd)
    },
    )
    return fds[0], worker, true
}

// Read to EOF in the caller's context, then join the writer. Caller deletes the result.
recv_all :: proc(read_fd: linux.Fd, worker: ^thread.Thread) -> []byte {
    got: [dynamic]byte
    chunk: [4096]byte
    for {
        n, err := linux.read(read_fd, chunk[:])
        if err != .NONE || n <= 0 {break}
        append(&got, ..chunk[:n])
    }
    linux.close(read_fd)
    thread.join(worker)
    thread.destroy(worker)
    return got[:]
}

@(test)
test_write_pipe_blob_single_chunk :: proc(t: ^testing.T) {
    payload := transmute([]byte)string("hello world")
    read_fd, worker, ok := send_async("text/plain", payload)
    testing.expect(t, ok, "pipe2 failed")
    if !ok {return}

    got := recv_all(read_fd, worker)
    defer delete(got)
    testing.expect(t, slice.equal(got, payload), "payload should round-trip")
}

@(test)
test_write_pipe_blob_spans_kernel_buffer :: proc(t: ^testing.T) {
    // Larger than the 64 KiB pipe buffer, so the write resumes from `total_written`. Passing the whole slice each
    // iteration gave the right byte count and the wrong bytes, so this compares content.
    size := 64 * 1024 * 3 + 1234
    payload := make([]byte, size)
    defer delete(payload)
    for &b, i in payload {b = byte((i * 7 + i / 251) % 251)}

    read_fd, worker, ok := send_async("image/png", payload)
    testing.expect(t, ok, "pipe2 failed")
    if !ok {return}

    got := recv_all(read_fd, worker)
    defer delete(got)
    testing.expect_value(t, len(got), size)
    testing.expect(t, slice.equal(got, payload), "must reassemble byte-exactly")
}

@(test)
test_write_pipe_blob_empty_payload :: proc(t: ^testing.T) {
    read_fd, worker, ok := send_async("text/plain", []byte{})
    testing.expect(t, ok, "pipe2 failed")
    if !ok {return}

    got := recv_all(read_fd, worker)
    defer delete(got)
    testing.expect_value(t, len(got), 0)
}

@(test)
test_write_pipe_blob_survives_closed_reader :: proc(t: ^testing.T) {
    // Writing to a pipe whose reader is gone must yield EPIPE, not kill the process.
    ignore_sigpipe()
    context.logger = log.nil_logger()

    fds: [2]linux.Fd
    if linux.pipe2(&fds, {.CLOEXEC}) != nil {
        testing.fail_now(t, "pipe2 failed")
    }
    defer linux.close(fds[1])
    linux.close(fds[0])

    payload := make([]byte, 128 * 1024)
    defer delete(payload)
    write_pipe_blob(fds[1], "text/plain", payload)
}

@(test)
test_write_pipe_blob_times_out_on_stalled_receiver :: proc(t: ^testing.T) {
    // Reader open but never reading, payload larger than the buffer: `poll` must time out rather than block forever.
    // Requires O_NONBLOCK, since a blocking pipe write never returns short. Takes `PIPE_TIMEOUT_MS`.
    context.logger = log.nil_logger()

    fds: [2]linux.Fd
    if linux.pipe2(&fds, {.CLOEXEC}) != nil {
        testing.fail_now(t, "pipe2 failed")
    }
    defer linux.close(fds[0])
    defer linux.close(fds[1])

    payload := make([]byte, 512 * 1024)
    defer delete(payload)
    write_pipe_blob(fds[1], "image/png", payload)
}

// A union carrying a null pointer is not itself nil, so `handle == nil` passes a null proxy straight through to the
// destroy wrapper, which marshals it and faults. The compositor sends a null offer every time a selection is cleared.
@(test)
test_offer_is_null_sees_through_the_union :: proc(t: ^testing.T) {
    unset: Data_Control_Offer
    testing.expect(t, offer_is_null(unset), "an unset union holds no proxy")

    ext_null: Data_Control_Offer = cast(^ext_dc.data_control_offer_v1)(nil)
    testing.expect(t, ext_null == nil == false, "sanity: a union wrapping null is not itself nil")
    testing.expect(t, offer_is_null(ext_null), "ext variant carrying null must read as null")

    wlr_null: Data_Control_Offer = cast(^wlr_dc.data_control_offer_v1)(nil)
    testing.expect(t, offer_is_null(wlr_null), "wlr variant carrying null must read as null")

    // Never dereferenced -- `offer_is_null` only compares the pointer.
    live: Data_Control_Offer = cast(^ext_dc.data_control_offer_v1)(uintptr(1))
    testing.expect(t, !offer_is_null(live), "a real proxy must not read as null")
}

@(test)
test_source_is_null_sees_through_the_union :: proc(t: ^testing.T) {
    unset: Data_Control_Source
    testing.expect(t, source_is_null(unset))

    ext_null: Data_Control_Source = cast(^ext_dc.data_control_source_v1)(nil)
    testing.expect(t, source_is_null(ext_null), "ext variant carrying null must read as null")

    live: Data_Control_Source = cast(^ext_dc.data_control_source_v1)(uintptr(1))
    testing.expect(t, !source_is_null(live), "a real source must not read as null")
}

// The compositor sends a null offer when a selection is cleared, and staging it must be refused -- a staged null is
// what the debounce later reads from and what the next selection event hands to the destroy wrapper.
@(test)
test_stage_selection_refuses_a_null_offer :: proc(t: ^testing.T) {
    wl_state: Wayland_State
    selection: Selection_State

    cleared: Data_Control_Offer = cast(^ext_dc.data_control_offer_v1)(nil)
    wayland_stage_selection(&wl_state, &selection, cleared)

    testing.expect(t, !selection.offer.staged, "a cleared selection must not stage a debounce")
    testing.expect(t, offer_is_null(selection.offer.handle), "a null offer must not be stored as the live handle")
    testing.expect(t, selection.offer.mimes == nil, "a cleared selection must not take the advertised mimes")
}
