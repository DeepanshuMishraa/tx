//! Sorts an error from a model-list fetch into a catalog failure. A cut-off
//! answer is malformed and retryable, a broken answer is malformed and not
//! retryable, a cancel is a cancellation, and anything else is a retryable
//! transport failure.
const std = @import("std");
const model_catalog = @import("../core/gateway/model_catalog.zig");
const http_decompress = @import("../core/shared/http_decompress.zig");

/// An answer cut off before its end. A retry can get the whole answer.
const cut_off_answer_errors = [_]anyerror{
    error.HttpChunkTruncated,
    error.HttpRequestTruncated,
    error.EndOfStream,
    error.HttpBodyCutOff,
};

/// An answer that arrived but cannot be read, other than the std decoder
/// errors. A retry gets the same answer.
const broken_answer_errors = [_]anyerror{
    error.HttpHeadersInvalid,
    error.HttpHeadersOversize,
    error.HttpConnectionHeaderUnsupported,
    error.HttpHeaderContinuationsUnsupported,
    error.HttpTransferEncodingUnsupported,
    error.InvalidContentLength,
    error.HttpContentEncodingUnsupported,
    error.UnsupportedCompressionMethod,
    error.HttpChunkInvalid,
};

/// Decoder errors that do not mean a broken answer: a failed input read, an
/// answer cut off before its end, and tx's own zstd buffer sizes.
const decoder_errors_not_broken = [_][]const u8{
    "ReadFailed",
    "EndOfStream",
    "OutputBufferUndersize",
    "InputBufferUndersize",
};

/// The error sets of the gzip, deflate, and zstd decoders.
const decoder_error_sets = .{
    std.compress.flate.Decompress.Error,
    http_decompress.ZstdError,
};

pub fn classify(err: anyerror) model_catalog.Failure {
    if (err == error.Cancelled) return .{ .category = .cancellation };
    if (isCutOff(err)) return .{ .category = .malformed_response, .retryable = true };
    if (isBroken(err)) return .{ .category = .malformed_response };
    return .{ .category = .transport, .retryable = true };
}

/// The wait before the one retry of a cut-off answer.
const cut_off_retry_wait_ns: u64 = 250 * std.time.ns_per_ms;

/// The wait before the next try, or null when the call must not try again.
/// `tries_made` counts the tries already made, starting at 1. A cut-off answer
/// gets one retry; a broken answer, a refused connection, and every later try
/// get none. The caller handles cancellation.
pub fn retryWaitNs(err: anyerror, tries_made: u32) ?u64 {
    if (tries_made != 1) return null;
    const failure = classify(err);
    if (failure.category != .malformed_response or !failure.retryable) return null;
    return cut_off_retry_wait_ns;
}

fn isCutOff(err: anyerror) bool {
    for (cut_off_answer_errors) |cut_off| {
        if (err == cut_off) return true;
    }
    return false;
}

fn isBroken(err: anyerror) bool {
    for (broken_answer_errors) |broken| {
        if (err == broken) return true;
    }
    inline for (decoder_error_sets) |Set| {
        inline for (@typeInfo(Set).error_set.error_names.?) |name| {
            if (comptime !isExcludedDecoderError(name)) {
                if (err == @field(Set, name)) return true;
            }
        }
    }
    return false;
}

fn isExcludedDecoderError(comptime name: []const u8) bool {
    inline for (decoder_errors_not_broken) |excluded| {
        if (comptime std.mem.eql(u8, excluded, name)) return true;
    }
    return false;
}
