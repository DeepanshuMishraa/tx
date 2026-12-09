const std = @import("std");
const gateway_client = @import("../../gateway/client.zig");
const permission_auto_classifier = @import("../../core/permissions/auto_classifier.zig");
const debug_trace = @import("../../core/shared/debug_trace.zig");
const types = @import("../../core/shared/types.zig");
const vercel_protocol = @import("../../gateway/vercel_protocol.zig");
const vercel_model_policy = @import("../../gateway/vercel_model_policy.zig");
const model_capabilities = @import("../../core/config/model_capabilities.zig");
const typesafe_permission_reviewer = @import("typesafe_permission_reviewer.zig");
const token_pass = @import("../../core/gateway/token_pass.zig");
const token_pass_team = @import("../../core/gateway/token_pass_team.zig");

const Allocator = std.mem.Allocator;

const single_transport_attempt: usize = 1;
const reviewer_model = "openai/gpt-5.6-luna";

const StreamFn = *const fn (
    *anyopaque,
    Allocator,
    []const u8,
    ?[]const u8,
    []const u8,
    usize,
    []const u8,
    []const u8,
    std.Io.Clock.Timestamp,
    *gateway_client.DeliveryCertainty,
    *std.atomic.Value(bool),
) anyerror!gateway_client.StreamResult;

var default_stream_ctx: u8 = 0;

const GatewayConfig = struct {
    api_key: ?[]const u8,
    credential_source: ?types.CredentialSource = null,
    team: ?[]const u8 = null,
    chat_url: []const u8,
    cancel_flag: ?*std.atomic.Value(bool) = null,
    /// The session's routing; the review sends what a side request sends.
    routing: model_capabilities.GatewayRouting = .{},
    stream_ctx: *anyopaque = @ptrCast(&default_stream_ctx),
    stream_fn: StreamFn = streamGatewayReviewer,
};

pub const provider = permission_auto_classifier.Provider{ .review_fn = reviewGateway };

fn reviewGateway(
    _: ?*anyopaque,
    alloc: Allocator,
    input: permission_auto_classifier.ProviderInput,
    request: permission_auto_classifier.ReviewRequest,
) anyerror!permission_auto_classifier.ParseOutcome {
    return reviewGatewayWithStream(alloc, input, request, @ptrCast(&default_stream_ctx), streamGatewayReviewer);
}

fn reviewGatewayWithStream(
    alloc: Allocator,
    input: permission_auto_classifier.ProviderInput,
    request: permission_auto_classifier.ReviewRequest,
    stream_ctx: *anyopaque,
    stream_fn: StreamFn,
) anyerror!permission_auto_classifier.ParseOutcome {
    // AI Gateway gets only a sign-in it takes, even from a caller that
    // skips `Classifier.withProvider` (R4.8). The Jev route below can send
    // the same sign-in through AI Gateway, so the check comes first.
    if (permission_auto_classifier.refusedSignIn(.gateway, input.credential_source)) |refused| return refused;
    // The review_model setting (or TX_REVIEW_MODEL) overrides the reviewer
    // model. typesafeai/jev selects the TypeSafe System One reviewer; any
    // other value stays on this gateway chat path with that model id. Every
    // composition site selects this provider, so the override covers
    // interactive, ask, and subagent reviews uniformly. Without one, a
    // session on a Token Pass model of a team with Token Pass is reviewed by
    // a Token Pass model, so its reviews stay on Token Pass credit too.
    const team = token_pass_team.snapshot();
    const selected = selectedReviewerModel(input.reviewer_model, request.review_turn.model, &team);
    if (typesafe_permission_reviewer.isJevModelId(selected)) {
        debug_trace.logf("permission", "event=auto_review_provider_selected provider={s}", .{typesafe_permission_reviewer.review_model_id});
        return typesafe_permission_reviewer.review(null, alloc, input, request);
    }
    return reviewGatewayConfig(.{
        .api_key = if (input.credential_source == .host_managed) null else input.credential,
        .credential_source = input.credential_source,
        .team = input.tenant,
        .chat_url = input.endpoint,
        .cancel_flag = input.cancel_flag,
        .routing = input.gateway_routing,
        .stream_ctx = stream_ctx,
        .stream_fn = stream_fn,
    }, alloc, request, selected);
}

fn selectedReviewerModel(override: []const u8, session_model: []const u8, team: *const token_pass.Team) []const u8 {
    if (override.len > 0) return override;
    return token_pass.modelForSideCall(.review, session_model, reviewer_model, team);
}

fn reviewGatewayConfig(
    config: GatewayConfig,
    alloc: Allocator,
    request: permission_auto_classifier.ReviewRequest,
    model: []const u8,
) !permission_auto_classifier.ParseOutcome {
    var local = config;
    var reviewer = permission_auto_classifier.Reviewer.withTransportModel(
        .{
            .context = @ptrCast(&local),
            .send_fn = sendGatewayReview,
            .build_fn = buildGatewayReview,
        },
        local.cancel_flag,
        permission_auto_classifier.Reviewer.default_timeout_ms,
        model,
    );
    // Only the gateway chat reviewer reads the user's stored answers by handle.
    reviewer.reads_stored_results = true;
    return reviewer.review(alloc, request);
}

