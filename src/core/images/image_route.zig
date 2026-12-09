//! How images reach the model on one request.
//!
//! `step` is the whole decision: given the turn's state and one event, it
//! returns the next state and the effects to run. It performs no I/O and reads
//! no clock, environment, or global. The orchestrator is its shell: it runs
//! each effect and feeds the result back as an event.
//!
//! `tests/tla/image_route/spec/ImageRoute.tla` models `step` action for
//! action, and `abstract` maps a state onto that model's variables. The laws
//! below are the model's properties; `tests/tla/image_route/design/DESIGN.md`
//! lists where each one is enforced.
//!
//! Outside its tests, this file imports only `std`, so the JSON-lines
//! harness in `tests/tla/drivers/image_route/` can build it on its own.

/// Whether the selected model takes images inline.
pub const Support = enum {
    /// The catalog was unavailable or did not list the model.
    unknown,
    /// The catalog lists the model without vision.
    non_native,
    /// The catalog lists the model with vision.
    native,
};

/// What the model catalog said about one model.
pub const CatalogView = union(enum) {
    /// The catalog could not be read: unreachable, refused, or malformed.
    down,
    /// The catalog was read and does not list the model.
    missing,
    listed: Tags,

    pub const Tags = struct {
        vision: bool,
        file_input: bool,
    };
};

/// Images reach the model inline exactly when the catalog lists `vision`.
///
/// tx sends every image, user or tool, in an AI SDK `file` part with an
/// `image/*` media type, which is the AI Gateway's vision input. The
/// catalog's `file-input` tag covers documents such as PDFs and says nothing
/// about images, so it plays no part here.
pub fn supportFromCatalog(view: CatalogView) Support {
    return switch (view) {
        .down, .missing => .unknown,
        .listed => |tags| if (tags.vision) .native else .non_native,
    };
}

/// Where the turn's user images go.
pub const Route = enum {
    /// Inline, as file parts.
    native,
    /// Through the vision tool, as text.
    fallback,
    /// Nowhere: a request with user images fails.
    unavailable,
};

/// How the request offers the vision tool.
pub const VisionMode = enum {
    unavailable,
    optional,
    required,
};

/// What happens to the images already in the request's history: tool
/// images, and user images from earlier turns, which follow the same rule.
pub const ToolImages = enum {
    /// The history has none.
    none,
    /// They go inline.
    attached,
    /// Withheld; the model is told to call the vision tool.
    withheld_fallback,
    /// Withheld; the model is told no image path exists.
    withheld_dead_end,
    /// Withheld; the model is told support could not be confirmed.
    withheld_unknown,
};

pub const FailReason = enum {
    /// Images attached this turn, and the catalog could not confirm image input.
    capability_unknown,
    /// Images attached this turn, a model without vision, and no vision tool.
    no_native_image,
};

/// What the shell knows about the request it is about to send. Only flags:
/// image bytes never enter the core.
pub const Request = struct {
    /// The user attached images this turn. Only these can fail a request.
    user_images: bool,
    /// The history holds user images from earlier turns that the session
    /// still has. They are attached or withheld like tool images, so an old
    /// image never blocks a new turn.
    earlier_images: bool,
    /// Some images attached this turn still wait for the model's first look.
    pending_images: bool,
    /// The request history holds tool images the session still has.
    tool_images: bool,
    /// The vision tool is configured and registered.
    fallback: bool,
    /// The catalog is known to be unreachable right now.
    catalog_down: bool,
};

pub const State = struct {
    /// The turn's one capability snapshot. Every decision reads it.
    support: Support = .unknown,
    /// This turn already asked for capabilities.
    resolved: bool = false,
    /// This turn already told the user the catalog is down.
    notified: bool = false,
    /// The request waiting for the capability reply.
    pending: ?Request = null,
};

pub const Event = union(enum) {
    /// A turn starts with the capabilities the shell holds. It also ends
    /// whatever the previous turn left: a reply still owed is dropped.
    turn_started: Support,
    /// The shell has built a request's history and is about to send it.
    request_ready: Request,
    /// The reply to `resolve_capabilities`.
    capabilities_resolved: Support,
};

/// One request's image handling, all read from one support value.
pub const Decision = struct {
    route: Route,
    mode: VisionMode,
    tool_images: ToolImages,
    earlier_images: ToolImages,
};

