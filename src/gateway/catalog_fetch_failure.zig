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
/// answer cut off before its end, and fx's own zstd buffer sizes.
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

fn expectClassified(err: anyerror, category: model_catalog.FailureCategory, retryable: bool) !void {
    const failure = classify(err);
    try std.testing.expectEqual(category, failure.category);
    try std.testing.expectEqual(retryable, failure.retryable);
}

test "catalog fetch failures split unreadable answers from connection failures" {
    inline for (decoder_error_sets) |Set| {
        inline for (@typeInfo(Set).error_set.error_names.?) |name| {
            const err: anyerror = @field(Set, name);
            if (comptime !std.mem.eql(u8, name, "ReadFailed")) {
                if (err == error.OutputBufferUndersize or err == error.InputBufferUndersize) {
                    try expectClassified(err, .transport, true);
                } else {
                    try expectClassified(err, .malformed_response, isCutOff(err));
                }
            }
        }
    }
    try expectClassified(error.HttpChunkTruncated, .malformed_response, true);
    try expectClassified(error.EndOfStream, .malformed_response, true);
    try expectClassified(error.HttpBodyCutOff, .malformed_response, true);
    try expectClassified(error.HttpRequestTruncated, .malformed_response, true);
    const broken = [_]anyerror{
        error.BadGzipHeader,
        error.WrongGzipChecksum,
        error.HttpChunkInvalid,
        error.HttpHeadersInvalid,
        error.HttpConnectionHeaderUnsupported,
        error.HttpHeaderContinuationsUnsupported,
        error.HttpTransferEncodingUnsupported,
        error.InvalidContentLength,
    };
    for (broken) |err| try expectClassified(err, .malformed_response, false);
    for (broken_answer_errors) |err| try expectClassified(err, .malformed_response, false);
    try expectClassified(error.OutputBufferUndersize, .transport, true);
    try expectClassified(error.InputBufferUndersize, .transport, true);
    try expectClassified(error.ConnectionRefused, .transport, true);
    try expectClassified(error.ReadFailed, .transport, true);
    try expectClassified(error.Cancelled, .cancellation, false);
}

test "a cut-off first try gets one retry after the cut-off wait" {
    try std.testing.expectEqual(@as(?u64, 250 * std.time.ns_per_ms), retryWaitNs(error.HttpBodyCutOff, 1));
}

test "a cut-off second try gets no retry" {
    try std.testing.expectEqual(@as(?u64, null), retryWaitNs(error.HttpBodyCutOff, 2));
}

test "a broken first try gets no retry" {
    try std.testing.expectEqual(@as(?u64, null), retryWaitNs(error.BadGzipHeader, 1));
}

test "a refused first try gets no retry" {
    try std.testing.expectEqual(@as(?u64, null), retryWaitNs(error.ConnectionRefused, 1));
}
