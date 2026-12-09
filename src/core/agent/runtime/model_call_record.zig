//! The record of one settled model request, which Ctrl+O shows where it
//! happened (`types.ModelCallRecord`). Pure: the caller says when the
//! request started and when it settled.

const std = @import("std");
const types = @import("../../shared/types.zig");
const agent_stream_provider = @import("../stream_provider.zig");
const served_model = @import("../../config/served_model.zig");

/// Takes each settled request's record from a caller that makes model
/// requests outside the turn loop, such as compaction. The record borrows
/// its strings for the call; a sink that keeps it copies it.
pub const Sink = struct {
    context: *anyopaque,
    record_fn: *const fn (context: *anyopaque, record: types.ModelCallRecord) void,
    /// Who the requests go to, as the record names it.
    provider: []const u8,
    /// Whether the requests go to a custom connection, the only kind whose
    /// reply's model name tx compares with the requested one.
    custom_connection: bool = false,

    pub fn record(self: Sink, value: types.ModelCallRecord) void {
        self.record_fn(self.context, value);
    }
};

/// Keeps a reply's model name on the record only for a custom connection.
/// AI Gateway and the built-in providers name their own models, which tx
/// does not compare.
pub fn gateServedModel(record: *types.ModelCallRecord, custom_connection: bool) void {
    if (!custom_connection) record.served_model = null;
}

/// `ofResult` for a request a sink makes, with its served model gated by the
/// sink's connection kind.
pub fn ofSinkResult(
    sink: Sink,
    model: []const u8,
    purpose: types.ModelCallPurpose,
    started_ms: i64,
    settled_ms: i64,
    result: *const agent_stream_provider.Result,
    stop_requested: bool,
) types.ModelCallRecord {
    var record = ofResult(sink.provider, model, purpose, started_ms, settled_ms, result, stop_requested);
    gateServedModel(&record, sink.custom_connection);
    return record;
}

/// The record of a request that settled with a result, borrowing its
/// strings. Provider text that `types.validModelCallText` refuses is left
/// out, so a record never fails its own checks when saved or replayed. A
/// stop asked for while it streamed (`stop_requested`) makes what came so
/// far a cancelled call.
pub fn ofResult(
    provider: []const u8,
    model: []const u8,
    purpose: types.ModelCallPurpose,
    started_ms: i64,
    settled_ms: i64,
    result: *const agent_stream_provider.Result,
    stop_requested: bool,
) types.ModelCallRecord {
    var record: types.ModelCallRecord = .{
        .at_ms = settled_ms,
        .elapsed_ms = elapsed(started_ms, settled_ms),
        .purpose = purpose,
        .provider = provider,
        .model = model,
    };
    switch (result.*) {
        .completed => |*completed| {
            const completion = completed.completion;
            record.generation_id = checked(completion.generation_id);
            record.served_by = checked(completion.resolved_provider);
            record.served_model = servedAnswer(model, completion.served_model);
            if (completion.finish_reason) |reason| record.finish = @tagName(reason);
            record.input_tokens = completion.usage.input_tokens;
            record.output_tokens = completion.usage.output_tokens;
            if (stop_requested) record.outcome = .cancelled;
        },
        .failed => |*failure| {
            record.outcome = .failed;
            record.failure = @tagName(failure.kind);
            if (failure.retry_after_seconds) |seconds| record.retry_after_s = std.math.cast(u32, seconds);
        },
    }
    return record;
}

/// The record of a request that ended in an error instead of a result:
/// cancelled when it was stopped, failed otherwise.
pub fn ofError(
    provider: []const u8,
    model: []const u8,
    purpose: types.ModelCallPurpose,
    started_ms: i64,
    settled_ms: i64,
    cancelled: bool,
    err: anyerror,
) types.ModelCallRecord {
    return .{
        .at_ms = settled_ms,
        .elapsed_ms = elapsed(started_ms, settled_ms),
        .purpose = purpose,
        .outcome = if (cancelled) .cancelled else .failed,
        .provider = provider,
        .model = model,
        .failure = if (cancelled) null else @errorName(err),
    };
}

/// A clock that steps back never makes a negative duration.
fn elapsed(started_ms: i64, settled_ms: i64) u64 {
    return @intCast(@max(settled_ms - started_ms, 0));
}

fn checked(text: ?[]const u8) ?[]const u8 {
    const value = text orelse return null;
    return if (types.validModelCallText(value)) value else null;
}

/// The reply's model when it differs from the requested one, else null. The
/// record keeps only a different answer, as the notice and `tx ask --json` do.
fn servedAnswer(requested: []const u8, reply: ?[]const u8) ?[]const u8 {
    const served = checked(reply) orelse return null;
    return if (served_model.differs(requested, served)) served else null;
}