pub const Effect = union(enum) {
    /// Ask the catalog again, then send `capabilities_resolved`.
    resolve_capabilities,
    /// Tell the user once that tool images wait on the catalog.
    notify_catalog_down,
    /// Send the request as decided.
    send: Decision,
    /// Fail the turn without sending.
    fail: FailReason,
};

pub const max_effects = 2;

pub const Output = struct {
    state: State,
    buffer: [max_effects]Effect = undefined,
    len: usize = 0,

    pub fn effects(self: *const Output) []const Effect {
        return self.buffer[0..self.len];
    }
};

pub fn step(state: State, event: Event) Output {
    return switch (event) {
        .turn_started => |support| .{ .state = .{ .support = support } },
        .request_ready => |request| onRequest(state, request),
        .capabilities_resolved => |support| onResolved(state, support),
    };
}

fn onRequest(state: State, request: Request) Output {
    if (state.pending != null) {
        // Delivered while a reply is owed: the reply answers the newest
        // request, and nothing runs twice.
        var next = state;
        next.pending = request;
        return .{ .state = next };
    }
    if (state.support == .unknown and !state.resolved and hasImages(request)) {
        var next = state;
        next.resolved = true;
        next.pending = request;
        return withEffects(next, &.{.resolve_capabilities});
    }
    return decide(state, request);
}

fn onResolved(state: State, support: Support) Output {
    // A reply nothing waits for, stale or duplicated, changes nothing.
    const request = state.pending orelse return .{ .state = state };
    var next = state;
    next.support = support;
    next.pending = null;
    return decide(next, request);
}

fn decide(state: State, request: Request) Output {
    const chosen = decision(state.support, request);
    if (request.user_images and chosen.route == .unavailable) {
        const reason: FailReason = if (state.support == .unknown) .capability_unknown else .no_native_image;
        return withEffects(state, &.{.{ .fail = reason }});
    }
    if (withholdsUnknown(chosen) and request.catalog_down and !state.notified) {
        var next = state;
        next.notified = true;
        return withEffects(next, &.{ .notify_catalog_down, .{ .send = chosen } });
    }
    return withEffects(state, &.{.{ .send = chosen }});
}

fn hasImages(request: Request) bool {
    return request.user_images or request.earlier_images or request.tool_images;
}

fn withholdsUnknown(chosen: Decision) bool {
    return chosen.tool_images == .withheld_unknown or chosen.earlier_images == .withheld_unknown;
}

/// The image handling `support` implies for `request`.
pub fn decision(support: Support, request: Request) Decision {
    const route: Route = switch (support) {
        .native => .native,
        .unknown => .unavailable,
        .non_native => if (request.fallback) .fallback else .unavailable,
    };
    const mode: VisionMode = if (route != .fallback)
        .unavailable
    else if (request.pending_images)
        .required
    else
        .optional;
    return .{
        .route = route,
        .mode = mode,
        .tool_images = held(request.tool_images, support, route),
        .earlier_images = held(request.earlier_images, support, route),
    };
}

/// How images already in the history travel when `present`: inline only to
/// a model the catalog lists with vision, and otherwise withheld with the
/// reason the model needs to act on.
fn held(present: bool, support: Support, route: Route) ToolImages {
    if (!present) return .none;
    return switch (support) {
        .native => .attached,
        .unknown => .withheld_unknown,
        .non_native => if (route == .fallback) .withheld_fallback else .withheld_dead_end,
    };
}

fn withEffects(state: State, list: []const Effect) Output {
    var out: Output = .{ .state = state, .len = list.len };
    @memcpy(out.buffer[0..list.len], list);
    return out;
}

/// The spec's view of a state: `support`, `resolved`, `notified`, and
/// `pending` as a sequence of at most one request.
pub const Abstract = struct {
    support: Support,
    resolved: bool,
    notified: bool,
    pending: []const Request,
};

/// Maps `state` onto the variables of `ImageRoute.tla`. The result borrows
/// `state`.
pub fn abstract(state: *const State) Abstract {
    return .{
        .support = state.support,
        .resolved = state.resolved,
        .notified = state.notified,
        .pending = if (state.pending) |*request| request[0..1] else &.{},
    };
}
