const std = @import("std");
const debug_trace = @import("../shared/debug_trace.zig");

const Allocator = std.mem.Allocator;
const paste_start_marker = "\x1b[200~";
const paste_end_marker = "\x1b[201~";

pub const Owner = enum {
    none,
    composer,
    decision_prompt,
    question_freeform,
    approval_amendment,
    auth_code,
    /// The `/login` key field or a device sign-in. Its text goes to the key
    /// field when the paste ends; a device sign-in has no text field.
    auth_picker,
};

/// How long a paste that ends on a stall may wait for its next read. A paste
/// that waits longer has lost its end marker, so it ends and the person's
/// keys are their own again.
const paste_stall_ms: i64 = 1000;

/// Whether `owner` holds a secret, which the paste wipes when it ends.
fn holdsSecret(owner: Owner) bool {
    return owner == .auth_code or owner == .auth_picker;
}

/// Whether a paste owned by `owner` ends once it stalls: a sign-in paste and a
/// composer paste. Either one is dropped, not kept in part, so a stalled
/// paste never puts half a key in the key field or half a paste in the draft.
fn endsWhenStalled(owner: Owner) bool {
    return holdsSecret(owner) or owner == .composer;
}

pub const InputLimits = struct {
    composer_bytes: usize = 8 * 1024 * 1024,
    decision_bytes: usize = 4096,

    pub fn single(max_bytes: usize) InputLimits {
        return .{
            .composer_bytes = max_bytes,
            .decision_bytes = max_bytes,
        };
    }

    pub fn forOwner(self: InputLimits, owner: Owner) usize {
        return switch (owner) {
            .composer => self.composer_bytes,
            .none, .decision_prompt, .question_freeform, .approval_amendment, .auth_code, .auth_picker => self.decision_bytes,
        };
    }
};

pub const default_input_limits: InputLimits = .{};

pub const FinalizeFailure = struct {
    owner: Owner,
    error_name: []const u8,
};

pub const ResetReason = union(enum) {
    decision_prompt_active,
    session_reset,
    shutdown,
    finalize_failed: FinalizeFailure,
    input_limit: Owner,
    invalid_utf8,
    /// `owner`'s filter removed every byte the paste brought. The owner is
    /// named here because the paste may have ended its framing already.
    unsupported_bytes: Owner,
    new_paste_stale_state,
    stalled,
};

pub const BoundaryState = enum {
    capturing,
    end_candidate,
};

pub const Settlement = union(enum) {
    none,
    finish: Finish,
};

/// A paste that ended in this delivery epoch. Bytes that followed its end
/// marker in the same epoch are never input: they may be clipboard content
/// after an end marker embedded in the paste, so they are only counted. A
/// start marker right after the end marker is the terminal's next block of
/// the same paste instead (`State.continueAfterEndMarker`).
const Finish = struct {
    dropped_suffix_bytes: usize,
    /// The whole suffix was one Return, as a terminal multiplexer's
    /// "paste and submit" sends it (`rex send --submit`). The suffix is still
    /// dropped here; the caller decides whether its context may submit.
    lone_return: bool = false,
};

/// Whether a paste owned by `owner` keeps `byte`. Other bytes are dropped
/// silently, so every paste path shares one rule for control bytes.
fn acceptsPastedByte(owner: Owner, byte: u8) bool {
    const is_printable = byte >= 32 and byte != 127;
    return switch (owner) {
        .composer => byte == '\r' or byte == '\n' or byte == '\t' or is_printable,
        .question_freeform => byte == '\r' or byte == '\n' or is_printable,
        .approval_amendment => byte == '\r' or byte == '\n' or byte == '\t' or is_printable,
        .auth_code, .auth_picker => is_printable,
        .none, .decision_prompt => false,
    };
}