fn buildGatewayReview(
    raw_config: *anyopaque,
    alloc: Allocator,
    model: []const u8,
    tools_json: []const u8,
    instructions: []const types.ChatMessage,
    messages: []const types.ChatMessage,
    follow_up: []const types.ChatMessage,
    target_call_id: []const u8,
    deadline: std.Io.Clock.Timestamp,
    cancel_flag: *std.atomic.Value(bool),
) ![]u8 {
    const config: *const GatewayConfig = @ptrCast(@alignCast(raw_config));
    // No later request shares a review's prefix: the review data sits inside
    // the policy instructions. A cache write would only add its premium.
    return vercel_protocol.buildGatewayPendingToolReviewRequestBodyWithMaxOutputTokens(
        alloc,
        tools_json,
        instructions,
        messages,
        follow_up,
        target_call_id,
        config.routing.apply(.{
            .skip_cache_writes = vercel_model_policy.takesPromptCacheOptions(model),
            .single_system_message = vercel_model_policy.singleSystemMessage(model),
        }, .side),
        2048,
        deadline,
        cancel_flag,
    );
}

const OwnedStream = struct {
    stream: gateway_client.StreamResult,
};

fn deinitOwnedStream(raw_ctx: *anyopaque, alloc: Allocator) void {
    const owned: *OwnedStream = @ptrCast(@alignCast(raw_ctx));
    owned.stream.deinit(alloc);
    alloc.destroy(owned);
}

fn sendGatewayReview(
    raw_ctx: *anyopaque,
    alloc: Allocator,
    model: []const u8,
    payload: []const u8,
    deadline: std.Io.Clock.Timestamp,
    cancel_flag: *std.atomic.Value(bool),
) error{OutOfMemory}!permission_auto_classifier.TransportOutcome {
    const config: *GatewayConfig = @ptrCast(@alignCast(raw_ctx));
    debug_trace.logf(
        "permission",
        "event=auto_review_transport_start model={s} retry_count={d}",
        .{ model, single_transport_attempt },
    );
    if (cancel_flag.load(.seq_cst)) return .cancelled;
    if ((config.api_key == null and config.credential_source != .host_managed) or config.chat_url.len == 0) {
        debug_trace.logf("permission", "event=auto_review_transport result=failed kind=sign_in reason=missing_gateway_config", .{});
        return .{ .failed = .{ .kind = .sign_in, .error_name = "missing_gateway_config" } };
    }

    var delivery = gateway_client.DeliveryCertainty.init();
    var stream = config.stream_fn(
        config.stream_ctx,
        alloc,
        config.api_key orelse "",
        config.team,
        model,
        single_transport_attempt,
        config.chat_url,
        payload,
        deadline,
        &delivery,
        cancel_flag,
    ) catch |err| return mapTransportError(err, cancel_flag);
    var stream_owned = true;
    defer if (stream_owned) stream.deinit(alloc);

    if (cancel_flag.load(.seq_cst)) {
        return .cancelled;
    }
    if (stream.status != .ok) {
        const failure = permission_auto_classifier.TransportFailure.ofHttpStatus(@backingInt(stream.status), stream.retry_after_seconds);
        debug_trace.logf(
            "permission",
            "event=auto_review_transport result=failed kind={s} http_status={d}",
            .{ @tagName(failure.kind), failure.http_status },
        );
        return .{ .failed = failure };
    }
    if (permission_auto_classifier.TransportFailure.ofFinishReason(stream.completion.finish_reason)) |failure| {
        debug_trace.logf(
            "permission",
            "event=auto_review_transport result=failed kind={s} reason={s}",
            .{ @tagName(failure.kind), failure.error_name },
        );
        return .{ .failed = failure };
    }
    debug_trace.logf(
        "permission",
        "event=auto_review_transport result=completion finish_reason={s} tool_calls={d} content_bytes={d}",
        .{
            if (stream.completion.finish_reason) |reason| @tagName(reason) else "absent",
            stream.completion.tool_calls.len,
            if (stream.completion.content) |content| content.len else 0,
        },
    );

    const owned = try alloc.create(OwnedStream);
    owned.* = .{ .stream = stream };
    stream_owned = false;
    return .{ .completion = .{
        .completion = owned.stream.completion,
        .context = @ptrCast(owned),
        .deinit_fn = deinitOwnedStream,
    } };
}

fn mapTransportError(
    err: anyerror,
    cancel_flag: *std.atomic.Value(bool),
) error{OutOfMemory}!permission_auto_classifier.TransportOutcome {
    if (err == error.OutOfMemory) return error.OutOfMemory;
    const outcome = permission_auto_classifier.TransportOutcome.ofSendError(err, cancel_flag.load(.seq_cst), gateway_client.networkFailureCause(err));
    const failure = switch (outcome) {
        .failed => |failure| failure,
        else => return outcome,
    };
    debug_trace.logf(
        "permission",
        "event=auto_review_transport result=failed kind={s} reason=transport_error error={s}",
        .{ @tagName(failure.kind), @errorName(err) },
    );
    return .{ .failed = failure };
}

fn streamGatewayReviewer(
    _: *anyopaque,
    alloc: Allocator,
    api_key: []const u8,
    team: ?[]const u8,
    model: []const u8,
    retry_count: usize,
    chat_url: []const u8,
    payload: []const u8,
    deadline: std.Io.Clock.Timestamp,
    delivery: *gateway_client.DeliveryCertainty,
    cancel_flag: *std.atomic.Value(bool),
) !gateway_client.StreamResult {
    return gateway_client.streamGatewayRequiredToolCompletionBounded(
        alloc,
        .{
            .api_key = if (api_key.len > 0) api_key else null,
            .team = team,
            .model = model,
            .retry_count = retry_count,
            .chat_url = chat_url,
            .payload = payload,
            .delivery = delivery,
        },
        deadline,
        cancel_flag,
    );
}
