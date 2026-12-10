//! One-shot, reference-counted completion signal built on `std.Io.Event`.
//!
//! Because `std.Io.Event.reset` is unsafe while any waiter could still be
//! returning from `wait`, each asynchronous wait allocates a fresh `Signal`
//! that transitions `.unset -> .is_set` at most once. Both producer and
//! waiters hold a reference (`acquire`/`release`); whichever drops the last
//! reference destroys the `Signal`, preventing use-after-free when a waiter
//! cancels before the producer fires.
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

pub const Signal = struct {
    event: Io.Event = .unset,
    refs: std.atomic.Value(u32) = .init(1),

    /// Allocate a new unset signal with reference count 1 (owned by the caller).
    pub fn create(gpa: Allocator) Allocator.Error!*Signal {
        const s = try gpa.create(Signal);
        s.* = .{};
        return s;
    }

    /// Increment the reference count and return `s` for convenient hand-off.
    pub fn acquire(s: *Signal) *Signal {
        const prev = s.refs.fetchAdd(1, .monotonic);
        std.debug.assert(prev > 0);
        return s;
    }

    /// Decrement the reference count and destroy `s` when the last reference drops.
    pub fn release(s: *Signal, gpa: Allocator) void {
        if (s.refs.fetchSub(1, .acq_rel) == 1) {
            gpa.destroy(s);
        }
    }

    /// Mark the signal fired and wake all current and future waiters. Idempotent.
    pub fn fire(s: *Signal, io: Io) void {
        s.event.set(io);
    }

    pub fn isSet(s: *const Signal) bool {
        return s.event.isSet();
    }

    /// Block until `fire` is called or the calling `Io` task is cancelled.
    pub fn wait(s: *Signal, io: Io) Io.Cancelable!void {
        return s.event.wait(io);
    }

    /// Block until `fire` is called without introducing a cancellation point.
    pub fn waitUncancelable(s: *Signal, io: Io) void {
        s.event.waitUncancelable(io);
    }
};

const testing = std.testing;

test "Signal: basic fire and wait, idempotent fire" {
    const sig = try Signal.create(testing.allocator);
    defer sig.release(testing.allocator);
    try testing.expect(!sig.isSet());
    sig.fire(testing.io);
    sig.fire(testing.io);
    try testing.expect(sig.isSet());
    try sig.wait(testing.io);
    sig.waitUncancelable(testing.io);
}

test "Signal: concurrent fire wakes waiter, producer releases first" {
    const sig = try Signal.create(testing.allocator);
    defer sig.release(testing.allocator);

    const producer = struct {
        fn run(s: *Signal, io: Io, gpa: Allocator) void {
            defer s.release(gpa);
            s.fire(io);
        }
    }.run;

    var fut = try testing.io.concurrent(producer, .{ sig.acquire(), testing.io, testing.allocator });
    try sig.wait(testing.io);
    fut.await(testing.io);
    try testing.expect(sig.isSet());
}

test "Signal: cancelled waiter releases before producer fires without UAF" {
    const sig = try Signal.create(testing.allocator);
    const gate = try Signal.create(testing.allocator);
    defer gate.release(testing.allocator);

    const waiter = struct {
        fn run(s: *Signal, io: Io, gpa: Allocator) bool {
            defer s.release(gpa);
            s.wait(io) catch |e| return e == error.Canceled;
            return false;
        }
    }.run;

    var fut = try testing.io.concurrent(waiter, .{ sig.acquire(), testing.io, testing.allocator });
    // Cancel waiter immediately while signal is unset; waiter drops its ref.
    const was_cancelled = fut.cancel(testing.io);
    try testing.expect(was_cancelled);
    // Producer still owns its ref and can safely fire and release afterwards.
    sig.fire(testing.io);
    sig.release(testing.allocator);
}