pub const State = struct {
    owner: Owner = .none,
    boundary: BoundaryState = .capturing,
    /// Bytes that followed the end marker in the delivery that ended the paste.
    /// Kept through `beginHandling` so the empty-paste check can read them.
    unsafe_suffix_bytes: usize = 0,
    /// The suffix's first byte, valid while `unsafe_suffix_bytes` > 0.
    suffix_first_byte: u8 = 0,
    /// How much of a start marker came right after the end marker.
    continuation_match_len: usize = 0,
    end_match_len: usize = 0,
    end_candidate_buffer_len: usize = 0,
    end_candidate_overflow_bytes: usize = 0,
    overflow_bytes: usize = 0,
    buffer_limit: usize = std.math.maxInt(usize),
    decision_bytes: usize = 0,
    /// Payload bytes the paste carried before the owner's filter, excluding its
    /// end marker. A paste of only dropped bytes is not an empty paste.
    carried_bytes: usize = 0,
    /// When a delivery last brought this paste new bytes, from the caller's
    /// clock, and how many bytes the paste had seen then.
    last_bytes_ms: i64 = 0,
    seen_bytes_at_last: usize = 0,
    /// Every byte the paste has seen, its end marker included.
    seen_bytes: usize = 0,
    buffer: std.ArrayList(u8) = .empty,

    pub fn deinit(self: *State, alloc: Allocator) void {
        self.resetWithTrace(.shutdown);
        self.buffer.deinit(alloc);
    }

    pub fn active(self: *const State) bool {
        return self.owner != .none;
    }

    pub fn begin(self: *State, owner: Owner, max_buffer_len: usize) void {
        self.resetWithTrace(.new_paste_stale_state);
        self.owner = owner;
        self.buffer_limit = max_buffer_len;
    }

    /// Records that the open paste started at `now_ms`.
    pub fn noteStarted(self: *State, now_ms: i64) void {
        self.last_bytes_ms = now_ms;
        self.seen_bytes_at_last = self.seen_bytes;
    }

    /// Whether the open paste ends at `now_ms` because no bytes came for too
    /// long. Each check that finds new bytes since the last one moves the
    /// paste's clock to `now_ms`, so the clock follows the bytes however the
    /// caller reads and settles them.
    pub fn stalled(self: *State, now_ms: i64) bool {
        if (!self.active() or !endsWhenStalled(self.owner)) return false;
        if (self.boundary == .end_candidate) return false;
        return self.quietFor(now_ms, paste_stall_ms);
    }

    /// Whether a paste that ended, followed so far only by the start of a
    /// start marker, has had no bytes for too long. Its own text came whole,
    /// so every owner stops waiting then and keeps it
    /// (`stopAwaitingContinuation`).
    pub fn continuationStalled(self: *State, now_ms: i64) bool {
        if (!self.active() or self.boundary != .end_candidate or !self.awaitsContinuation()) return false;
        return self.quietFor(now_ms, paste_stall_ms);
    }

    /// Ends the wait for a start marker after the end marker. The bytes it
    /// matched stay counted as dropped suffix, so the next settlement
    /// finishes the paste. Returns whether the paste was waiting.
    pub fn stopAwaitingContinuation(self: *State) bool {
        if (self.boundary != .end_candidate or !self.awaitsContinuation()) return false;
        self.continuation_match_len = 0;
        return true;
    }

    /// Whether no bytes came for `quiet_ms` up to `now_ms`. A check that
    /// finds new bytes since the last one moves the clock to `now_ms`.
    fn quietFor(self: *State, now_ms: i64, quiet_ms: i64) bool {
        if (self.seen_bytes != self.seen_bytes_at_last) {
            self.noteStarted(now_ms);
            return false;
        }
        return now_ms - self.last_bytes_ms >= quiet_ms;
    }

    pub fn ingestDecodedSlice(
        self: *State,
        alloc: Allocator,
        bytes: []const u8,
    ) Allocator.Error!void {
        std.debug.assert(self.boundary == .capturing);
        if (self.owner == .none) return;
        self.seen_bytes +|= bytes.len;
        for (bytes, 0..) |byte, index| {
            self.captureByte(alloc, byte) catch |err| {
                // The bytes after the one that failed came with the paste
                // too, so a drop trace counts them.
                self.carried_bytes +|= bytes.len - index - 1;
                return err;
            };
        }
    }

    pub fn consumeByte(
        self: *State,
        alloc: Allocator,
        byte: u8,
    ) Allocator.Error!void {
        self.seen_bytes +|= 1;
        switch (self.boundary) {
            .capturing => {},
            .end_candidate => {
                if (self.advanceContinuationMatcher(byte)) self.continueAfterEndMarker();
                return;
            },
        }

        switch (self.owner) {
            .none => return,
            .decision_prompt => {},
            .composer, .question_freeform, .approval_amendment, .auth_code, .auth_picker => {
                if (byte == 0x1b) {
                    self.end_candidate_buffer_len = self.buffer.items.len;
                    self.end_candidate_overflow_bytes = self.overflow_bytes;
                }
            },
        }
        try self.captureByte(alloc, byte);

        if (!self.advanceEndMatcher(byte)) return;

        switch (self.owner) {
            .none => {},
            .decision_prompt => self.decision_bytes -|= paste_end_marker.len,
            .composer, .question_freeform, .approval_amendment, .auth_code, .auth_picker => {
                self.buffer.items.len = @min(
                    self.buffer.items.len,
                    self.end_candidate_buffer_len,
                );
                self.overflow_bytes = self.end_candidate_overflow_bytes;
                self.carried_bytes -|= paste_end_marker.len;
            },
        }
        self.end_match_len = 0;
        self.end_candidate_buffer_len = 0;
        self.end_candidate_overflow_bytes = 0;
        self.boundary = .end_candidate;
    }

    pub fn settleDeliveryEpoch(self: *const State) Settlement {
        if (!self.active()) return .none;
        return switch (self.boundary) {
            .capturing => .none,
            // A read can cut the next block's start marker, so the paste
            // waits for the rest of it.
            .end_candidate => if (self.awaitsContinuation())
                .none
            else
                .{ .finish = .{
                    .dropped_suffix_bytes = self.unsafe_suffix_bytes,
                    .lone_return = self.unsafe_suffix_bytes == 1 and (self.suffix_first_byte == '\r' or self.suffix_first_byte == '\n'),
                } },
        };
    }

    /// Whether every byte after the end marker so far begins a start marker.
    fn awaitsContinuation(self: *const State) bool {
        return self.continuation_match_len > 0;
    }

    pub fn byteCount(self: *const State) usize {
        return switch (self.owner) {
            .none => 0,
            .decision_prompt => self.decision_bytes,
            .composer, .question_freeform, .approval_amendment, .auth_code, .auth_picker => self.buffer.items.len,
        };
    }

    pub fn attemptedBytes(self: *const State) usize {
        return self.buffer.items.len +| self.overflow_bytes;
    }

    /// Ends framing while retaining captured bytes and the suffix count for
    /// synchronous handling.
    pub fn beginHandling(self: *State) void {
        self.owner = .none;
        self.boundary = .capturing;
        self.continuation_match_len = 0;
        self.end_match_len = 0;
        self.end_candidate_buffer_len = 0;
        self.end_candidate_overflow_bytes = 0;
    }

    /// Clears a capture after its bytes have been handled successfully.
    pub fn finishHandled(self: *State) void {
        self.clearRetainingCapacity();
    }

    pub fn finishSecretHandled(self: *State) void {
        self.clearRetainingCapacity();
        if (self.buffer.capacity > 0) std.crypto.secureZero(u8, self.buffer.allocatedSlice());
    }

    pub fn resetSecretWithTrace(self: *State, reason: ResetReason) void {
        std.debug.assert(holdsSecret(self.owner));
        self.resetWithTrace(reason);
    }

    /// Logs any discarded capture before returning to the inactive state.
    /// A dropped paste's trace counts every byte it brought, before the
    /// owner's filter and its limit (`carried_bytes`), whatever the reason.
    pub fn resetWithTrace(self: *State, reason: ResetReason) void {
        const clear_secret = holdsSecret(self.owner);
        switch (reason) {
            .finalize_failed => |failure| {
                if (self.carried_bytes > 0) {
                    debug_trace.logf(
                        "input",
                        "{s} paste dropped bytes={d} reason=finalize_failed error={s}",
                        .{ ownerLabel(failure.owner), self.carried_bytes, failure.error_name },
                    );
                }
            },
            .input_limit => |owner| {
                debug_trace.logf(
                    "input",
                    "{s} paste dropped bytes={d} reason=input_limit",
                    .{ ownerLabel(owner), self.carried_bytes },
                );
            },
            .invalid_utf8 => {
                if (self.carried_bytes > 0) {
                    debug_trace.logf(
                        "input",
                        "{s} paste dropped bytes={d} reason=invalid_utf8",
                        .{ ownerLabel(self.owner), self.carried_bytes },
                    );
                }
            },
            .unsupported_bytes => |owner| debug_trace.logf(
                "input",
                "{s} paste dropped bytes={d} reason=unsupported_bytes",
                .{ ownerLabel(owner), self.carried_bytes },
            ),
            .stalled => debug_trace.logf(
                "input",
                "{s} paste dropped bytes={d} reason=stalled",
                .{ ownerLabel(self.owner), self.carried_bytes },
            ),
            .new_paste_stale_state => {
                if (self.decision_bytes > 0) {
                    debug_trace.logf(
                        "input",
                        "decision prompt paste dropped bytes={d} reason=new_paste_stale_state",
                        .{self.decision_bytes},
                    );
                }
                if (self.carried_bytes > 0) {
                    debug_trace.logf(
                        "input",
                        "{s} paste dropped bytes={d} reason=new_paste_stale_state",
                        .{ ownerLabel(self.owner), self.carried_bytes },
                    );
                }
            },
            .decision_prompt_active, .session_reset, .shutdown => {
                switch (self.owner) {
                    .decision_prompt => debug_trace.logf(
                        "input",
                        "decision prompt paste dropped bytes={d} reason={s}",
                        .{ self.decision_bytes, resetReasonName(reason) },
                    ),
                    .composer, .question_freeform, .approval_amendment, .auth_code, .auth_picker => {
                        if (self.carried_bytes > 0) {
                            debug_trace.logf(
                                "input",
                                "{s} paste dropped bytes={d} reason={s}",
                                .{ ownerLabel(self.owner), self.carried_bytes, resetReasonName(reason) },
                            );
                        }
                    },
                    .none => {},
                }
            },
        }

        self.clearRetainingCapacity();
        if (clear_secret and self.buffer.capacity > 0) {
            std.crypto.secureZero(u8, self.buffer.allocatedSlice());
        }
    }

    fn clearRetainingCapacity(self: *State) void {
        self.owner = .none;
        self.boundary = .capturing;
        self.unsafe_suffix_bytes = 0;
        self.continuation_match_len = 0;
        self.end_match_len = 0;
        self.end_candidate_buffer_len = 0;
        self.end_candidate_overflow_bytes = 0;
        self.overflow_bytes = 0;
        self.buffer_limit = std.math.maxInt(usize);
        self.decision_bytes = 0;
        self.carried_bytes = 0;
        self.last_bytes_ms = 0;
        self.seen_bytes_at_last = 0;
        self.seen_bytes = 0;
        self.buffer.clearRetainingCapacity();
    }

    fn captureByte(
        self: *State,
        alloc: Allocator,
        byte: u8,
    ) Allocator.Error!void {
        switch (self.owner) {
            .none => return,
            .decision_prompt => self.decision_bytes +|= 1,
            .composer, .question_freeform, .approval_amendment, .auth_code, .auth_picker => {
                self.carried_bytes +|= 1;
                const captured_byte: u8 = if (self.owner == .question_freeform and byte == '\t')
                    ' '
                else
                    byte;
                if (acceptsPastedByte(self.owner, captured_byte)) try self.keepByte(alloc, captured_byte);
            },
        }
    }

    /// Keeps a byte the owner takes, or counts it past the buffer's limit.
    fn keepByte(self: *State, alloc: Allocator, byte: u8) Allocator.Error!void {
        if (self.buffer.items.len >= self.buffer_limit) {
            self.overflow_bytes +|= 1;
            return;
        }
        // A secret's buffer takes its whole limit up front, so growth never
        // gives back a block that held part of it.
        if (holdsSecret(self.owner) and self.buffer.capacity < self.buffer_limit) {
            try self.buffer.ensureTotalCapacityPrecise(alloc, self.buffer_limit);
        }
        try self.buffer.append(alloc, byte);
    }

    /// Counts `byte` as suffix, and says whether the suffix is now exactly a
    /// start marker. Only a start marker with nothing before it continues
    /// the paste; any other byte keeps the whole suffix dropped.
    fn advanceContinuationMatcher(self: *State, byte: u8) bool {
        const opens_suffix = self.unsafe_suffix_bytes == self.continuation_match_len;
        if (self.unsafe_suffix_bytes == 0) self.suffix_first_byte = byte;
        self.unsafe_suffix_bytes +|= 1;
        if (!opens_suffix or byte != paste_start_marker[self.continuation_match_len]) {
            self.continuation_match_len = 0;
            return false;
        }
        self.continuation_match_len += 1;
        return self.continuation_match_len == paste_start_marker.len;
    }

    /// Some terminals, such as iTerm2, VS Code's terminal and Neovim's
    /// `:terminal`, send one large paste as back-to-back bracketed blocks.
    /// The next block's bytes are paste text, never keys, so they join this
    /// paste.
    fn continueAfterEndMarker(self: *State) void {
        debug_trace.logf(
            "input",
            "paste continued owner={s} bytes={d} reason=start_marker_after_end_marker",
            .{ @tagName(self.owner), self.byteCount() },
        );
        self.boundary = .capturing;
        self.unsafe_suffix_bytes = 0;
        self.continuation_match_len = 0;
    }

    fn advanceEndMatcher(self: *State, byte: u8) bool {
        if (byte == 0x1b) {
            self.end_match_len = 1;
            return false;
        }
        if (self.end_match_len == 0) return false;
        if (byte != paste_end_marker[self.end_match_len]) {
            self.end_match_len = 0;
            return false;
        }

        self.end_match_len += 1;
        return self.end_match_len == paste_end_marker.len;
    }
};

fn resetReasonName(reason: ResetReason) []const u8 {
    return switch (reason) {
        .decision_prompt_active => "decision_prompt_active",
        .session_reset => "session_reset",
        .shutdown => "shutdown",
        .finalize_failed => "finalize_failed",
        .input_limit => "input_limit",
        .invalid_utf8 => "invalid_utf8",
        .unsupported_bytes => "unsupported_bytes",
        .new_paste_stale_state => "new_paste_stale_state",
        .stalled => "stalled",
    };
}

fn ownerLabel(owner: Owner) []const u8 {
    return switch (owner) {
        .none, .composer => "composer",
        .decision_prompt => "decision prompt",
        .question_freeform => "question freeform",
        .approval_amendment => "approval amendment",
        .auth_code => "authorization code",
        .auth_picker => "sign-in",
    };
}
