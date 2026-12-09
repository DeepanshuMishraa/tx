//! tx's side of the MCP engine. One thread owns the engine, which is
//! single-threaded: other threads send it requests through a queue, wake it,
//! and read copied status snapshots. The owner turns tx's MCP config into the
//! engine's servers (`config.zig`), keeps sign-in credentials
//! (`credentials.zig`), and runs logins on a loopback listener (`login.zig`).
//!
//! TLA+ models: `tests/tla/mcp_host/HostLifecycle.tla`,
//! `tests/tla/mcp_host/SignIn.tla`, `tests/tla/mcp_host/SharedLogins.tla`, and
//! `tests/tla/mcp_host/ElicitationRouting.tla`.

const std = @import("std");
const fmt_rt = @import("../shared/fmt_rt.zig");
const builtin = @import("builtin");
const build_options = @import("build_options");
const observation = @import("../agent/runtime/observation.zig");
const mcp = @import("../../mcp/mcp.zig");
const process_door = @import("process_door.zig");
const tls_roots = @import("../shared/tls_roots.zig");
const mcp_contract = @import("../mcp/mcp_contract.zig");
const io_mod = @import("../shared/io.zig");
const host_target = @import("../hosts/target.zig");
const mods = if (build_options.libtx) struct {} else @import("../mods/mods.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const net_proxy = @import("../shared/net_proxy.zig");
const text_utils = @import("../shared/text_utils.zig");
const url_opener = @import("../hosts/url_opener.zig");
const secret = @import("../auth/secret.zig");
const config = @import("config.zig");
const credentials = @import("credentials.zig");
const kept_sign_outs = @import("kept_sign_outs.zig");
const login_words = @import("login_words.zig");
const sign_in_events = @import("sign_in_events.zig");
const loopback = @import("login.zig");
const elicitation = @import("../mcp/elicitation.zig");
const core_mrtr = @import("../mcp/mrtr.zig");
const tool_mcp_runtime = @import("../tooling/tool_mcp_runtime.zig");
const json_decode = @import("../shared/json_decode.zig");
const json_depth = @import("../shared/json_depth.zig");
const shared_servers = @import("shared_servers.zig");
const dropped_tools = @import("dropped_tools.zig");
const share_key = @import("share_key.zig");

const Allocator = std.mem.Allocator;
const engine = mcp.engine;

/// A login waits this long for the browser to come back.
const login_timeout_ms: i64 = 5 * 60 * 1000;
/// A new login waits this long for the server to answer a request with it,
/// past the engine's own start timeout: the owner ends the sign-in then.
const confirm_wait_ms: i64 = 45 * 1000;
/// How long after a refused new login the saved login that the host takes back is the one from
/// before it. The next request, status or verb takes it back within moments; a login saved by
/// another tx after this long is a new login, and tx says so.
const refusal_pickup_ms: i64 = 30 * 1000;
/// The longest the owner sleeps; a `wake` ends it sooner.
const idle_wait_ms: u32 = 1000;
/// How long a logout waits for its revocation, as the engine's `close` does.
const revoke_wait_ms: i64 = 2000;
/// How long a sent refresh waits for its answer, the engine's own timeout,
/// which `config.zig` keeps for every server: the longest step a refresh
/// lock's holder takes between its stamps (`credentials.Store.refreshHolderStopped`).
const refresh_answer_ms: i64 = (@FieldType(mcp.engine.Options, "timeouts"){}).refresh_ms;
/// How often a refresh waiting for that lock tries it again.
const refresh_retry_ms: u32 = 20;

/// For a program that exits next: every stdio server it
/// runs gets SIGTERM and nothing waits, so quitting takes no longer with
/// servers than without. Hosts, their threads, and their memory are left to
/// the exiting process, and a logout already waited for its revocation.
pub fn signalServersForExit() void {
    if (comptime host_target.is_wasm) return;
    mcp.stdio.signalAllForExit(io_mod.getIo());
}

/// Retired runtimes, in the whole program, from when they were replaced until
/// their servers are gone and the host that holds them is freed: still in use by
/// calls that began on them, or stopping on a thread of their own (`Host.stop`).
/// Until then, no other runtime takes a request that could start a server, so one
/// never runs twice.
var retiring: std.atomic.Value(u32) = .init(0);
/// How often a held runtime looks again.
const retiring_wait_ms: u32 = 50;

fn retireStarted() void {
    _ = retiring.fetchAdd(1, .acq_rel);
}

/// A retired runtime's servers are gone and its memory is freed: the others may start theirs.
pub fn retireEnded() void {
    _ = retiring.fetchSub(1, .acq_rel);
}

/// How often a wait for the retired runtimes looks again, in milliseconds.
const retire_poll_ms: u32 = 5;

/// Waits until every retired runtime's servers are gone and its host is freed.
pub fn waitRetired() void {
    while (retiring.load(.acquire) != 0) io_mod.sleep(@as(u64, retire_poll_ms) * std.time.ns_per_ms);
}

/// `waitRetired` for a test that must fail instead of hang: whether every retired runtime's servers are gone and its
/// host is freed within `limit_ms`. Not in any other build.
pub fn retiredGoneWithin(limit_ms: u32) bool {
    if (!builtin.is_test) @compileError("retiredGoneWithin is for tests");
    var waited: u32 = 0;
    while (retiring.load(.acquire) != 0) : (waited += retire_poll_ms) {
        if (waited >= limit_ms) return false;
        io_mod.sleep(@as(u64, retire_poll_ms) * std.time.ns_per_ms);
    }
    return true;
}

pub const State = enum {
    idle,
    connecting,
    ready,
    retrying,
    failed,
    disabled,
    waiting_for_approval,
    rejected,
    unsupported,
    missing_env,
    invalid_env,
};

pub const Status = struct {
    name: []const u8,
    source: mcp_contract.ConfigSource,
    mod_name: ?[]const u8 = null,
    transport: mcp_contract.McpTransport,
    state: State,
    version: ?[]const u8 = null,
    tools: usize = 0,
    last_error: ?[]const u8 = null,
    /// Why tx refused the last tool list the server answered, in the words of `mcp.tools.Refusal`, which may name
    /// the HTTP status tx read: set only for a server that is `ready`. It is no failure of the server, so
    /// `last_error` stays empty. An older accepted list is still served: `tools` counts it. The engine only lends
    /// the words, so `publish` copies them into the snapshot and `statusesNow` copies them into each caller's
    /// allocator, like the other strings.
    tools_error: ?[]const u8 = null,
    /// The HTTP status behind `tools_error` when its words say the server is temporarily unavailable (429, 503), else
    /// 0: `tx mcp show` and the `/mcp` screen say "unavailable (HTTP n)" for it. A number, so every copy carries it.
    tools_unavailable: u16 = 0,
    /// A `ready` server's first tool list is on its way: `tools` says 0 only because none came yet. The `/mcp` menu
    /// shows its row as loading.
    tools_pending: bool = false,
    /// How many tools of the list tx left out of what the model gets, by reason, for a server that is `ready`: the ones
    /// the engine skipped (`mcp.tools.Store.addPage`) and the ones the host's reading refuses (`dropped_tools`). Plain
    /// counts, so every copy of a `Status` carries them as it is.
    dropped: mcp.tools.Dropped = .{},
    needs_login: bool = false,
    signed_in: bool = false,
    /// A login is under way: from `/mcp login` until it signs in, fails,
    /// or expires, through the requests before its address comes, and the
    /// request that checks the new login.
    signing_in: bool = false,
    /// Why the server needs a login, once it does. Its words come from
    /// `login_words`; `last_error` holds them for a refused login.
    reason: login_words.Reason = .{},
    /// The variable a `missing_env` or `invalid_env` server names.
    missing: ?[]const u8 = null,
    /// What the server told tx to tell the model about it.
    instructions: ?[]const u8 = null,
};

pub const Tool = struct { name: []const u8, raw: []const u8 };

/// How a logout ended.
pub const Logout = struct {
    /// Why the saved login couldn't be removed, if it couldn't: this tx is
    /// signed out, but every other tx, and the next one, still has it.
    kept: ?anyerror = null,
    revocation: Revocation = .none,
    /// An `.unconfirmed` revocation is kept, and tx sends it again later
    /// (`kept_sign_outs.zig`).
    retry_later: bool = false,

    /// What the server did with the login's tokens.
    pub const Revocation = enum {
        /// No revocation went out, as when its authorization server takes
        /// none: the tokens stay valid there until they expire.
        none,
        /// The server answered the revocation with a 2xx, so the tokens no
        /// longer work there (RFC 7009 section 2.2).
        confirmed,
        /// It answered otherwise, not within `revoke_wait_ms`, or the
        /// request couldn't be sent: the tokens may still work there.
        unconfirmed,
    };
};

pub const ToolsResult = union(enum) {
    tools: []Tool,
    needs_login,
    /// The server could not list its tools; the reason.
    failed: []const u8,
    unknown_server,
};

pub const CallResult = union(enum) {
    result: struct { content: []const u8, structured: ?[]const u8, is_error: bool },
    /// The server answered with a protocol error; `message` is a JSON string literal.
    /// `data` is what the server gave to explain it, as JSON text bounded by
    /// `data_cap`; null when it gave none, gave null, or the error is a -32042.
    failure: struct { code: i64, message: []const u8, data: ?[]const u8 = null },
    /// The call ended without an answer. `why`: the server's failure, when
    /// the call ended because its start failed. `too_large`: the server
    /// answered with more than tx reads in one message, so tx kept none of
    /// it, and restarted a stdio server or dropped an HTTP reply.
    ended: struct { outcome: engine.Outcome, maybe_ran: bool, timed_out: bool, why: ?[]const u8 = null, too_large: ?TooLarge = null },
    unknown_server,

    /// What tx did with a reply larger than it reads in one message.
    pub const TooLarge = enum { restarted, dropped };
};

/// A question an MCP server asks during a call, for tx's question UI.
pub const Question = struct {
    server: []const u8,
    /// MCP's `inputRequests` object: each key with its `elicitation/create`
    /// request. Empty for a 2026 round, which gives `requests`.
    input_requests_json: []const u8,
    /// A 2026 round's requests as the engine read them, in order: slices of the
    /// server's own bytes, valid while the question is asked.
    requests: []const core_mrtr.RawRequest = &.{},
    /// The version the server speaks, which decides how a form's schema reads.
    version: ?[]const u8,
    /// Set while the user waits for a 2025 server to complete the URLs they
    /// opened: the owner completes it, and the question closes.
    url_wait: ?*const tool_mcp_runtime.LegacyUrlCompletionSignal = null,
};

/// Asks a call's questions on the caller's thread. Returns the
/// `inputResponses` object in `alloc`, or null to decline.
pub const Asker = struct {
    context: *anyopaque,
    ask: *const fn (context: *anyopaque, alloc: Allocator, question: Question) anyerror!?[]u8,
};

pub const Notice = union(enum) {
    /// The URL to sign in at; opened in the browser when the login asked for that.
    authorize: struct { server: []const u8, url: []const u8 },
    signed_in: []const u8,
    /// The login is new and kept, but the request that checks it didn't show
    /// whether the server takes the token (no answer, a 5xx, a 403 that isn't a
    /// step-up): a failure that isn't a refusal.
    signed_in_unchecked: []const u8,
    sign_in_failed: struct { server: []const u8, reason: []const u8 },
    needs_login: []const u8,
    /// A new login couldn't be saved: it works in this process only.
    not_saved: struct { server: []const u8, reason: []const u8 },
};

/// Called on the owner thread; the slices in a notice are valid for the call.
pub const Notify = struct {
    context: *anyopaque,
    notice: *const fn (context: *anyopaque, notice: Notice) void,
};

// libtx has no mods. Every `struct {}` is its own type, so the stub is named
// once and every signature that passes a mod pin set or the mods root uses it.
const LibtxNone = struct {};
pub const ModPinsArg = if (build_options.libtx) LibtxNone else ?*mods.ModPins;
pub const ModsRootArg = if (build_options.libtx) LibtxNone else ?[]const u8;

pub const Options = struct {
    client_version: []const u8,
    /// Where sign-in credentials are kept. `.detect` names the home whose
    /// store the owner thread picks lazily with `credentials.Store.detect`
    /// when an HTTP server needs it, so `start` never waits for the Keychain
    /// and stdio-only configs never touch it.
    credentials: union(enum) { detect: []const u8, store: credentials.Store },
    /// The workspace whose `.mcp.json` servers keep their own logins.
    workspace_root: []const u8 = "",
    notify: ?Notify = null,
    /// The questions tx's UI on this surface can ask, declared to servers so
    /// they only ask those.
    questions: elicitation.Capabilities = .{},
    /// Where a 2025 server's URL completions go: ACP sends the editor
    /// `elicitation/complete`.
    url_completions: ?tool_mcp_runtime.LegacyUrlCompletionSink = null,
    /// The surface takes slash commands, as tx's shell does, so the model
    /// tells the user to sign in with `/mcp login NAME`, not in a terminal.
    slash_commands: bool = false,
    /// How long a server may hold nothing before it stops; 0 never.
    idle_ms: u32 = 0,
    /// Sharing MCP servers with other tx sessions through one owner process.
    /// Null runs every server here, as before.
    share: ?Share = null,
    /// Enabled mod pins held by the runtime while loaded or serving (`tests/tla/mods/ModServe.tla` ServersPinned).
    mod_pins: ModPinsArg = if (build_options.libtx) .{} else null,
    mods_root: ModsRootArg = if (build_options.libtx) .{} else null,
};

/// Where this session's shared servers come from.
pub const Share = struct {
    /// The profile's folder: `~/.tx`, or `$TX_HOME`.
    tx_home: []const u8,
    /// Whether this session may start an owner; a test serves one instead.
    spawn_owner: bool = true,
};

/// The gate's limits for an idle limit: a server quiet for that long has
/// stayed up, so a limit below `stable_ms` lowers it too, and an idle stop
/// never waits on it (`tests/tla/mcp/Engine.tla` IdleFire).
pub const Error = Allocator.Error || error{
    UnknownServer,
    /// Only HTTP servers sign in.
    NotHttp,
    /// The server is held back; its status says why.
    Held,
    /// No login is waiting for the browser.
    NotSigningIn,
    /// The runtime is stopping.
    Stopped,
    /// The caller's cancel flag ended the request.
    Cancelled,
    /// The terminal the question was asked on hung up.
    TerminalHungUp,
    /// The engine refused the request; the trace says why.
    Failed,
    /// The server already runs as many calls as its engine takes at once, so
    /// the call was not sent and can go again once one ends.
    ServerFull,
    /// The saved sign-ins can't be read, damaged or saved by a newer tx, so a
    /// sign-in or sign-out changes nothing.
    CredentialStoreUnreadable,
    /// Another program holds the sign-in's fixed callback port.
    CallbackPortInUse,
};

/// A logout waiting for its revocation's answer.
const PendingLogout = struct {
    server: usize,
    request: *Request,
    deadline_ms: i64,
    /// The kept sign-out whose revocation this waits for: forgotten once the
    /// server confirms it, else it stays kept for a later retry
    /// (`kept_sign_outs.zig`).
    kept: ?KeptSignOut = null,
};

/// A sign-out a logout kept before it sent its revocation, with this tx's
/// lease on it (`kept_sign_outs.keep`).
const KeptSignOut = struct {
    /// Owned by the runtime's allocator; free it with `deinit`.
    token: []u8,
    lease: kept_sign_outs.Lease,

    fn deinit(k: KeptSignOut, gpa: Allocator) void {
        secret.zeroAndFree(gpa, k.token);
    }
};

const Request = struct {
    observation: ?observation.McpCall = null,
    kind: Kind,
    /// Results are allocated with it; the caller doesn't use it while waiting.
    alloc: Allocator,
    done: std.Io.Event = .unset,
    result: Outcome = .none,
    /// Freed by the owner once handled; set for requests the owner posts itself.
    owned: bool = false,
    /// The browser's address a login task posted, until a login takes it.
    owned_url: ?[]u8 = null,
    /// A call's way to ask the user, on the caller's thread.
    asker: ?Asker = null,
    /// Where the call's progress notes go, on the caller's thread.
    progress: ?mcp_contract.ProgressSink = null,
    /// The latest note the owner left for the caller; its message is r.gpa's.
    note: ?mcp_contract.Progress = null,
    /// Guarded by `Runtime.mutex`: a question waiting for the caller to ask.
    question: ?Pending = null,
    /// Set by the owner before a logout ends: why the saved login stayed.
    logout_kept: ?anyerror = null,
    /// Set by the owner before a logout ends: what the server did with the
    /// revocation.
    logout_revocation: Logout.Revocation = .none,
    /// Set by the owner before a logout ends: its `Logout.retry_later`.
    logout_retry_later: bool = false,
    /// Set by the caller of `logout`: what a refused revocation does with its
    /// kept sign-out's lease.
    logout_failed_lease: kept_sign_outs.FailedLease = .hold,
    /// Owner thread only: tx declined the server's question, so the call's
    /// cancellation is tx's answer, not the user's.
    declined: bool = false,
    /// Owner thread only: the URLs a 2025 server's -32042 answer listed,
    /// held with the call while the user opens them and the server
    /// completes them (`tests/tla/mcp_host/UrlRetry.tla`).
    urls: std.ArrayList(UrlNeed) = .empty,
    url_phase: enum { none, consent, waiting } = .none,
    url_server: usize = 0,
    /// The -32042 answer: the call's result unless it is called again.
    url_failure: ?CallResult = null,
    /// Closes the waiting question: the owner sets it, the caller reads it.
    url_signal: tool_mcp_runtime.LegacyUrlCompletionSignal = .{},

    const Kind = union(enum) {
        tools: []const u8,
        /// Starts a server's tool list without anyone waiting for it. The
        /// name is one of `servers()`, which outlive the runtime.
        need: []const u8,
        call: struct { server: []const u8, tool: []const u8, arguments: ?[]const u8 },
        cancel: *Request,
        login: struct { server: []const u8, open_browser: bool },
        finish_login: struct { server: []const u8, url: []const u8 },
        logout: []const u8,
        /// Servers that need a login take one another tx saved since.
        pick_up,
        /// What the user answered, posted by the caller that asked. `hung_up`:
        /// the terminal hung up at this question, so the answer is the null one.
        answer: struct { pending: Pending, json: ?[]u8, hung_up: bool = false },
        /// The config changed: see `reload`.
        reload: struct {
            configs: []const mcp_contract.McpServerConfig,
            inherited: *const std.process.Environ.Map,
            mod_pins: ModPinsArg = if (build_options.libtx) .{} else null,
            mods_root: ModsRootArg = if (build_options.libtx) .{} else null,
        },

        /// Whether handling it could start a server.
        fn mayStart(k: Kind) bool {
            return switch (k) {
                .tools, .need, .call, .login, .finish_login, .pick_up => true,
                .cancel, .logout, .answer, .reload => false,
            };
        }

        /// The server it could start, if one.
        fn starts(k: Kind) ?[]const u8 {
            return switch (k) {
                .tools => |name| name,
                .need => |name| name,
                .call => |c| c.server,
                .login => |l| l.server,
                .finish_login => |f| f.server,
                .pick_up, .cancel, .logout, .answer, .reload => null,
            };
        }
    };

    const Outcome = union(enum) {
        none,
        ok,
        failed: Error,
        tools: ToolsResult,
        call: CallResult,
        reloaded: Reloaded,
    };
};

/// A question the owner hands a calling thread, with what it takes to
/// answer it. Owned by the runtime's allocator.
const Pending = struct {
    /// The server's name, which outlives the runtime, so the calling thread
    /// reads it without the owner.
    name: []const u8,
    /// Which run of that server asked (`Runtime.ids`): an answer to a server
    /// a reload replaced reaches no one.
    server: u64,
    json: []u8,
    version: ?[]u8,
    reply: union(enum) {
        /// 2026: the call's input requests, answered in this order. The slices
        /// point into `bytes`, a copy of what the engine read.
        input: struct { call: engine.Handle, requests: []core_mrtr.RawRequest, bytes: []u8 },
        /// 2025: the server's elicitation, by slot and number, so an answer
        /// to one it withdrew never reaches the next in that slot.
        elicit: mcp.core.elicitation.Id,
        /// 2025: whether the user opens a held call's URLs.
        url_consent: *Request,
        /// 2025: the user's choice while the server completes them.
        url_wait: *Request,
    },

    fn deinit(p: *Pending, gpa: Allocator) void {
        gpa.free(p.json);
        if (p.version) |v| gpa.free(v);
        switch (p.reply) {
            .input => |input| {
                gpa.free(input.requests);
                gpa.free(input.bytes);
            },
            .elicit, .url_consent, .url_wait => {},
        }
        p.* = undefined;
    }
};

/// A URL a call's -32042 answer listed. `params` is the runtime allocator's.
const UrlNeed = struct {
    id: mcp.core.elicitation.Id,
    params: []u8,
    seen: bool = false,
    /// Its slot went to another question, or the server withdrew it, so no
    /// completion of it can come.
    dropped: bool = false,
};

const url_elicitation_required: i64 = -32042;

const Login = struct {
    runtime: *Runtime,
    /// Its server's index, which a reload moves; owner thread only.
    server: usize,
    /// Its server's name, which outlives the runtime, for the login task.
    name: []const u8,
    listener: loopback.Listener,
    group: std.Io.Group = .init,
    deadline_ms: i64,
    open_browser: bool,
    /// The address the browser came back to, kept until the login ends:
    /// The engine reads the code in it when it redeems it.
    callback: ?[]u8 = null,
    /// The authorization address, once the engine made it, for a login
    /// asked for again: it shows the same one.
    url: ?[]u8 = null,
    /// The token exchange is done and the engine holds the new tokens, unsaved.
    /// The login waits for the server's answer to a request with them
    /// (`concludeSignIn`), and `deadline_ms` is that wait's end.
    confirming: bool = false,
};

/// How a sign-in ends once its tokens are held: the server took them, it
/// couldn't be asked (a failure that isn't a refusal), or it refused them.
const SignInEnd = union(enum) { accepted, unchecked, refused: login_words.Reason };

/// What a `reload` did.
pub const Reloaded = struct {
    /// Per server in the new `servers()`: it kept running as it was, so what
    /// it listed still holds.
    kept: []const bool,
    /// A server that ran before was removed, held back, or replaced by one
    /// of the same name.
    dropped: bool,
};

pub const Runtime = struct {
    gpa: Allocator,
    io: std.Io,
    options: Options,
    /// Lives until `deinit`: every server list a reload makes stays, since
    /// other threads may still read the one they had. Only the list and its
    /// changed strings are kept; the rest of a config goes once the engine
    /// copied it.
    arena: std.heap.ArenaAllocator,
    /// Replaced by `reload` on the owner thread under `mutex`; other threads
    /// read it under `mutex` (`servers`).
    resolved: config.Resolved,
    engine: engine.Engine,
    /// Owner thread only: this session's shared servers and their owner
    /// connection (`shared_servers.zig`); null runs every server here.
    shared: ?shared_servers.Shared = null,
    /// Per server in `resolved.servers`; owner thread only. `gpa`'s, as are
    /// `ids` and `tools_epochs`, each replaced by a reload.
    flags: []Flags,
    /// Per server in `resolved.servers`: which run of it this is, new for
    /// each server a reload adds or replaces. Owner thread only.
    ids: []u64,
    next_id: u64 = 1,
    /// Each server's count of `tools_stale` events, so the catalog can tell
    /// a list it holds from one the server may have changed since. Apart
    /// from `flags`, which a sign-in or sign-out resets, so a count never
    /// comes back to a value the catalog already saw. Replaced with
    /// `resolved`.
    tools_epochs: []std.atomic.Value(u64),
    /// Owner thread only: the last `drain` held a request, for a retired runtime's servers or for a server a
    /// reload dropped, so the owner looks again soon.
    holding: bool = false,
    thread: ?std.Thread = null,
    /// Set by `retire`; read by the owner thread.
    retired: std.atomic.Value(bool) = .init(false),

    mutex: std.Io.Mutex = .init,
    /// Guarded by `mutex`.
    queue: std.ArrayList(*Request) = .empty,
    /// Guarded by `mutex`.
    stopping: bool = false,
    /// Callers inside `submit` or `statuses`; `deinit` waits for none, so a
    /// call that is still waiting when it starts can return safely.
    active: std.atomic.Value(u32) = .init(0),
    /// Guarded by `mutex`: the latest statuses, in `snapshot_arena`.
    snapshot: []Status = &.{},
    snapshot_arena: std.heap.ArenaAllocator,
    /// Set once the owner gave the servers their saved credentials and
    /// published that, so `statuses` never reports a premature signed_in.
    credentials_restored: std.Io.Event = .unset,
    /// Owner thread only: why the store of saved logins couldn't be read,
    /// from a read that gave servers no login (at the start, or for one a
    /// reload added) until one works. Those servers start without a login,
    /// and one asked for a login reads the store again first.
    store_unread: ?anyerror = null,

    /// Owner thread only.
    calls: std.AutoHashMapUnmanaged(engine.Handle, *Request) = .empty,
    tool_waiters: std.ArrayList(struct { server: usize, request: *Request }) = .empty,
    logins: std.ArrayList(*Login) = .empty,
    /// 2025 URL questions the client was shown, by server and slot, with the
    /// server's elicitation id, until the server completes or withdraws them.
    url_questions: std.ArrayList(struct { server: usize, slot: u8, id: []u8 }) = .empty,
    /// URLs a -32042 answer listed, until that call's `.called` takes them.
    required: std.ArrayList(struct { server: usize, need: UrlNeed }) = .empty,
    /// Calls held for their URLs after a -32042 answer.
    held: std.ArrayList(*Request) = .empty,
    /// Logouts waiting for their revocation's answer.
    logouts: std.ArrayList(PendingLogout) = .empty,
    refreshes: std.ArrayList(Refresh) = .empty,
    /// Finished requests, woken only once the snapshot that follows them is
    /// published, so a caller never reads a status older than its result.
    finished: std.ArrayList(*Request) = .empty,
    /// Owner thread only: pins held per mod version while in the loaded list or
    /// serving a live/retired slot (`tests/tla/mods/ModServe.tla` ServersPinned).
    pin_tracker: PinTracker = .{},

    const PinTracker = if (build_options.libtx) struct {
        fn deinit(_: *@This(), _: Allocator) void {}
        fn releaseAll(_: *@This(), _: Allocator, _: bool) void {}
        fn onSlotDestroyed(_: *@This(), _: Allocator, _: u64) void {}
        fn prepare(_: *@This(), _: Allocator, _: std.Io, _: ModPinsArg, _: ModsRootArg, _: []mcp.engine.Config, _: []const usize, _: []const config.Server, _: ?*const mcp.engine.Engine) !void {}
        fn rollback(_: *@This(), _: Allocator) void {}
        fn commit(_: *@This(), _: Allocator, _: ModPinsArg) void {}
    } else struct {
        io: std.Io = undefined,
        mods_root: ?[]u8 = null,
        held_versions: std.ArrayList(HeldVersion) = .empty,
        slot_tags: std.ArrayList(SlotTag) = .empty,
        next_tag: u64 = 1,
        staged_tags_start: usize = 0,
        staged_root: ?[]u8 = null,

        const HeldVersion = struct {
            pin: mods.Pin,
            in_list: bool = false,
            slots: usize = 0,
        };

        const SlotTag = struct {
            tag: u64,
            mod_name: []u8,
            token: [mods.pins.token_hex_bytes]u8,
        };

        fn deinit(pt: *@This(), gpa: Allocator) void {
            pt.rollback(gpa);
            for (pt.slot_tags.items) |st| gpa.free(st.mod_name);
            pt.slot_tags.deinit(gpa);
            for (pt.held_versions.items) |*hv| hv.pin.release(gpa, pt.io);
            pt.held_versions.deinit(gpa);
            if (pt.mods_root) |root| gpa.free(root);
            pt.* = .{};
        }

        fn releaseAll(pt: *@This(), gpa: Allocator, collect: bool) void {
            for (pt.held_versions.items) |*hv| hv.in_list = false;
            pt.sweepUnused(gpa, collect);
        }

        fn prepare(
            pt: *@This(),
            gpa: Allocator,
            io: std.Io,
            next_pins_opt: ?*mods.ModPins,
            next_mods_root: ?[]const u8,
            local_configs: []mcp.engine.Config,
            local_servers: []const usize,
            resolved_servers: []const config.Server,
            existing_engine: ?*const mcp.engine.Engine,
        ) Allocator.Error!void {
            pt.io = io;
            pt.staged_tags_start = pt.slot_tags.items.len;
            errdefer pt.rollback(gpa);

            if (next_mods_root) |root| {
                if (pt.mods_root == null or !std.mem.eql(u8, pt.mods_root.?, root)) {
                    pt.staged_root = try gpa.dupe(u8, root);
                }
            }

            if (next_pins_opt) |np| {
                try pt.held_versions.ensureUnusedCapacity(gpa, np.pins.len);
                for (local_configs, local_servers) |*c, j| {
                    if (resolved_servers[j].source != .mod or c.transport != .stdio) continue;
                    if (existing_engine) |eng| if (eng.keeps(c.*)) continue;
                    const mod_name = resolved_servers[j].mod_name orelse continue;
                    const pin_entry = for (np.pins) |p| {
                        if (std.mem.eql(u8, p.name, mod_name)) break p;
                    } else continue;
                    const tag = pt.next_tag;
                    const owned_name = try gpa.dupe(u8, mod_name);
                    errdefer gpa.free(owned_name);
                    try pt.slot_tags.append(gpa, .{
                        .tag = tag,
                        .mod_name = owned_name,
                        .token = pin_entry.token,
                    });
                    c.host_tag = tag;
                    pt.next_tag += 1;
                }
            }
        }

        fn rollback(pt: *@This(), gpa: Allocator) void {
            if (pt.staged_root) |root| {
                gpa.free(root);
                pt.staged_root = null;
            }
            while (pt.slot_tags.items.len > pt.staged_tags_start) {
                const st = pt.slot_tags.pop().?;
                gpa.free(st.mod_name);
            }
        }

        fn commit(pt: *@This(), gpa: Allocator, next_pins_opt: ?*mods.ModPins) void {
            if (pt.staged_root) |root| {
                if (pt.mods_root) |old| gpa.free(old);
                pt.mods_root = root;
                pt.staged_root = null;
            }
            for (pt.held_versions.items) |*hv| hv.in_list = false;
            if (next_pins_opt) |np| {
                for (np.pins) |*p| {
                    if (pt.findHeld(p.name, &p.token)) |hv| {
                        hv.in_list = true;
                        p.release(gpa, np.io);
                    } else {
                        pt.held_versions.appendAssumeCapacity(.{
                            .pin = p.*,
                            .in_list = true,
                            .slots = 0,
                        });
                    }
                }
                if (np.pins.len > 0) gpa.free(np.pins);
                for (np.problems) |msg| gpa.free(msg);
                if (np.problems.len > 0) gpa.free(np.problems);
                if (np.resolved_root) |rr| gpa.free(rr);
                np.* = .{};
            }
            for (pt.slot_tags.items[pt.staged_tags_start..]) |st| {
                if (pt.findHeld(st.mod_name, &st.token)) |hv| hv.slots += 1;
            }
            pt.staged_tags_start = pt.slot_tags.items.len;
            pt.sweepUnused(gpa, true);
        }

        /// Releases a version's pin only when its last slot is destroyed and the
        /// active list no longer pins it (`tests/tla/mods/ModServe.tla` ServersPinned).
        fn onSlotDestroyed(pt: *@This(), gpa: Allocator, tag: u64) void {
            if (tag == 0) return;
            const idx = for (pt.slot_tags.items, 0..) |st, i| {
                if (st.tag == tag) break i;
            } else return;
            const st = pt.slot_tags.swapRemove(idx);
            defer gpa.free(st.mod_name);
            if (pt.findHeld(st.mod_name, &st.token)) |hv| {
                if (hv.slots > 0) hv.slots -= 1;
            }
            pt.sweepUnused(gpa, true);
        }

        fn findHeld(pt: *@This(), mod_name: []const u8, token: *const [mods.pins.token_hex_bytes]u8) ?*HeldVersion {
            for (pt.held_versions.items) |*hv| {
                if (std.mem.eql(u8, hv.pin.name, mod_name) and std.mem.eql(u8, &hv.pin.token, token)) return hv;
            }
            return null;
        }

        fn sweepUnused(pt: *@This(), gpa: Allocator, collect: bool) void {
            const bg_alloc = std.heap.c_allocator;
            var names: std.ArrayList([]u8) = .empty;
            var cleanup_ok = collect and pt.mods_root != null;

            var i: usize = 0;
            while (i < pt.held_versions.items.len) {
                const hv = &pt.held_versions.items[i];
                if (hv.in_list or hv.slots > 0) {
                    i += 1;
                    continue;
                }
                var removed = pt.held_versions.swapRemove(i);
                if (cleanup_ok) {
                    const seen = for (names.items) |existing| {
                        if (std.mem.eql(u8, existing, removed.pin.name)) break true;
                    } else false;
                    if (!seen) {
                        if (bg_alloc.dupe(u8, removed.pin.name)) |name_copy| {
                            names.append(bg_alloc, name_copy) catch {
                                bg_alloc.free(name_copy);
                                cleanup_ok = false;
                            };
                        } else |_| {
                            cleanup_ok = false;
                        }
                    }
                }
                removed.pin.release(gpa, pt.io);
            }

            if (!cleanup_ok or names.items.len == 0) {
                for (names.items) |n| bg_alloc.free(n);
                names.deinit(bg_alloc);
                if (collect and pt.mods_root != null and !cleanup_ok) {
                    debug_trace.logf("mods", "mod cleanup not started: out of memory; the next change of the mod collects", .{});
                }
                return;
            }
            const root_copy = bg_alloc.dupe(u8, pt.mods_root.?) catch {
                for (names.items) |n| bg_alloc.free(n);
                names.deinit(bg_alloc);
                debug_trace.logf("mods", "mod cleanup not started: out of memory; the next change of the mod collects", .{});
                return;
            };
            const owned_names = names.toOwnedSlice(bg_alloc) catch {
                bg_alloc.free(root_copy);
                for (names.items) |n| bg_alloc.free(n);
                names.deinit(bg_alloc);
                debug_trace.logf("mods", "mod cleanup not started: out of memory; the next change of the mod collects", .{});
                return;
            };
            mods.mod_pins.collectDetached(bg_alloc, root_copy, owned_names, mods.realModPinsOps());
        }
    };

    const Flags = struct {
        needs_login: bool = false,
        signed_in: bool = false,
        /// The last saved credential this server had or tried, so a stale
        /// one isn't taken twice.
        tried: ?[32]u8 = null,
        /// A save failed, and the user heard so.
        not_saved: bool = false,
        /// Its tools were asked for again with a login read after a 401, so
        /// the listing that 401 ended answers no waits; the next one does.
        relisting: bool = false,
        /// Why the server needs a login, while `needs_login`.
        login: login_words.Held = .{},
        /// When a new login of this server was refused, so the saved login the host takes back
        /// next is the one it had before, not a sign-in. Only the moments after the refusal count:
        /// see `refusalRecent`.
        refused_new_ms: ?i64 = null,
        /// What `dropped_tools` made of the list whose `fingerprint` is `dropped_key`, so a list is read once and
        /// not at every status snapshot.
        read_here: dropped_tools.Reading = .{},
        dropped_key: ?u64 = null,
    };

    /// A refresh the engine said was due: waiting for its login's refresh lock,
    /// or holding it until the refresh ends.
    const Refresh = struct {
        server: usize,
        lock: ?credentials.Store.Locked = null,
        sent: bool = false,
        /// When it began waiting for the refresh lock, on the awake clock.
        started_ms: i64,
    };

    /// Starts the engine with `configs` (from `loadNativeConfigs`) and its
    /// owner thread. `configs` and `inherited` are read only during the call.
    /// `gpa` must be thread-safe, and `r` must not move until `deinit`: the
    /// engine and login tasks point at it. Nothing connects until a server
    /// is needed, and saved credentials are read on the owner thread, so
    /// this never waits for the Keychain.
    pub fn start(
        r: *Runtime,
        gpa: Allocator,
        io: std.Io,
        configs: []const mcp_contract.McpServerConfig,
        inherited: *const std.process.Environ.Map,
        options: Options,
    ) !void {
        return r.startOwner(gpa, io, configs, inherited, options, true);
    }

    /// `start`, and with `owner_thread` false the owner thread is left unstarted, so a test can run the
    /// owner's steps itself, one at a time, and `deinit` ends it.
    fn startOwner(
        r: *Runtime,
        gpa: Allocator,
        io: std.Io,
        configs: []const mcp_contract.McpServerConfig,
        inherited: *const std.process.Environ.Map,
        options: Options,
        comptime owner_thread: bool,
    ) !void {
        r.* = .{
            .gpa = gpa,
            .io = io,
            .options = options,
            .arena = .init(gpa),
            .resolved = undefined,
            .engine = undefined,
            .flags = &.{},
            .ids = &.{},
            .tools_epochs = &.{},
            .snapshot_arena = .init(gpa),
        };
        errdefer r.arena.deinit();
        errdefer r.snapshot_arena.deinit();
        const arena = r.arena.allocator();
        r.options.workspace_root = try arena.dupe(u8, options.workspace_root);
        r.options.credentials = switch (options.credentials) {
            .detect => |home| .{ .detect = try arena.dupe(u8, home) },
            .store => |store| .{ .store = .{
                .home = try arena.dupe(u8, store.home),
                .backend = store.backend,
            } },
        };
        var scratch: std.heap.ArenaAllocator = .init(gpa);
        defer scratch.deinit();
        const resolved = try config.resolve(scratch.allocator(), configs, inherited, r.options.workspace_root, io_mod.homeDir());
        const n = resolved.servers.len;
        const routing = r.options.share != null;
        // With sharing, the runtime keeps every engine config: a shared
        // server registers it with the owner, and one that cannot share runs
        // from it here.
        const kept_engine: []mcp.engine.Config = if (routing) try config.keepEngineConfigs(arena, resolved.engine) else try arena.alloc(mcp.engine.Config, 0);
        r.resolved = .{ .servers = try config.keepServers(arena, resolved.servers, &.{}), .shared = try arena.dupe(bool, resolved.shared), .engine = &.{}, .engine_server = &.{} };
        r.flags = try gpa.alloc(Flags, n);
        errdefer gpa.free(r.flags);
        for (r.flags) |*f| f.* = .{};
        r.ids = try gpa.alloc(u64, n);
        errdefer gpa.free(r.ids);
        for (r.ids) |*id| id.* = r.newId();
        r.tools_epochs = try gpa.alloc(std.atomic.Value(u64), n);
        errdefer gpa.free(r.tools_epochs);
        for (r.tools_epochs) |*e| e.* = .init(0);
        // A shared server registers its config with the owner, which runs it.
        // No owner at all leaves every server running here, as before.
        if (r.options.share) |share| {
            // The runtime keeps its copy of the folder: the caller's string
            // is only read while this returns.
            r.options.share = .{ .tx_home = try arena.dupe(u8, share.tx_home), .spawn_owner = share.spawn_owner };
            r.shared = shared_servers.Shared.init(.{
                .io = io,
                .gpa = gpa,
                .tx_home = r.options.share.?.tx_home,
                .spawn_owner = share.spawn_owner,
                .ask_form = options.questions.form,
                .ask_url = options.questions.url,
                .wake = .{ .context = r, .wake = wakeEngine },
            }) catch |err| blk: {
                debug_trace.logf("mcp", "MCP servers run in this session reason={s}", .{@errorName(err)});
                break :blk null;
            };
        }
        errdefer if (r.shared) |*s| s.deinit();
        if (r.shared) |*s| for (kept_engine, resolved.engine_server) |c, i| {
            if (!resolved.shared[i]) continue;
            try s.add(r.resolved.servers[i].name, c);
        };
        // The engine copies what it keeps, so the rest of the config goes. A
        // shared server stays out of it, and its config is kept until a
        // reload moves it in.
        var local_engine: std.ArrayList(mcp.engine.Config) = .empty;
        defer local_engine.deinit(scratch.allocator());
        var local_servers: std.ArrayList(usize) = .empty;
        defer local_servers.deinit(scratch.allocator());
        if (routing) {
            const on_owner = r.shared != null;
            for (kept_engine, resolved.engine_server) |c, i| {
                if (on_owner and resolved.shared[i]) continue;
                try local_engine.append(scratch.allocator(), c);
                try local_servers.append(scratch.allocator(), i);
            }
            r.resolved.engine = try arena.dupe(mcp.engine.Config, local_engine.items);
            r.resolved.engine_server = try arena.dupe(usize, local_servers.items);
        } else {
            try local_engine.appendSlice(scratch.allocator(), resolved.engine);
            r.resolved.engine_server = try arena.dupe(usize, resolved.engine_server);
        }
        try r.pin_tracker.prepare(gpa, io, options.mod_pins, options.mods_root, local_engine.items, r.resolved.engine_server, r.resolved.servers, null);
        errdefer r.pin_tracker.deinit(gpa);
        const proxies = net_proxy.proxies();
        try r.engine.init(io, gpa, .{ .context = r, .prepare_tls = &tls_roots.prepareAnyClient, .allow = allow, .log = log, .slot_destroyed = onSlotDestroyed, .proxy = .{ .http = proxies.http, .https = proxies.https, .request = net_proxy.open }, .spawner = process_door.spawner }, .{
            .client = .{ .info = .{ .name = "tx", .version = options.client_version }, .capabilities = declaredCapabilities(options.questions) },
            .gate = mcp.core.engine.limitsFor(options.idle_ms),
            .judge = dropped_tools.judge(&r.gpa),
        }, local_engine.items);
        errdefer r.engine.deinit();
        r.pin_tracker.commit(gpa, options.mod_pins);
        try r.publish();
        if (owner_thread) r.thread = try std.Thread.spawn(.{}, run, .{r});
    }

    /// Replaced: from now until the end of the retired count (`retireEnded`), no other runtime starts a server.
    /// This one still takes every request, so calls that began here finish.
    pub fn retire(r: *Runtime) void {
        if (!r.retired.swap(true, .acq_rel)) retireStarted();
    }

    /// Whether requests that could start a server wait: a retired runtime
    /// elsewhere still has servers.
    fn waitsForRetired(r: *const Runtime) bool {
        return !r.retired.load(.acquire) and retiring.load(.acquire) != 0;
    }

    /// `teardown`, then the end of the retired count, for a runtime that does not live inside something that is
    /// freed after it.
    pub fn deinit(r: *Runtime) void {
        if (r.teardown()) retireEnded();
    }

    /// Ends every waiting request, stops the servers, and joins the owner. Returns whether the runtime was retired:
    /// then the caller frees the memory it lives in and calls `retireEnded`, so that nothing counts it as gone while
    /// that memory is still allocated.
    pub fn teardown(r: *Runtime) bool {
        r.mutex.lockUncancelable(r.io);
        r.stopping = true;
        r.mutex.unlock(r.io);
        r.engine.wake();
        // The no-thread path is for tests only: one started with `startOwner(…, false)` ends its owner's steps here.
        // It is compiled only into tests, so other builds, such as the terminal wasm, never reach the owner's loop.
        if (r.thread) |t| t.join() else if (builtin.is_test) r.shutdown();
        // The owner ended every request; let their callers leave first.
        while (r.active.load(.acquire) != 0) std.Io.sleep(r.io, .fromMilliseconds(1), .awake) catch {};
        r.queue.deinit(r.gpa);
        r.calls.deinit(r.gpa);
        r.tool_waiters.deinit(r.gpa);
        r.logins.deinit(r.gpa);
        for (r.logouts.items) |l| if (l.kept) |kept| kept.deinit(r.gpa);
        r.logouts.deinit(r.gpa);
        r.refreshes.deinit(r.gpa);
        for (r.url_questions.items) |q| r.gpa.free(q.id);
        r.url_questions.deinit(r.gpa);
        for (r.required.items) |q| r.gpa.free(q.need.params);
        r.required.deinit(r.gpa);
        r.held.deinit(r.gpa);
        r.finished.deinit(r.gpa);
        r.gpa.free(r.flags);
        r.gpa.free(r.ids);
        r.gpa.free(r.tools_epochs);
        r.snapshot_arena.deinit();
        r.arena.deinit();
        r.pin_tracker.deinit(r.gpa);
        const was_retired = r.retired.load(.acquire);
        r.* = undefined;
        return was_retired;
    }

    /// Every configured server's status, copied into `alloc`. Waits for the
    /// owner to restore saved credentials, so `signed_in` is settled.
    pub fn statuses(r: *Runtime, alloc: Allocator) Allocator.Error![]Status {
        _ = r.active.fetchAdd(1, .acq_rel);
        defer _ = r.active.fetchSub(1, .acq_rel);
        r.credentials_restored.waitUncancelable(r.io);
        return r.statusesNow(alloc);
    }

    /// `statuses` without the wait, for the UI thread's periodic refreshes,
    /// which must not hold up a frame: until the owner restored saved
    /// credentials, every server reads as not signed in.
    pub fn statusesNow(r: *Runtime, alloc: Allocator) Allocator.Error![]Status {
        _ = r.active.fetchAdd(1, .acq_rel);
        defer _ = r.active.fetchSub(1, .acq_rel);
        r.mutex.lockUncancelable(r.io);
        defer r.mutex.unlock(r.io);
        const out = try alloc.alloc(Status, r.snapshot.len);
        for (r.snapshot, out) |s, *o| {
            o.* = s;
            o.name = try alloc.dupe(u8, s.name);
            if (s.mod_name) |m| o.mod_name = try alloc.dupe(u8, m);
            if (s.version) |v| o.version = try alloc.dupe(u8, v);
            if (s.last_error) |e| o.last_error = try alloc.dupe(u8, e);
            if (s.tools_error) |t| o.tools_error = try alloc.dupe(u8, t);
            if (s.missing) |m| o.missing = try alloc.dupe(u8, m);
            if (s.instructions) |t| o.instructions = try alloc.dupe(u8, t);
            o.reason = try login_words.copy(alloc, s.reason);
        }
        return out;
    }

    /// What server `name` says about a login it refused, copied into `alloc`
    /// (`login_words.errorText`): null when it isn't waiting for a login, or
    /// waits for one for another reason.
    pub fn refusedLogin(r: *Runtime, alloc: Allocator, name: []const u8) Allocator.Error!?[]const u8 {
        _ = r.active.fetchAdd(1, .acq_rel);
        defer _ = r.active.fetchSub(1, .acq_rel);
        r.mutex.lockUncancelable(r.io);
        defer r.mutex.unlock(r.io);
        for (r.snapshot) |s| if (std.mem.eql(u8, s.name, name)) {
            if (!s.needs_login or s.reason.kind != .login_refused) return null;
            return try alloc.dupe(u8, s.last_error orelse return null);
        };
        return null;
    }

    /// Server `name`'s instructions, copied into `alloc`; null when it gave
    /// none or there is no such server.
    pub fn instructions(r: *Runtime, alloc: Allocator, name: []const u8) Allocator.Error!?[]const u8 {
        _ = r.active.fetchAdd(1, .acq_rel);
        defer _ = r.active.fetchSub(1, .acq_rel);
        r.mutex.lockUncancelable(r.io);
        defer r.mutex.unlock(r.io);
        for (r.snapshot) |s| if (std.mem.eql(u8, s.name, name)) {
            const text = s.instructions orelse return null;
            return try alloc.dupe(u8, text);
        };
        return null;
    }

    /// Server `name`'s count of the times its tools may have changed; 0 for
    /// none by that name. Read before asking for a list: a list asked for
    /// under an older count is out of date.
    pub fn toolsEpoch(r: *Runtime, name: []const u8) u64 {
        r.mutex.lockUncancelable(r.io);
        defer r.mutex.unlock(r.io);
        const i = r.serverIndex(name) orelse return 0;
        return r.tools_epochs[i].load(.acquire);
    }

    /// The resolved servers, in config order. A reload replaces the list,
    /// but the one returned, and its names, stay valid until `deinit`.
    pub fn servers(r: *Runtime) []const config.Server {
        r.mutex.lockUncancelable(r.io);
        defer r.mutex.unlock(r.io);
        return r.resolved.servers;
    }

    /// The server's tools, starting it if needed; blocks until it has them,
    /// can't get them, or `cancel` is set. Results are owned by `alloc`.
    pub fn tools(r: *Runtime, alloc: Allocator, server: []const u8, cancel: ?*const std.atomic.Value(bool)) Error!ToolsResult {
        var req: Request = .{ .kind = .{ .tools = server }, .alloc = alloc };
        try r.submit(&req, cancel);
        return switch (req.result) {
            .tools => |t| t,
            .failed => |err| err,
            else => unreachable,
        };
    }

    /// Starts getting server `name`'s tool list without waiting, so several
    /// servers start at once; `tools` then waits less. `name` is one of
    /// `servers()`' names, which outlive the runtime.
    pub fn prepare(r: *Runtime, name: []const u8) Error!void {
        const req = try r.gpa.create(Request);
        req.* = .{ .kind = .{ .need = name }, .alloc = r.gpa, .owned = true };
        r.post(req) catch |err| {
            r.gpa.destroy(req);
            return err;
        };
    }

    /// Takes the changed config in place: a server whose config is the same
    /// keeps running, with its connection, calls, sign-in, and tools. The
    /// rest go: a removed one stops, its calls ending cancelled, and one
    /// added or changed starts fresh, once that name's old process is gone.
    /// `configs` and `inherited` are read only during the call. The host's
    /// lifecycle is modeled in `tests/tla/mcp_host/HostLifecycle.tla`.
    pub fn reload(r: *Runtime, configs: []const mcp_contract.McpServerConfig, inherited: *const std.process.Environ.Map) Error!Reloaded {
        return r.reloadWithPins(configs, inherited, if (build_options.libtx) .{} else null, if (build_options.libtx) .{} else null);
    }

    pub fn reloadWithPins(
        r: *Runtime,
        configs: []const mcp_contract.McpServerConfig,
        inherited: *const std.process.Environ.Map,
        mod_pins: ModPinsArg,
        mods_root: ModsRootArg,
    ) Error!Reloaded {
        var req: Request = .{ .kind = .{ .reload = .{ .configs = configs, .inherited = inherited, .mod_pins = mod_pins, .mods_root = mods_root } }, .alloc = r.gpa };
        try r.submit(&req, null);
        return switch (req.result) {
            .reloaded => |done| done,
            .failed => |err| err,
            else => unreachable,
        };
    }

    /// Calls `tool` with a JSON object (or null), after tx's permission
    /// allowed it; blocks until it ends. Setting `cancel` cancels it. The
    /// server's questions go to `asker`, and are declined without one.
    pub fn call(
        r: *Runtime,
        alloc: Allocator,
        server: []const u8,
        tool: []const u8,
        arguments: ?[]const u8,
        cancel: ?*const std.atomic.Value(bool),
        asker: ?Asker,
    ) Error!CallResult {
        return r.callObserved(alloc, server, tool, arguments, cancel, asker, null, null);
    }

    pub fn callObserved(r: *Runtime, alloc: Allocator, server: []const u8, tool: []const u8, arguments: ?[]const u8, cancel: ?*const std.atomic.Value(bool), asker: ?Asker, progress: ?mcp_contract.ProgressSink, observed: ?observation.McpCall) Error!CallResult {
        var req: Request = .{ .kind = .{ .call = .{ .server = server, .tool = tool, .arguments = arguments } }, .alloc = alloc, .asker = asker, .progress = progress, .observation = observed };
        try r.submit(&req, cancel);
        return switch (req.result) {
            .call => |c| c,
            .failed => |err| err,
            else => unreachable,
        };
    }

    /// Starts signing in to an HTTP server: a `.authorize` notice carries the
    /// URL, and `.signed_in` or `.sign_in_failed` ends it.
    pub fn login(r: *Runtime, server: []const u8, open_browser: bool) Error!void {
        var req: Request = .{ .kind = .{ .login = .{ .server = server, .open_browser = open_browser } }, .alloc = r.gpa };
        try r.submitOk(&req);
    }

    /// Finishes a login with the address the browser came back to, when it
    /// was pasted instead of reaching the listener.
    pub fn finishLogin(r: *Runtime, server: []const u8, url: []const u8) Error!void {
        var req: Request = .{ .kind = .{ .finish_login = .{ .server = server, .url = url } }, .alloc = r.gpa };
        try r.submitOk(&req);
    }

    /// Signs out: the token is revoked where the server can, and forgotten.
    /// `failed_lease` says what a revocation the server refuses does with
    /// its kept sign-out's lease.
    pub fn logout(r: *Runtime, server: []const u8, failed_lease: kept_sign_outs.FailedLease) Error!Logout {
        var req: Request = .{ .kind = .{ .logout = server }, .alloc = r.gpa, .logout_failed_lease = failed_lease };
        try r.submitOk(&req);
        return .{ .kept = req.logout_kept, .revocation = req.logout_revocation, .retry_later = req.logout_retry_later };
    }

    /// Every server that needs a login takes one saved since by another tx,
    /// if there is one, before a status is shown.
    pub fn pickUpLogins(r: *Runtime) Error!void {
        var req: Request = .{ .kind = .pick_up, .alloc = r.gpa };
        try r.submitOk(&req);
    }

    fn submitOk(r: *Runtime, req: *Request) Error!void {
        try r.submit(req, null);
        switch (req.result) {
            .ok => {},
            .failed => |err| return err,
            else => unreachable,
        }
    }

    /// Queues `req` and waits for the owner to finish it. A cancel is sent
    /// once when `cancel` is set, and waited for too, so the owner never
    /// holds a request that has gone. When the terminal hangs up at a
    /// question, the question gets its null answer and the cancel goes out
    /// once, in that order: the owner handles the answer before the cancel.
    /// After a hang-up nothing asks the terminal again, so the call ends
    /// without waiting on the server or on the dead terminal.
    fn submit(r: *Runtime, req: *Request, cancel: ?*const std.atomic.Value(bool)) Error!void {
        _ = r.active.fetchAdd(1, .acq_rel);
        defer _ = r.active.fetchSub(1, .acq_rel);
        const io = r.io;
        try r.post(req);
        var cancel_req: Request = .{ .kind = .{ .cancel = req }, .alloc = r.gpa };
        var cancel_tried = false;
        var cancel_sent = false;
        var hung_up = false;
        while (!req.done.isSet()) {
            req.done.waitTimeout(io, .{ .duration = .{ .raw = .fromMilliseconds(100), .clock = .awake } }) catch {};
            if (req.asker) |asker| {
                r.askWaiting(req, if (hung_up) null else asker) catch {
                    hung_up = true;
                };
            }
            if (req.progress) |sink| r.reportProgress(req, sink);
            const cancelled = if (cancel) |flag| flag.load(.acquire) else false;
            if (!cancel_tried and (hung_up or cancelled)) {
                cancel_tried = true;
                // When stopping, the owner ends the request itself.
                cancel_sent = if (r.post(&cancel_req)) |_| true else |err| blk: {
                    if (err != error.Stopped) debug_trace.logf("mcp", "MCP cancel not sent server={s} reason={s}", .{ req.kind.starts() orelse "none", dropReason(err) });
                    break :blk false;
                };
            }
        }
        if (cancel_sent) cancel_req.done.waitUncancelable(io);
        // A note that came with the end is shown too, and freed.
        if (req.progress) |sink| r.reportProgress(req, sink);
        if (hung_up) return error.TerminalHungUp;
    }

    /// On the caller's thread: passes the latest note the owner left, if
    /// any, to the call's progress sink.
    fn reportProgress(r: *Runtime, req: *Request, sink: mcp_contract.ProgressSink) void {
        r.mutex.lockUncancelable(r.io);
        const note = req.note orelse {
            r.mutex.unlock(r.io);
            return;
        };
        req.note = null;
        r.mutex.unlock(r.io);
        defer if (note.message) |m| r.gpa.free(m);
        sink.callback(sink.context, note);
    }

    /// On the caller's thread: asks the question the owner left, if any, and
    /// posts the answer back. The call may end meanwhile; the answer is then
    /// dropped.
    /// A null `asker` means the terminal already hung up: the question gets the
    /// null answer at once, and nobody is asked. A hang-up still gets the null
    /// answer the server expects, and then the caller learns of it, so the
    /// question ends the call instead of declining it. The owner handles that
    /// answer before the cancel that `submit` posts after it.
    fn askWaiting(r: *Runtime, req: *Request, asker: ?Asker) error{TerminalHungUp}!void {
        r.mutex.lockUncancelable(r.io);
        var pending = req.question orelse {
            r.mutex.unlock(r.io);
            return;
        };
        req.question = null;
        r.mutex.unlock(r.io);
        var scratch: std.heap.ArenaAllocator = .init(r.gpa);
        defer scratch.deinit();
        var hung_up = asker == null;
        var answer: ?[]u8 = null;
        if (asker) |a| {
            answer = a.ask(a.context, scratch.allocator(), .{
                .server = pending.name,
                .input_requests_json = pending.json,
                .requests = switch (pending.reply) {
                    .input => |input| input.requests,
                    else => &.{},
                },
                .version = pending.version,
                .url_wait = if (pending.reply == .url_wait) &req.url_signal else null,
            }) catch |err| blk: {
                debug_trace.logf("mcp", "MCP question not answered server={s} err={s}", .{ pending.name, @errorName(err) });
                if (err == error.TerminalHungUp) hung_up = true;
                break :blk null;
            };
        }
        const reply = r.gpa.create(Request) catch {
            // The server gets no answer. A hang-up still cancels the call, from `submit`.
            debug_trace.logf("mcp", "MCP answer dropped server={s} reason=out of memory", .{pending.name});
            pending.deinit(r.gpa);
            if (hung_up) return error.TerminalHungUp;
            return;
        };
        reply.* = .{ .kind = .{ .answer = .{ .pending = pending, .json = null, .hung_up = hung_up } }, .alloc = r.gpa, .owned = true };
        if (answer) |text| reply.kind.answer.json = r.gpa.dupe(u8, text) catch blk: {
            debug_trace.logf("mcp", "MCP answer text dropped server={s} reason=out of memory", .{pending.name});
            break :blk null;
        };
        r.post(reply) catch |err| {
            debug_trace.logf("mcp", "MCP answer not queued server={s} reason={s}", .{ pending.name, dropReason(err) });
            r.finish(reply, .ok);
        };
        if (hung_up) return error.TerminalHungUp;
    }

    fn post(r: *Runtime, req: *Request) Error!void {
        r.mutex.lockUncancelable(r.io);
        defer r.mutex.unlock(r.io);
        if (r.stopping) return error.Stopped;
        try r.queue.append(r.gpa, req);
        r.engine.wake();
    }

    // ---- the owner thread ----

    fn run(r: *Runtime) void {
        r.restoreCredentials();
        while (true) {
            const stopping = r.drain();
            r.flush();
            if (stopping) break;
            const event = r.engine.next(r.waitMs()) catch |err| {
                debug_trace.logf("mcp", "MCP engine step failed err={s}", .{@errorName(err)});
                std.Io.sleep(r.io, .fromMilliseconds(50), .awake) catch {};
                continue;
            };
            if (event) |e| r.onEvent(e) catch |err| {
                debug_trace.logf("mcp", "MCP event handling failed server={s} err={s}", .{ e.server, @errorName(err) });
            };
            // The shared servers' events come from the owner, in the shape
            // the engine's do, so `onEvent` handles both.
            if (r.shared) |*s| {
                while (s.take()) |e| {
                    r.onEvent(e) catch |err| debug_trace.logf("mcp", "MCP shared event handling failed server={s} err={s}", .{ e.server, @errorName(err) });
                }
                // A key the owner refused runs in this session from now on,
                // while every other shared key keeps its owner.
                while (s.nextRefused()) |refused| {
                    defer r.gpa.free(refused);
                    r.runHere(refused) catch |err| {
                        debug_trace.logf("mcp", "MCP server not run in this session server={s} reason=owner refused it err={s}", .{ refused, @errorName(err) });
                        continue;
                    };
                    r.engine.needTools(refused) catch |err| {
                        debug_trace.logf("mcp", "MCP tool list not started server={s} err={s}", .{ refused, @errorName(err) });
                    };
                }
            }
            r.expireLogins();
            r.endLogouts();
            r.retryRefreshes();
            r.flush();
        }
        r.shutdown();
    }

    /// Publishes the snapshot, then wakes the requests finished before it.
    fn flush(r: *Runtime) void {
        r.publish() catch |err| debug_trace.logf("mcp", "MCP status not published err={s}", .{@errorName(err)});
        for (r.finished.items) |req| req.done.set(r.io);
        r.finished.clearRetainingCapacity();
    }

    /// Takes the queued requests and handles them; true once stopping.
    fn drain(r: *Runtime) bool {
        r.holding = false;
        while (true) {
            r.mutex.lockUncancelable(r.io);
            const stopping = r.stopping;
            var taken = r.queue;
            r.queue = .empty;
            var after_reload = false;
            if (!stopping) {
                // A reload ends its batch: what came after it waits for the
                // next one, so it is held against the servers it dropped.
                var batch = taken.items.len;
                for (taken.items, 0..) |req, k| if (req.kind == .reload) {
                    batch = k + 1;
                    break;
                };
                const retiring_now = r.waitsForRetired();
                var kept: usize = 0;
                for (taken.items[0..batch]) |req| {
                    // What could start a server waits, in order, while a
                    // retired runtime's servers stop, or while the process a
                    // reload dropped under that server's name does, so a
                    // server never runs twice.
                    const dropped_stopping = if (req.kind.starts()) |name| r.engine.stopping(name) else false;
                    if ((retiring_now and req.kind.mayStart()) or dropped_stopping) held: {
                        r.queue.append(r.gpa, req) catch break :held; // out of memory: handled now
                        // The count of retired runtimes can fall to 0 before the owner naps, and nothing wakes it then
                        // (`tests/tla/mcp_host/OwnerWake.tla` `HeldStartLooksAgainSoon`).
                        r.holding = true;
                        continue;
                    }
                    taken.items[kept] = req;
                    kept += 1;
                }
                const rest = taken.items[batch..];
                if (rest.len > 0) {
                    if (r.queue.appendSlice(r.gpa, rest)) |_| {
                        after_reload = true;
                    } else |_| {
                        // Out of memory: handled now, after the reload.
                        @memmove(taken.items[kept..][0..rest.len], rest);
                        kept += rest.len;
                    }
                }
                taken.shrinkRetainingCapacity(kept);
            }
            r.mutex.unlock(r.io);
            defer taken.deinit(r.gpa);
            for (taken.items) |req| {
                if (stopping) {
                    if (req.owned) switch (req.kind) {
                        .answer => |a| debug_trace.logf("mcp", "MCP request dropped kind=answer server={s} reason=stopped", .{a.pending.name}),
                        .finish_login => |f| debug_trace.logf("mcp", "MCP request dropped kind=finish_login server={s} reason=stopped", .{f.server}),
                        else => {},
                    };
                    r.finish(req, .{ .failed = error.Stopped });
                    continue;
                }
                r.handle(req) catch |err| {
                    debug_trace.logf("mcp", "MCP request failed kind={s} err={s}", .{ @tagName(req.kind), @errorName(err) });
                    r.finish(req, .{ .failed = switch (err) {
                        error.OutOfMemory => error.OutOfMemory,
                        error.TooManyCalls => error.ServerFull,
                        else => error.Failed,
                    } });
                };
            }
            if (stopping or !after_reload) return stopping;
        }
    }

    /// Takes `req` out of the queue; false when it isn't there.
    fn unqueue(r: *Runtime, req: *Request) bool {
        r.mutex.lockUncancelable(r.io);
        defer r.mutex.unlock(r.io);
        for (r.queue.items, 0..) |queued, k| if (queued == req) {
            _ = r.queue.orderedRemove(k);
            return true;
        };
        return false;
    }

    fn handle(r: *Runtime, req: *Request) !void {
        switch (req.kind) {
            .tools => |name| {
                const i = r.serverIndex(name) orelse return r.finish(req, .{ .tools = .unknown_server });
                if (r.heldReason(req.alloc, i)) |why| return r.finish(req, .{ .tools = .{ .failed = try why } });
                if (r.flags[i].needs_login and r.loginFor(i) == null and !try r.pickUpLogin(i)) {
                    if (try r.unreadText(req.alloc, i)) |why| return r.finish(req, .{ .tools = .{ .failed = why } });
                    return r.finish(req, .{ .tools = .needs_login });
                }
                // Between tries too, it waits for the next start, and a
                // failed start ends it with the reason, as a call waits.
                try r.tool_waiters.ensureUnusedCapacity(r.gpa, 1);
                try r.needToolsOf(r.resolved.servers[i].name);
                r.tool_waiters.appendAssumeCapacity(.{ .server = i, .request = req });
            },
            .pick_up => {
                for (r.flags, 0..) |f, i| if (f.needs_login) {
                    _ = try r.pickUpLogin(i);
                };
                r.finish(req, .ok);
            },
            .need => |name| {
                if (r.engineServer(name) != null) r.needToolsOf(name) catch |err| {
                    debug_trace.logf("mcp", "MCP tool list not started server={s} err={s}", .{ name, @errorName(err) });
                };
                r.finish(req, .ok);
            },
            .reload => |c| r.finish(req, .{ .reloaded = try r.applyReload(c.configs, c.inherited, c.mod_pins, c.mods_root) }),
            .call => |c| {
                const i = r.serverIndex(c.server) orelse return r.finish(req, .{ .call = .unknown_server });
                if (r.resolved.servers[i].held != null) return r.finish(req, .{ .failed = error.Held });
                if (r.flags[i].needs_login) _ = try r.pickUpLogin(i);
                try r.send(req, i);
            },
            .cancel => |target| {
                // One still waiting in the queue, held while a retired host's
                // servers stop, ends here without reaching its server.
                if (r.unqueue(target)) {
                    r.finish(target, switch (target.kind) {
                        .call => .{ .call = .{ .ended = .{ .outcome = .cancelled, .maybe_ran = false, .timed_out = false } } },
                        else => .{ .failed = error.Cancelled },
                    });
                    return r.finish(req, .ok);
                }
                var it = r.calls.iterator();
                while (it.next()) |entry| if (entry.value_ptr.* == target) {
                    try r.cancelCall(entry.key_ptr.*);
                    break;
                };
                // A call held for its URLs ends here.
                if (r.isHeld(target)) r.endHeld(target, .{ .call = .{ .ended = .{ .outcome = .cancelled, .maybe_ran = false, .timed_out = false } } });
                // A tools waiter just stops waiting; the list still arrives.
                for (r.tool_waiters.items, 0..) |w, k| if (w.request == target) {
                    _ = r.tool_waiters.swapRemove(k);
                    r.finish(target, .{ .failed = error.Cancelled });
                    break;
                };
                // A logout is done locally; only the wait for the revocation
                // stops, and its sign-out stays kept.
                for (r.logouts.items, 0..) |l, k| if (l.request == target) {
                    _ = r.logouts.swapRemove(k);
                    r.endLogout(l, .unanswered);
                    break;
                };
                r.finish(req, .ok);
            },
            .login => |l| try r.startLogin(req, l.server, l.open_browser),
            .finish_login => |f| {
                const i = r.engineServer(f.server) orelse {
                    if (req.owned) debug_trace.logf("mcp", "MCP sign-in callback dropped server={s} reason=unknown server", .{f.server});
                    return r.finish(req, .{ .failed = error.UnknownServer });
                };
                const l = r.loginFor(i) orelse {
                    if (req.owned) debug_trace.logf("mcp", "MCP sign-in callback dropped server={s} reason=not signing in", .{f.server});
                    return r.finish(req, .{ .failed = error.NotSigningIn });
                };
                const url = req.owned_url orelse try r.gpa.dupe(u8, f.url);
                req.owned_url = null;
                if (l.callback) |old| r.gpa.free(old);
                l.callback = url;
                try r.engine.finishSignIn(r.resolved.servers[i].name, url);
                r.finish(req, .ok);
            },
            .answer => |a| {
                // `finish` frees the pending question and the answer.
                defer r.finish(req, .ok);
                const name = a.pending.name;
                var scratch: std.heap.ArenaAllocator = .init(r.gpa);
                defer scratch.deinit();
                switch (a.pending.reply) {
                    .input => |input| {
                        const values = if (a.json) |json| inputValuesOf(scratch.allocator(), json, input.requests) else null;
                        if (values) |v| r.respondCall(input.call, v) catch |err| {
                            debug_trace.logf("mcp", "MCP answer not sent server={s} err={s}", .{ name, @errorName(err) });
                        } else {
                            if (r.calls.get(input.call)) |asking| asking.declined = true;
                            // The input request was declined, and this call
                            // should end now; say when the engine didn't take
                            // the cancel, since the call then waits its deadline.
                            r.cancelCall(input.call) catch |err| {
                                debug_trace.logf("mcp", "MCP declined input cancel not sent server={s} err={s}", .{ name, @errorName(err) });
                            };
                        }
                    },
                    .elicit => |id| {
                        // Elicitation ids are per run of a server: the one a
                        // reload replaced never hears it, and nor does its
                        // successor.
                        if (r.serverById(a.pending.server) == null) {
                            debug_trace.logf("mcp", "MCP elicitation answer dropped server={s} reason=the server was reloaded", .{name});
                            return;
                        }
                        const answer = elicitAnswer(scratch.allocator(), a.json) orelse mcp.elicitation.Answer{ .action = .decline };
                        r.answerOn(name, id, answer) catch |err| {
                            debug_trace.logf("mcp", "MCP elicitation answer not sent server={s} err={s}", .{ name, @errorName(err) });
                        };
                    },
                    // The call may have ended meanwhile; it is used only while held.
                    .url_consent => |held| if (r.isHeld(held) and held.url_phase == .consent) {
                        const choice = urlChoice(scratch.allocator(), a.json, held.urls.items.len);
                        const action: @FieldType(mcp.elicitation.Answer, "action") = switch (choice) {
                            .accepted => .accept,
                            .declined => .decline,
                            .cancelled => .cancel,
                        };
                        // Nothing goes back to the server: accept is consent, and
                        // the engine waits for each completion.
                        for (held.urls.items) |need| if (!need.dropped) r.answerOn(name, need.id, .{ .action = action }) catch |err| {
                            debug_trace.logf("mcp", "MCP elicitation answer not sent server={s} err={s}", .{ name, @errorName(err) });
                        };
                        held.url_phase = .none;
                        if (choice != .accepted) return r.endHeld(held, null);
                        held.url_signal.status.store(.pending, .release);
                        held.url_signal.wake.store(false, .release);
                        r.askUrls(held, .waiting) catch |err| {
                            logUrlCallEnded(name, "wait", err);
                            r.endHeld(held, null);
                        };
                    },
                    // Every completion came, or the user chose Retry. The
                    // signal wins over a choice made as it came, as on screen.
                    .url_wait => |held| if (r.isHeld(held) and held.url_phase == .waiting) {
                        // The terminal hung up: the call ends even when its URLs completed.
                        if (a.hung_up) return r.endHeld(held, null);
                        const completed = held.url_signal.status.load(.acquire) == .completed;
                        if (!completed and urlChoice(scratch.allocator(), a.json, held.urls.items.len) != .accepted) return r.endHeld(held, null);
                        r.callAgain(held);
                    },
                }
            },
            .logout => |name| {
                const i = r.engineServer(name) orelse return r.finish(req, .{ .failed = error.UnknownServer });
                const s = r.resolved.servers[i];
                if (s.transport != .http) return r.finish(req, .{ .failed = error.NotHttp });
                // The saved login is the one every other tx uses, and another tx
                // may have saved it after this one took its own: it's revoked
                // too, or it would stay valid at the server
                // (`tests/tla/mcp_host/SharedLogins.tla` LogoutRevokesSaved).
                const saved = r.ensureCredentialStore().lookup(r.gpa, s.credentialKey()) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    error.CredentialStoreUnreadable => return r.finish(req, .{ .failed = error.CredentialStoreUnreadable }),
                    else => blk: {
                        debug_trace.logf("mcp", "MCP saved login not read server={s} err={s}", .{ s.name, @errorName(err) });
                        break :blk null;
                    },
                };
                defer if (saved) |c| secret.zeroAndFree(r.gpa, c);
                // Each revocation is kept before the saved login goes, so one
                // the server never confirms is sent again later
                // (`kept_sign_outs.zig`).
                var held_token = try r.keepHeldSignOut(i);
                defer if (held_token) |kept| kept.deinit(r.gpa);
                const revokes_saved = if (saved) |c| !r.holds(i, c) else false;
                var saved_token = if (revokes_saved) r.keepSignOut(saved.?, s.url.?) else null;
                defer if (saved_token) |kept| kept.deinit(r.gpa);
                // The saved login goes first: a store that can't be read leaves
                // the session signed in rather than half signed out.
                if (r.ensureCredentialStore().remove(r.gpa, s.credentialKey())) |_| {} else |err| switch (err) {
                    error.CredentialStoreUnreadable => {
                        // Nothing is revoked, so nothing stays kept.
                        if (held_token) |kept| kept_sign_outs.forget(r.gpa, r.ensureCredentialStore(), kept.token);
                        if (saved_token) |kept| kept_sign_outs.forget(r.gpa, r.ensureCredentialStore(), kept.token);
                        return r.finish(req, .{ .failed = error.CredentialStoreUnreadable });
                    },
                    else => {
                        debug_trace.logf("mcp", "MCP credential not removed server={s} err={s}", .{ s.name, @errorName(err) });
                        req.logout_kept = err;
                    },
                }
                try r.engine.signOut(s.name);
                // The engine waits for its latest revocation only.
                var last = &held_token;
                if (saved) |c| if (revokes_saved and try r.engine.adoptCredential(s.name, c)) {
                    debug_trace.logf("mcp", "MCP logout also revokes server={s} reason=another tx saved a newer login", .{s.name});
                    try r.engine.signOut(s.name);
                    last = &saved_token;
                };
                // A new login that waits for its check request goes with the logout: its tokens
                // are gone, so the answer would have nothing to save, and "Signed in" would follow
                // a logout (`tests/tla/mcp_host/SignIn.tla` Logout, LoggedOutNeverSaved).
                if (r.confirmingLogin(i)) {
                    debug_trace.logf("mcp", "MCP login dropped server={s} reason=signed out while it waited for the server", .{s.name});
                    r.endLogin(i);
                    r.signInEnded(.{ .sign_in_failed = .{ .server = s.name, .reason = "signed out before the server answered" } }, .{ .host = .signed_out });
                }
                r.flags[i] = .{};
                // A program that exits next would lose a revocation still on
                // its way, so the logout ends when it's answered. Until then,
                // whether it worked isn't known.
                if (!r.engine.revoking(s.name)) {
                    // A kept revocation that isn't on its way couldn't be sent.
                    if (last.*) |kept| {
                        req.logout_revocation = .unconfirmed;
                        req.logout_retry_later = true;
                        kept_sign_outs.endSent(r.gpa, r.ensureCredentialStore(), kept.token, kept.lease, .refused, req.logout_failed_lease);
                    }
                    return r.finish(req, .ok);
                }
                req.logout_revocation = .unconfirmed;
                try r.logouts.append(r.gpa, .{ .server = i, .request = req, .deadline_ms = r.nowMs() + revoke_wait_ms, .kept = last.* });
                last.* = null;
            },
        }
    }

    fn startLogin(r: *Runtime, req: *Request, name: []const u8, open_browser: bool) !void {
        const i = r.engineServer(name) orelse return r.finish(req, .{ .failed = if (r.serverIndex(name) == null) error.UnknownServer else error.Held });
        const s = r.resolved.servers[i];
        // Only HTTP servers sign in, and a shared server is stdio: the
        // transport decides first, so this is an answer, never an assert.
        if (s.transport != .http) return r.finish(req, .{ .failed = error.NotHttp });
        // The sign-in already under way is the one asked for. Ending it would
        // close the port its browser comes back to while the engine keeps its
        // flow, so no sign-in could finish
        // (`tests/tla/mcp_host/SignIn.tla` FlowHasListener).
        if (r.loginFor(i)) |l| {
            // Its browser is done: the server is being asked about the new login.
            if (l.confirming) return r.finish(req, .ok);
            l.open_browser = l.open_browser or open_browser;
            if (l.url) |url| {
                r.notify(.{ .authorize = .{ .server = s.name, .url = url } });
                if (open_browser) r.openBrowser(s.name, url);
            }
            return r.finish(req, .ok);
        }
        // A sign-in that couldn't be saved would last only this session.
        r.ensureCredentialStore().check(r.gpa) catch |err| switch (err) {
            error.CredentialStoreUnreadable => return r.finish(req, .{ .failed = error.CredentialStoreUnreadable }),
            else => debug_trace.logf("mcp", "MCP credential store not checked server={s} err={s}", .{ s.name, @errorName(err) }),
        };
        var listener = loopback.Listener.open(r.io, s.callback_port) catch |err| switch (err) {
            // Only a fixed port can be another app's, and the message names it.
            error.AddressInUse => if (s.callback_port != null) return r.finish(req, .{ .failed = error.CallbackPortInUse }) else return err,
            else => return err,
        };
        const l = r.gpa.create(Login) catch |err| {
            listener.close(r.io);
            return err;
        };
        l.* = .{
            .runtime = r,
            .server = i,
            .name = s.name,
            .listener = listener,
            .deadline_ms = r.nowMs() + login_timeout_ms,
            .open_browser = open_browser,
        };
        l.listener.localhost = s.slack_app;
        r.logins.append(r.gpa, l) catch |err| {
            l.listener.close(r.io);
            r.gpa.destroy(l);
            return err;
        };
        l.group.concurrent(r.io, awaitBrowser, .{l}) catch |err| {
            _ = r.logins.pop();
            l.listener.close(r.io);
            r.gpa.destroy(l);
            return err;
        };
        var buffer: [64]u8 = undefined;
        r.engine.signIn(s.name, l.listener.redirectUri(&buffer)) catch |err| {
            r.endLogin(i);
            return err;
        };
        r.finish(req, .ok);
    }

    fn confirmingLogin(r: *const Runtime, server: usize) bool {
        const l = r.loginFor(server) orelse return false;
        return l.confirming;
    }

    /// The reason an `auth_required` event gives.
    fn reasonOf(required: anytype) login_words.Reason {
        if (required.step_up) return .{ .kind = .more_scopes };
        if (required.refused) |refused| return .{ .kind = .refresh_refused, .code = refused.code };
        if (required.rejected) |rejected| return .{ .kind = .login_refused, .code = rejected.code, .description = rejected.description };
        return .{};
    }

    /// An error the server named, for a log line: only a plain token, never its prose.
    fn logCode(code: ?[]const u8) []const u8 {
        const text = code orelse return "unnamed";
        return if (login_words.isLogSafeCode(text)) text else "unnamed";
    }

    /// The server answered the request that checks server `i`'s new login, or
    /// couldn't (`SignInEnd`). An accepted login, and one that couldn't be
    /// checked, is saved, then reported. A refused one is forgotten with
    /// nothing saved, and the sign-in fails with the server's words, so no
    /// other tx can take it (`tests/tla/mcp_host/SignIn.tla`
    /// `SignedInOnlyAfterCheck`, `RefusedNeverSaved`, `NeverTakeRefused`).
    /// A 401 refuses the login whatever the refresh it started does after
    /// (`checkFailed`, the answer `refuse_unrenewed`).
    fn concludeSignIn(r: *Runtime, i: usize, how: SignInEnd) !void {
        if (!r.confirmingLogin(i)) return;
        const name = r.resolved.servers[i].name;
        switch (how) {
            .accepted, .unchecked => {
                if (how == .unchecked) debug_trace.logf("mcp", "MCP login kept server={s} reason=the check request didn't show whether the server takes the token", .{name});
                try r.saveCredential(i);
                r.flags[i] = .{ .signed_in = true };
                r.endLogin(i);
                r.signInEnded(if (how == .accepted) .{ .signed_in = name } else .{ .signed_in_unchecked = name }, .none);
            },
            .refused => |reason| {
                debug_trace.logf("mcp", "MCP new login dropped server={s} reason=server refused the new login status=401 error={s}", .{ name, logCode(reason.code) });
                // The words first: the reason can borrow the engine's, and forgetting the login ends that.
                var arena: std.heap.ArenaAllocator = .init(r.gpa);
                defer arena.deinit();
                const words = (login_words.refusal(arena.allocator(), name, reason, .new) catch null) orelse "the server refused the new login";
                var buffer: [login_words.max_failure_bytes]u8 = undefined;
                const text = fmt_rt.bufPrint(&buffer, "{s}", .{words}) catch words[0..@min(words.len, buffer.len)];
                r.engine.discardLogin(name) catch |err| debug_trace.logf("mcp", "MCP new login not forgotten server={s} err={s}", .{ name, @errorName(err) });
                // Nothing was saved, so there is nothing to say beyond the sign-in's failure.
                r.flags[i] = .{ .needs_login = true, .refused_new_ms = r.nowMs() };
                r.endLogin(i);
                r.signInEnded(.{ .sign_in_failed = .{ .server = name, .reason = text } }, .{ .login = reason.kind });
                r.endToolWaiters(i, .needs_login);
            },
        }
    }

    /// The request that checks server `i`'s new login failed, and the server didn't say it needs
    /// a login. A 401 to the new token still refused it when the refresh that 401 started then got
    /// no usable answer (a 5xx, a 429, none): the engine holds that 401, so the sign-in ends
    /// refused with the server's words and nothing saved, as if the refresh had never run
    /// (`tests/tla/mcp_host/SignIn.tla` `RefusedNeverSaved`, answer `refuse_unrenewed`). With no 401
    /// held, the server was never heard on the token: a 5xx, a drop, a timeout, or a refresh that
    /// failed before anything was sent. The login is kept, with a note.
    fn checkFailed(r: *Runtime, i: usize) !void {
        const name = r.resolved.servers[i].name;
        const rejected = r.engine.loginRejected(name) orelse return r.concludeSignIn(i, .unchecked);
        debug_trace.logf("mcp", "MCP login check ended without an answer but the server had refused the token server={s} status={d} error={s}", .{ name, rejected.status, logCode(rejected.code) });
        try r.concludeSignIn(i, .{ .refused = .{ .kind = .login_refused, .code = rejected.code, .description = rejected.description } });
    }

    /// The login task: waits for the browser, then hands its address to the owner.
    fn awaitBrowser(l: *Login) std.Io.Cancelable!void {
        const r = l.runtime;
        const url = l.listener.accept(r.io, r.gpa) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            else => {
                debug_trace.logf("mcp", "MCP login listener failed server={s} err={s}", .{ l.name, @errorName(err) });
                return;
            },
        };
        const req = r.gpa.create(Request) catch |err| {
            debug_trace.logf("mcp", "MCP sign-in callback dropped server={s} reason={s}", .{ l.name, dropReason(err) });
            r.gpa.free(url);
            return;
        };
        req.* = .{
            .kind = .{ .finish_login = .{ .server = l.name, .url = url } },
            .alloc = r.gpa,
            .owned = true,
            .owned_url = url,
        };
        r.post(req) catch |err| {
            debug_trace.logf("mcp", "MCP sign-in callback dropped server={s} reason={s}", .{ l.name, dropReason(err) });
            r.gpa.free(url);
            r.gpa.destroy(req);
        };
    }

    /// The URL went out in a notice either way.
    fn openBrowser(r: *Runtime, name: []const u8, url: []const u8) void {
        const opened = url_opener.native_opener.open(r.gpa, url) catch false;
        if (!opened) debug_trace.logf("mcp", "browser not opened for MCP login server={s}", .{name});
    }

    fn loginFor(r: *const Runtime, server: usize) ?*Login {
        for (r.logins.items) |l| if (l.server == server) return l;
        return null;
    }

    fn endLogin(r: *Runtime, server: usize) void {
        for (r.logins.items, 0..) |l, k| if (l.server == server) {
            l.group.cancel(r.io);
            l.listener.close(r.io);
            if (l.callback) |url| r.gpa.free(url);
            if (l.url) |url| r.gpa.free(url);
            r.gpa.destroy(l);
            _ = r.logins.swapRemove(k);
            return;
        };
    }

    fn expireLogins(r: *Runtime) void {
        const now = r.nowMs();
        var k: usize = 0;
        while (k < r.logins.items.len) {
            const l = r.logins.items[k];
            if (l.deadline_ms > now) {
                k += 1;
                continue;
            }
            const name = r.resolved.servers[l.server].name;
            if (l.confirming) {
                // The engine's own timeouts should have ended it; the sign-in doesn't wait longer. It
                // ends as any failed check does: refused when the engine holds a 401 for the token (a
                // refresh or a retry that 401 started is still pending), else kept with a note. So a
                // retry the server would accept, still waiting at this deadline, is refused too: the
                // engine keeps the first 401 until a request carrying the token is answered, and tx
                // saves no login the server refused and has not accepted since. The person can sign
                // in again.
                debug_trace.logf("mcp", "MCP login check ended server={s} reason=no answer in time", .{name});
                r.checkFailed(l.server) catch |err| {
                    debug_trace.logf("mcp", "MCP login not concluded server={s} err={s}", .{ name, @errorName(err) });
                    r.endLogin(l.server);
                };
                continue;
            }
            r.engine.cancelSignIn(name) catch {};
            r.signInEnded(.{ .sign_in_failed = .{ .server = name, .reason = "the browser didn't come back within 5 minutes" } }, .{ .host = .browser_timeout });
            r.endLogin(l.server);
        }
    }

    /// Logouts whose revocation was answered, or waited for long enough.
    fn endLogouts(r: *Runtime) void {
        const now = r.nowMs();
        var k: usize = 0;
        while (k < r.logouts.items.len) {
            const l = r.logouts.items[k];
            const name = r.resolved.servers[l.server].name;
            const on_its_way = r.engine.revoking(name);
            if (l.deadline_ms > now and on_its_way) {
                k += 1;
                continue;
            }
            _ = r.logouts.swapRemove(k);
            r.endLogout(l, sentEnd(r.engine.revocationAnswer(name), on_its_way));
        }
    }

    /// How a logout's revocation ended: `answer` is the server's status, when
    /// it answered, and `on_its_way` whether the request is still being sent.
    fn sentEnd(answer: ?u16, on_its_way: bool) kept_sign_outs.SentEnd {
        if (answer) |status| if (status >= 200 and status < 300) return .confirmed;
        return if (on_its_way) .unanswered else .refused;
    }

    /// Ends a logout that waited for its revocation. A confirmed one forgets
    /// its kept sign-out; any other leaves it kept to send again later
    /// (`kept_sign_outs.endSent`).
    fn endLogout(r: *Runtime, l: PendingLogout, end: kept_sign_outs.SentEnd) void {
        if (end == .confirmed) l.request.logout_revocation = .confirmed;
        if (l.kept) |kept| {
            kept_sign_outs.endSent(r.gpa, r.ensureCredentialStore(), kept.token, kept.lease, end, l.request.logout_failed_lease);
            l.request.logout_retry_later = end != .confirmed;
            kept.deinit(r.gpa);
        }
        r.finish(l.request, .ok);
    }

    fn onEvent(r: *Runtime, event: engine.Event) !void {
        const found = r.serverIndex(event.server);
        const i = found orelse {
            // A call's end still ends the call when the server it named is
            // already gone: a reload that dropped the server ran first, and
            // the shared adapter made this end as it dropped the slot
            // (`shared_servers.zig` `remove`). Nothing else reaches here.
            if (event.kind == .called) return r.onCalled(event.kind.called, null);
            return;
        };
        switch (event.kind) {
            // A failed attempt ends the waits for tools with its reason; the
            // engine keeps trying, so a later request may still get them.
            .phase => |phase| if (explainsFailure(phase)) {
                r.endToolWaiters(i, .failed);
                // The request that checks a new login failed to get an answer. Not a refusal,
                // unless the server's 401 stands (`checkFailed`).
                try r.checkFailed(i);
            },
            .called => |c| try r.onCalled(c, i),
            .progress => |p| {
                const req = r.calls.get(p.call) orelse return;
                if (req.progress == null) return;
                const message = if (p.message) |m| try r.gpa.dupe(u8, m) else null;
                r.mutex.lockUncancelable(r.io);
                defer r.mutex.unlock(r.io);
                // Only the latest waits for the caller.
                if (req.note) |old| if (old.message) |m| r.gpa.free(m);
                req.note = .{ .progress = p.progress, .total = p.total, .message = message };
            },
            .input => |q| {
                const req = r.calls.get(q.call) orelse return r.cancelCall(q.call);
                if (req.asker == null) {
                    // Nobody can answer, so the call ends as one tx could not
                    // give input to: a cancel answer would let the server go on
                    // with nothing the user chose. A shared server runs in an
                    // owner that declares every question UI its sessions can
                    // show, so this is also how a session without a UI answers
                    // a request it could not have made itself.
                    debug_trace.logf("mcp", "MCP input request declined server={s} reason=no question UI", .{event.server});
                    req.declined = true;
                    return r.cancelCall(q.call);
                }
                var pending = r.inputQuestion(i, q.call, q.requests) catch |err| {
                    try r.cancelCall(q.call);
                    return err;
                };
                if (!r.offer(req, pending)) {
                    pending.deinit(r.gpa);
                    req.declined = true;
                    try r.cancelCall(q.call);
                }
            },
            .server => |s| try r.onServer(i, event.server, s),
            .stopped_idle => debug_trace.logf("mcp", "MCP server stopped while idle server={s} idle_ms={d}", .{ event.server, r.options.idle_ms }),
        }
    }

    /// Ends one call. `i` is its server's index, or null when a reload removed
    /// the server before this end arrived: the call still ends, without the
    /// words the server's own state would have added.
    fn onCalled(r: *Runtime, c: anytype, i: ?usize) !void {
        const entry = r.calls.fetchRemove(c.call) orelse {
            if (i) |index| r.releaseRequired(index);
            return;
        };
        const req = entry.value;
        var result = copyCall(r.gpa, req.alloc, c) catch |err| {
            if (i) |index| r.releaseRequired(index);
            return r.finish(req, .{ .failed = err });
        };
        if (req.declined and result == .ended and result.ended.outcome == .cancelled) result.ended.outcome = .unsupported_input;
        if (i) |index| {
            // tx dropped the reply, and a stdio server with it: the
            // server didn't go away by itself.
            if (c.oversized and result == .ended) {
                const s = r.resolved.servers[index];
                debug_trace.logf("mcp", "MCP call reply dropped server={s} transport={s} reason=too_large", .{ s.name, @tagName(s.transport) });
                result.ended.why = if (s.transport == .stdio)
                    "its reply was larger than tx reads in one message, so tx restarted the server"
                else
                    "its reply was larger than tx reads in one message, so tx dropped it";
                result.ended.too_large = if (s.transport == .stdio) .restarted else .dropped;
            }
            if (result == .ended and result.ended.outcome == .transport_failed) {
                const down = if (r.enginePhase(index)) |p| explainsFailure(p) else false;
                if (down) result.ended.why = r.failureText(req.alloc, index) catch null;
            }
            // The server sent something tx could not read: a 2xx body that is no JSON-RPC message,
            // or a line that no request named, whose grace ran out. Nothing of it is logged,
            // only its length.
            if (result == .ended and result.ended.outcome == .malformed and (c.refused_body or c.refused_bytes > 0)) {
                const s = r.resolved.servers[index];
                debug_trace.logf("mcp", "MCP call ended server={s} transport={s} code=malformed reason={s} bytes={d}", .{ s.name, @tagName(s.transport), if (c.refused_body) "unreadable_body" else "unreadable_line", c.refused_bytes });
            }
            // A lost call logs its reason and whether the link restarted; an oversized one logged above.
            if (c.outcome == .lost and !c.oversized) {
                const s = r.resolved.servers[index];
                var line_buf: [lost_call_line_max_bytes]u8 = undefined;
                // Every lost call carries its reason; `unknown` would mean a path forgot to set it.
                const why = if (c.lost_why) |w| @tagName(w) else "unknown";
                debug_trace.logf("mcp", "{s}", .{lostCallLine(&line_buf, s.name, @tagName(s.transport), why, c.protocol, c.status, c.restarted)});
            }
            if (r.holdForUrls(index, req, result)) return;
        }
        r.finish(req, .{ .call = result });
    }

    fn onServer(r: *Runtime, i: usize, name: []const u8, event: mcp.server.Event) !void {
        switch (event) {
            .tools => |t| {
                // The sign-in is announced before the listing gives up for it
                // (`src/mcp/auth/client.zig`), so this is the listing that
                // 401 ended.
                if (r.flags[i].relisting) {
                    r.flags[i].relisting = false;
                    if (!t.ok and t.needs_auth) return;
                }
                var k: usize = 0;
                while (k < r.tool_waiters.items.len) {
                    const w = r.tool_waiters.items[k];
                    if (w.server != i) {
                        k += 1;
                        continue;
                    }
                    _ = r.tool_waiters.swapRemove(k);
                    const result: Allocator.Error!ToolsResult = if (t.ok)
                        if (r.copyTools(w.request.alloc, name)) |list| .{ .tools = list } else |err| err
                    else if (t.needs_auth)
                        .needs_login
                    else if (r.lastError(w.request.alloc, i)) |why| .{ .failed = why } else |err| err;
                    r.finish(w.request, if (result) |ok| .{ .tools = ok } else |err| .{ .failed = err });
                }
                // The request that checks a new login: what the server says to
                // the new tokens ends the sign-in. A refusal comes as `auth_required`.
                if (r.confirmingLogin(i)) {
                    if (t.ok) try r.concludeSignIn(i, .accepted) else if (!t.needs_auth) try r.checkFailed(i);
                }
            },
            .failed => |why| if (r.confirmingLogin(i)) switch (why) {
                // The refusal arrives as `auth_required`.
                .needs_auth => {},
                else => try r.checkFailed(i),
            },
            .auth_required => |required| {
                // A new login waits for the answer to its check request: that answer ends the
                // sign-in, before the branch for an unreadable store below can take it.
                if (r.confirmingLogin(i)) {
                    // The server wants more scopes than the new login has: it knew the token.
                    if (required.step_up) try r.concludeSignIn(i, .accepted) else return r.concludeSignIn(i, .{ .refused = reasonOf(required) });
                }
                // The store this tx couldn't read at the start may hold the
                // login: it's read again first. While it still can't be read,
                // a sign-in couldn't be saved either, so the server is down
                // for that reason, not waiting for a sign-in.
                if (!required.step_up and r.store_unread != null) {
                    if (try r.pickUpLogin(i)) {
                        debug_trace.logf("mcp", "MCP saved login read again server={s} reason=the store wasn't read at the start", .{name});
                        r.flags[i].relisting = true;
                        return r.needToolsOf(name);
                    }
                    if (r.store_unread) |err| {
                        r.flags[i].needs_login = true;
                        r.flags[i].signed_in = false;
                        // Why the server refused is kept for when the store reads: the status
                        // says the store can't be read until then.
                        r.flags[i].login.set(reasonOf(required));
                        sign_in_events.record(name, .needs_login, .{ .host = .store_unreadable });
                        debug_trace.logf("mcp", "MCP login not asked for server={s} reason=saved logins not read err={s}", .{ name, @errorName(err) });
                        return r.endToolWaiters(i, .failed);
                    }
                }
                r.flags[i].needs_login = true;
                // Only a step-up keeps the login working for what it had;
                // otherwise the saved one, if any, doesn't sign anything in.
                if (!required.step_up) r.flags[i].signed_in = false;
                const reason = reasonOf(required);
                r.flags[i].login.set(reason);
                if (required.refused) |refused| {
                    debug_trace.logf("mcp", "MCP login dropped server={s} reason=refresh refused status={d} error={s}", .{ name, refused.status, refused.code });
                } else if (required.rejected) |rejected| {
                    debug_trace.logf("mcp", "MCP login refused server={s} reason=server refused the saved login status={d} error={s}", .{ name, rejected.status, logCode(rejected.code) });
                } else {
                    debug_trace.logf("mcp", "MCP login needed server={s} reason={s}", .{ name, if (required.step_up) "more scopes" else "sign-in required" });
                }
                r.signInEnded(.{ .needs_login = name }, .{ .login = reason.kind });
                // Nothing comes until someone logs in.
                r.endToolWaiters(i, .needs_login);
            },
            .authorize => |authorize| {
                r.notify(.{ .authorize = .{ .server = name, .url = authorize } });
                for (r.logins.items) |l| if (l.server == i) {
                    // Only a return carrying this sign-in's state ends its wait.
                    l.listener.expect(r.io, authorize);
                    // Out of memory, a login asked for again just doesn't show it.
                    if (r.gpa.dupe(u8, authorize)) |url| {
                        if (l.url) |old| r.gpa.free(old);
                        l.url = url;
                    } else |_| {}
                    if (l.open_browser) r.openBrowser(name, authorize);
                };
            },
            .signed_in => {
                // The engine holds the new tokens, unsaved. The server hasn't
                // taken them yet: it is asked, and its answer ends the sign-in.
                const l = r.loginFor(i) orelse {
                    try r.saveCredential(i);
                    r.flags[i] = .{ .signed_in = true };
                    return r.signInEnded(.{ .signed_in = name }, .none);
                };
                l.confirming = true;
                l.deadline_ms = r.nowMs() + confirm_wait_ms;
                // A list kept from an earlier login would answer without asking.
                r.reconnectOf(name) catch |err| {
                    debug_trace.logf("mcp", "MCP login check not sent server={s} err={s}", .{ name, @errorName(err) });
                    try r.concludeSignIn(i, .unchecked);
                };
            },
            .sign_in_failed => |f| {
                // The host's own end of a login (the browser's deadline, a logout, a config change) cancels the
                // engine's flow, which then reports it as cancelled: a login has one end, the host's first.
                if (r.loginFor(i) == null) return debug_trace.logf("mcp", "MCP late sign-in end dropped server={s} why={s}", .{ name, @tagName(f.why) });
                // The message can point into the callback address the login
                // holds, so it is put in words before the login goes.
                var buffer: [512]u8 = undefined;
                const reason = signInFailure(&buffer, f.why, f.message);
                r.endLogin(i);
                r.signInEnded(.{ .sign_in_failed = .{ .server = name, .reason = reason } }, .{ .failure = f.why });
            },
            .tools_stale => _ = r.tools_epochs[i].fetchAdd(1, .release),
            // A new login's tokens are saved once the server has taken them
            // (`concludeSignIn`); a refresh meanwhile is saved with them.
            .credential => if (!r.confirmingLogin(i)) try r.saveCredential(i),
            .refresh_due => try r.refreshDue(i),
            .refresh_ended => r.endRefresh(i),
            .elicit => |x| {
                // A question in a slot means a URL that slot held is gone.
                r.dropUrlSlot(i, x.id.slot);
                if (x.required) {
                    // Listed in a call's -32042 answer: that call's `.called`
                    // comes next and takes it.
                    const params = try r.gpa.dupe(u8, x.params);
                    r.required.append(r.gpa, .{ .server = i, .need = .{ .id = x.id, .params = params } }) catch |err| {
                        r.gpa.free(params);
                        return err;
                    };
                } else {
                    // Nobody can answer: dismissed without a choice.
                    const cancel: mcp.elicitation.Answer = .{ .action = .cancel };
                    const req = r.callAsking(name) orelse {
                        debug_trace.logf("mcp", "MCP elicitation answered cancel server={s} reason=no call can ask", .{name});
                        return r.answerOn(name, x.id, cancel);
                    };
                    const json = try fmt_rt.allocPrint(r.gpa, "{{\"elicitation\":{{\"method\":\"elicitation/create\",\"params\":{s}}}}}", .{x.params});
                    var pending: Pending = .{ .name = r.resolved.servers[i].name, .server = r.ids[i], .json = json, .version = r.versionCopy(i), .reply = .{ .elicit = x.id } };
                    if (!r.offer(req, pending)) {
                        pending.deinit(r.gpa);
                        return r.answerOn(name, x.id, cancel);
                    }
                }
                try r.holdUrl(i, x.id.slot, x.params);
            },
            .elicitation_complete => |slot| {
                r.urlCompleted(i, slot);
                r.endUrl(i, slot, true);
            },
            .elicit_withdrawn => |slot| {
                r.dropWithdrawn(i, slot);
                r.dropUrlSlot(i, slot);
                r.endUrl(i, slot, false);
            },
            else => {},
        }
    }

    /// The server withdrew its 2025 question in `slot`: one no call has shown
    /// yet is never shown. One on screen stays, and its answer is refused.
    fn dropWithdrawn(r: *Runtime, i: usize, slot: u8) void {
        r.mutex.lockUncancelable(r.io);
        defer r.mutex.unlock(r.io);
        var it = r.calls.valueIterator();
        while (it.next()) |req| if (req.*.question) |*q| {
            if (q.server != r.ids[i] or q.reply != .elicit or q.reply.elicit.slot != slot) continue;
            debug_trace.logf("mcp", "MCP question dropped server={s} reason=withdrawn before it was shown", .{r.resolved.servers[i].name});
            q.deinit(r.gpa);
            req.*.question = null;
            return;
        };
    }

    /// Keeps a 2025 URL question's id, which its completion names.
    fn holdUrl(r: *Runtime, i: usize, slot: u8, params: []const u8) !void {
        if (r.options.url_completions == null) return;
        var form: mcp.elicitation.Form = .{};
        const request = mcp.elicitation.parse(params, &form) catch return;
        const raw = request.elicitation_id orelse return;
        const parsed = json_decode.parseFromSlice([]const u8, r.gpa, raw, .{}) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return,
        };
        defer parsed.deinit();
        const id = try r.gpa.dupe(u8, parsed.value);
        errdefer r.gpa.free(id);
        // A slot used again holds a new question.
        r.endUrl(i, slot, false);
        try r.url_questions.append(r.gpa, .{ .server = i, .slot = slot, .id = id });
    }

    /// The server completed or withdrew the URL question in `slot`.
    fn endUrl(r: *Runtime, i: usize, slot: u8, completed: bool) void {
        for (r.url_questions.items, 0..) |q, k| if (q.server == i and q.slot == slot) {
            _ = r.url_questions.swapRemove(k);
            defer r.gpa.free(q.id);
            if (completed) if (r.options.url_completions) |sink| sink.complete(.{
                .server_name = r.resolved.servers[i].name,
                .elicitation_id = q.id,
                .connection_generation = 0,
                .client_generation = 0,
                .auth_generation = 0,
            });
            return;
        };
    }

    /// A 2025 server's -32042 answer listed URLs the user must open first: a
    /// call that can ask is held for them, and asked. False when it ends now.
    fn holdForUrls(r: *Runtime, i: usize, req: *Request, result: CallResult) bool {
        const listed = for (r.required.items) |q| {
            if (q.server == i) break true;
        } else false;
        if (!listed) return false;
        const name = r.resolved.servers[i].name;
        if (req.asker == null or result != .failure or result.failure.code != url_elicitation_required) {
            debug_trace.logf("mcp", "MCP elicitation answered cancel server={s} reason=no call can ask", .{name});
            r.releaseRequired(i);
            return false;
        }
        r.holdUrls(i, req, result) catch |err| {
            logUrlCallEnded(name, "hold", err);
            r.unhold(req);
            r.releaseRequired(i);
            return false;
        };
        return true;
    }

    fn holdUrls(r: *Runtime, i: usize, req: *Request, result: CallResult) Allocator.Error!void {
        try r.held.ensureUnusedCapacity(r.gpa, 1);
        req.url_server = i;
        r.held.appendAssumeCapacity(req);
        var k: usize = 0;
        while (k < r.required.items.len) {
            if (r.required.items[k].server != i) {
                k += 1;
                continue;
            }
            try req.urls.append(r.gpa, r.required.items[k].need);
            _ = r.required.orderedRemove(k);
        }
        req.url_failure = result;
        try r.askUrls(req, .consent);
    }

    /// Offers a held call's URLs to its caller: for consent, or with the
    /// call's signal while the server completes them.
    fn askUrls(r: *Runtime, req: *Request, phase: @FieldType(Request, "url_phase")) Allocator.Error!void {
        var out: std.Io.Writer.Allocating = .init(r.gpa);
        defer out.deinit();
        // An allocating writer fails only when allocation does.
        out.writer.writeByte('{') catch return error.OutOfMemory;
        // A key per URL, "a" on: a call holds at most one per engine slot.
        for (req.urls.items, 0..) |need, n| {
            if (n > 0) out.writer.writeByte(',') catch return error.OutOfMemory;
            const key = [_]u8{ '"', 'a' + @as(u8, @intCast(n)), '"' };
            out.writer.writeAll(&key) catch return error.OutOfMemory;
            out.writer.writeAll(":{\"method\":\"elicitation/create\",\"params\":") catch return error.OutOfMemory;
            out.writer.writeAll(need.params) catch return error.OutOfMemory;
            out.writer.writeByte('}') catch return error.OutOfMemory;
        }
        out.writer.writeByte('}') catch return error.OutOfMemory;
        const pending: Pending = .{
            .name = r.resolved.servers[req.url_server].name,
            .server = r.ids[req.url_server],
            .json = try out.toOwnedSlice(),
            .version = r.versionCopy(req.url_server),
            .reply = if (phase == .consent) .{ .url_consent = req } else .{ .url_wait = req },
        };
        r.mutex.lockUncancelable(r.io);
        // A question the call left unasked ended with that call.
        var stale = req.question;
        req.question = pending;
        r.mutex.unlock(r.io);
        if (stale) |*p| p.deinit(r.gpa);
        req.url_phase = phase;
    }

    fn isHeld(r: *const Runtime, req: *Request) bool {
        return std.mem.findScalar(*Request, r.held.items, req) != null;
    }

    /// Ends a held call with its -32042 answer, or with `result`.
    fn endHeld(r: *Runtime, req: *Request, result: ?Request.Outcome) void {
        const failure: Request.Outcome = if (req.url_failure) |f| .{ .call = f } else .{ .failed = error.Cancelled };
        r.unhold(req);
        r.finish(req, result orelse failure);
    }

    /// Takes a call off the held list and lets go of its URLs. A waiting
    /// question still on screen closes as Cancel.
    fn unhold(r: *Runtime, req: *Request) void {
        if (std.mem.findScalar(*Request, r.held.items, req)) |k| _ = r.held.orderedRemove(k);
        const name = r.resolved.servers[req.url_server].name;
        for (req.urls.items) |need| {
            // One still shown is dismissed; the engine refuses the rest.
            if (!need.dropped and !need.seen) r.answerOn(name, need.id, .{ .action = .cancel }) catch {};
            r.gpa.free(need.params);
        }
        req.urls.clearAndFree(r.gpa);
        if (req.url_phase == .waiting) {
            req.url_signal.status.store(.cancelled, .release);
            req.url_signal.wake.store(true, .release);
        }
        req.url_phase = .none;
    }

    /// The user opened every URL, and the server completed them or the user
    /// chose Retry: the call goes again, as a new request.
    fn callAgain(r: *Runtime, req: *Request) void {
        const failure = req.url_failure orelse CallResult{ .ended = .{ .outcome = .cancelled, .maybe_ran = false, .timed_out = false } };
        req.url_failure = null;
        r.unhold(req);
        r.send(req, req.url_server) catch |err| {
            logUrlCallEnded(r.resolved.servers[req.url_server].name, "again", err);
            r.finish(req, .{ .call = failure });
        };
    }

    /// Sends a call to server `i`'s engine and waits for its `.called`.
    fn send(r: *Runtime, req: *Request, i: usize) !void {
        const c = req.kind.call;
        // Room first: a call the engine took must have its waiter.
        try r.calls.ensureUnusedCapacity(r.gpa, 1);
        const handle_ = try r.callOnServer(r.resolved.servers[i].name, c.tool, c.arguments);
        if (req.observation) |call_| call_.engineRequest(handle_);
        r.calls.putAssumeCapacity(handle_, req);
    }

    /// URLs a -32042 answer listed that no call holds: dismissed.
    fn releaseRequired(r: *Runtime, i: usize) void {
        var k: usize = 0;
        while (k < r.required.items.len) {
            const q = r.required.items[k];
            if (q.server != i) {
                k += 1;
                continue;
            }
            _ = r.required.orderedRemove(k);
            // A question this session can no longer show is answered with a
            // cancel; say when that answer didn't go, since the server keeps
            // the slot until it is.
            r.answerOn(r.resolved.servers[i].name, q.need.id, .{ .action = .cancel }) catch |err| {
                debug_trace.logf("mcp", "MCP required question cancel not sent server={s} err={s}", .{ r.resolved.servers[i].name, @errorName(err) });
            };
            r.gpa.free(q.need.params);
        }
    }

    /// The URL a held call has in `slot` can't complete any more: another
    /// question took the slot, or the server withdrew it.
    fn dropUrlSlot(r: *Runtime, i: usize, slot: u8) void {
        for (r.held.items) |req| if (req.url_server == i) {
            for (req.urls.items) |*need| if (need.id.slot == slot and !need.seen) {
                need.dropped = true;
            };
        };
    }

    /// The server completed the URL in `slot`: a held call counts it, and
    /// once every URL it waits for has come, its waiting question closes.
    fn urlCompleted(r: *Runtime, i: usize, slot: u8) void {
        for (r.held.items) |req| if (req.url_server == i) {
            var all = true;
            for (req.urls.items) |*need| {
                if (need.id.slot == slot and !need.dropped) need.seen = true;
                all = all and need.seen;
            }
            if (all and req.url_phase == .waiting) {
                req.url_signal.status.store(.completed, .release);
                req.url_signal.wake.store(true, .release);
            }
        };
    }

    fn saveCredential(r: *Runtime, i: usize) !void {
        const s = r.resolved.servers[i];
        if (s.url == null) return;
        var out: std.Io.Writer.Allocating = .init(r.gpa);
        defer {
            std.crypto.secureZero(u8, out.writer.buffer);
            out.deinit();
        }
        if (try r.engine.saveCredential(s.name, &out.writer)) {
            // A refresh's save is its last step under the refresh lock.
            for (r.refreshes.items) |*f| if (f.server == i) if (f.lock) |*l| l.restamp();
            if (r.ensureCredentialStore().put(r.gpa, s.credentialKey(), out.written())) {
                // Only a saved login is this process's own; one that wasn't
                // leaves the store's as it was, for a refusal to remove.
                r.flags[i].tried = credentials.digest(out.written());
                r.flags[i].not_saved = false;
            } else |err| {
                debug_trace.logf("mcp", "MCP credential not saved server={s} err={s}", .{ s.name, @errorName(err) });
                if (r.flags[i].not_saved) return;
                r.flags[i].not_saved = true;
                var buf: [320]u8 = undefined;
                r.signInEnded(.{ .not_saved = .{ .server = s.name, .reason = r.ensureCredentialStore().writeFailure(&buf, err) } }, .{ .host = .store_write_failed });
            }
        } else {
            // The tokens are gone, so this process is signed out whatever
            // the store holds.
            r.flags[i].signed_in = false;
            const own = r.flags[i].tried orelse return debug_trace.logf("mcp", "MCP login dropped server={s} saved=none", .{s.name});
            // Only this process's own login goes: one another tx saved since
            // stays, for the next request to take.
            const removed = r.ensureCredentialStore().removeIfSame(r.gpa, s.credentialKey(), own) catch |err| {
                return debug_trace.logf("mcp", "MCP credential not removed server={s} err={s}", .{ s.name, @errorName(err) });
            };
            debug_trace.logf("mcp", "MCP login dropped server={s} saved={s}", .{ s.name, if (removed) "removed" else "kept, another tx saved a newer one" });
        }
    }

    // ---- reload ----

    /// The owner's side of `reload`. What can fail before a server is touched
    /// comes first; only the engine's own reload can fail after that.
    fn applyReload(
        r: *Runtime,
        configs: []const mcp_contract.McpServerConfig,
        inherited: *const std.process.Environ.Map,
        mod_pins: ModPinsArg,
        mods_root: ModsRootArg,
    ) !Reloaded {
        var scratch: std.heap.ArenaAllocator = .init(r.gpa);
        defer scratch.deinit();
        const s = scratch.allocator();
        const next = try config.resolve(s, configs, inherited, r.options.workspace_root, io_mod.homeDir());
        const n = next.servers.len;
        const routing = r.options.share != null and r.shared != null;
        // What a caller reads after the reload: the servers, and which kept running.
        const arena = r.arena.allocator();
        const kept_servers = try config.keepServers(arena, next.servers, r.resolved.servers);
        const shared = try arena.dupe(bool, next.shared);
        // With sharing, the runtime keeps the configs the local engine runs,
        // and each shared server's own config goes to the owner.
        const kept_next_engine: []mcp.engine.Config = if (routing) try config.keepEngineConfigs(arena, next.engine) else &.{};
        const kept = try arena.alloc(bool, n);
        @memset(kept, false);
        const kept_shared = try s.alloc(bool, n);
        @memset(kept_shared, false);
        var dropped = false;
        // The configs the local engine takes after the reload, and the server
        // each of its slots runs.
        var local_configs: std.ArrayList(mcp.engine.Config) = .empty;
        defer local_configs.deinit(s);
        var local_servers: std.ArrayList(usize) = .empty;
        defer local_servers.deinit(s);
        if (routing) {
            const sh = &r.shared.?;
            // A shared server keeps its slot while its name and launch config
            // are the same.
            for (next.servers, 0..) |server, j| {
                if (!next.shared[j]) continue;
                const key = sh.keyOf(server.name) orelse continue;
                const c = kept_next_engine[std.mem.findScalar(usize, next.engine_server, j) orelse continue];
                if (std.mem.eql(u8, &key, &share_key.ofMod(c, server.mod_name))) kept_shared[j] = true;
            }
            // Any other slot goes: its key changed, it was removed, or it is
            // no longer shared. Its calls end as cancelled through the
            // adapter, a tool list asked of it is asked again, and the owner
            // drops this session from the key, so a server no other session
            // holds stops now.
            var k: usize = sh.slots.items.len;
            while (k > 0) {
                k -= 1;
                const slot = sh.slots.items[k];
                var keep = false;
                for (next.servers, kept_shared) |server, keep_now| {
                    if (keep_now and std.mem.eql(u8, server.name, slot.name)) keep = true;
                }
                if (keep) continue;
                if (r.serverIndex(slot.name)) |old| {
                    r.requeueToolWaiters(old);
                    r.endServerQuestions(old);
                }
                dropped = true;
                sh.remove(slot.name);
            }
            for (kept_next_engine, next.engine_server) |c, j| {
                if (next.shared[j]) continue;
                try local_configs.append(s, c);
                try local_servers.append(s, j);
            }
            for (kept_next_engine, next.engine_server) |c, j| kept[j] = if (next.shared[j]) kept_shared[j] else r.engine.keeps(c);
            // A shared server that had no slot, or lost it, registers again
            // here; registering with the owner waits for its first use.
            for (kept_next_engine, next.engine_server) |c, j| {
                if (!next.shared[j] or kept_shared[j]) continue;
                try sh.add(kept_servers[j].name, c);
            }
        } else {
            try local_configs.appendSlice(s, next.engine);
            try local_servers.appendSlice(s, next.engine_server);
            for (next.engine, next.engine_server) |c, j| kept[j] = r.engine.keeps(c);
        }
        const engine_server = try arena.dupe(usize, local_servers.items);
        const engine_configs: []mcp.engine.Config = if (routing) try arena.dupe(mcp.engine.Config, local_configs.items) else &.{};
        // Each new server's old index, and each old one's new index, for the
        // servers that keep running as they were.
        const from = try s.alloc(?usize, n);
        for (next.servers, kept, from) |server, k, *f| f.* = if (k) r.serverIndex(server.name) else null;
        const to = try s.alloc(?usize, r.resolved.servers.len);
        @memset(to, null);
        for (from, 0..) |f, j| if (f) |i| {
            to[i] = j;
        };
        const flags = try r.gpa.alloc(Flags, n);
        errdefer r.gpa.free(flags);
        const ids = try r.gpa.alloc(u64, n);
        errdefer r.gpa.free(ids);
        const epochs = try r.gpa.alloc(std.atomic.Value(u64), n);
        errdefer r.gpa.free(epochs);
        for (from, flags, ids, epochs) |f, *flag, *id, *epoch| {
            flag.* = if (f) |i| r.flags[i] else .{};
            id.* = if (f) |i| r.ids[i] else r.newId();
            epoch.* = .init(if (f) |i| r.tools_epochs[i].load(.acquire) else 0);
        }

        for (r.resolved.engine_server) |i| if (to[i] == null) {
            dropped = true;
            r.dropServer(i, next.servers);
        };
        try r.pin_tracker.prepare(r.gpa, r.io, mod_pins, mods_root, local_configs.items, local_servers.items, next.servers, &r.engine);
        errdefer r.pin_tracker.rollback(r.gpa);
        // The engine copies what it keeps; the rest goes with `scratch`.
        try r.engine.reload(local_configs.items);
        r.pin_tracker.commit(r.gpa, mod_pins);
        r.moveServers(to);
        r.mutex.lockUncancelable(r.io);
        const old_flags = r.flags;
        const old_ids = r.ids;
        const old_epochs = r.tools_epochs;
        r.resolved = .{ .servers = kept_servers, .shared = shared, .engine = engine_configs, .engine_server = engine_server };
        r.flags = flags;
        r.ids = ids;
        r.tools_epochs = epochs;
        r.mutex.unlock(r.io);
        // Other threads read the epochs only under `mutex`.
        r.gpa.free(old_flags);
        r.gpa.free(old_ids);
        r.gpa.free(old_epochs);
        var added: usize = 0;
        if (routing) {
            for (from, next.servers) |f, server| {
                if (f == null and server.held == null) added += 1;
            }
        } else {
            for (next.engine_server) |j| {
                if (from[j] == null) added += 1;
            }
        }
        for (engine_server) |j| if (from[j] == null) r.adoptSaved(j);
        var same: usize = 0;
        for (kept) |k| same += @intFromBool(k);
        debug_trace.logf("mcp", "MCP config reloaded servers={d} kept={d} fresh={d} dropped={s}", .{ n, same, added, if (dropped) "yes" else "no" });
        return .{ .kept = kept, .dropped = dropped };
    }

    /// A tool list asked of server `i` is asked again: whatever has its name
    /// after the reload answers, in the engine or in the owner.
    fn requeueToolWaiters(r: *Runtime, i: usize) void {
        var k: usize = 0;
        while (k < r.tool_waiters.items.len) {
            const w = r.tool_waiters.items[k];
            if (w.server != i) {
                k += 1;
                continue;
            }
            _ = r.tool_waiters.swapRemove(k);
            r.mutex.lockUncancelable(r.io);
            const queued = if (r.queue.append(r.gpa, w.request)) |_| true else |_| false;
            r.mutex.unlock(r.io);
            if (queued) r.engine.wake() else r.finish(w.request, .{ .failed = error.OutOfMemory });
        }
    }

    /// Old server `i` doesn't run on as it was: removed, held back, or
    /// replaced. Its calls end, as they may have run; a tool list asked of it
    /// is asked again of whatever has its name now; its sign-in, logout,
    /// refresh, and URL questions end. `next` is the servers after the reload.
    fn dropServer(r: *Runtime, i: usize, next: []const config.Server) void {
        const name = r.resolved.servers[i].name;
        const successor: ?config.Server = for (next) |s| {
            if (std.mem.eql(u8, s.name, name)) break s;
        } else null;
        const why = if (successor == null) "removed" else if (successor.?.held != null) "held back" else "changed";
        debug_trace.logf("mcp", "MCP server stops for a reload server={s} reason={s}", .{ name, why });
        while (r.callOn(name)) |waiting| {
            _ = r.calls.remove(waiting.handle);
            r.finish(waiting.request, .{ .call = .{ .ended = .{
                .outcome = .cancelled,
                .maybe_ran = r.callSentOf(waiting.handle),
                .timed_out = false,
                .why = "the MCP config changed, and tx stopped the server",
            } } });
        }
        r.requeueToolWaiters(i);
        if (r.loginFor(i) != null) {
            var buf: [320]u8 = undefined;
            const reason = if (successor != null and successor.?.held == null)
                fmt_rt.bufPrint(&buf, "the MCP config changed before the browser came back; run /mcp login {s} again", .{name}) catch "the MCP config changed before the browser came back"
            else
                "the MCP config changed before the browser came back";
            r.signInEnded(.{ .sign_in_failed = .{ .server = name, .reason = reason } }, .{ .host = .config_changed });
            r.endLogin(i);
        }
        var k: usize = 0;
        while (k < r.logouts.items.len) {
            const l = r.logouts.items[k];
            if (l.server != i) {
                k += 1;
                continue;
            }
            _ = r.logouts.swapRemove(k);
            r.endLogout(l, .unanswered);
        }
        r.endRefresh(i);
        r.endServerQuestions(i);
    }

    /// Server `i` is gone: a call it held for its 2025 URLs ends, and the URL
    /// questions it left end with it.
    fn endServerQuestions(r: *Runtime, i: usize) void {
        var k: usize = 0;
        while (k < r.held.items.len) {
            const req = r.held.items[k];
            if (req.url_server != i) {
                k += 1;
                continue;
            }
            r.endHeld(req, .{ .call = .{ .ended = .{ .outcome = .cancelled, .maybe_ran = false, .timed_out = false, .why = "the MCP config changed, and tx stopped the server" } } });
        }
        k = 0;
        while (k < r.required.items.len) {
            if (r.required.items[k].server != i) {
                k += 1;
                continue;
            }
            r.gpa.free(r.required.orderedRemove(k).need.params);
        }
        k = 0;
        while (k < r.url_questions.items.len) {
            if (r.url_questions.items[k].server != i) {
                k += 1;
                continue;
            }
            r.gpa.free(r.url_questions.swapRemove(k).id);
        }
    }

    /// Points what waits on a server that kept running at its new index;
    /// `dropServer` ended the rest.
    fn moveServers(r: *Runtime, to: []const ?usize) void {
        for (r.tool_waiters.items) |*w| w.server = to[w.server].?;
        for (r.logins.items) |l| l.server = to[l.server].?;
        for (r.logouts.items) |*l| l.server = to[l.server].?;
        for (r.refreshes.items) |*f| f.server = to[f.server].?;
        for (r.held.items) |req| req.url_server = to[req.url_server].?;
        for (r.required.items) |*q| q.server = to[q.server].?;
        for (r.url_questions.items) |*q| q.server = to[q.server].?;
    }

    /// A server a reload added signs in with the login saved for it, as
    /// `restoreCredentials` does at the start, and a store that can't be
    /// read is noted in `store_unread` the same way.
    fn adoptSaved(r: *Runtime, i: usize) void {
        const s = r.resolved.servers[i];
        if (s.url == null) return;
        const found = r.ensureCredentialStore().lookup(r.gpa, s.credentialKey()) catch |err| {
            if (err != error.OutOfMemory) r.store_unread = err;
            return debug_trace.logf("mcp", "MCP saved login not read server={s} err={s}", .{ s.name, @errorName(err) });
        };
        r.store_unread = null;
        const saved = found orelse return;
        defer secret.zeroAndFree(r.gpa, saved);
        r.engine.restoreCredential(s.name, saved) catch |err| {
            return debug_trace.logf("mcp", "MCP credential not loaded server={s} err={s}", .{ s.name, @errorName(err) });
        };
        r.flags[i].signed_in = true;
        r.flags[i].tried = credentials.digest(saved);
    }

    /// A call still waiting on server `name`.
    fn callOn(r: *Runtime, name: []const u8) ?struct { handle: engine.Handle, request: *Request } {
        var it = r.calls.iterator();
        while (it.next()) |entry| {
            if (std.mem.eql(u8, entry.value_ptr.*.kind.call.server, name)) return .{ .handle = entry.key_ptr.*, .request = entry.value_ptr.* };
        }
        return null;
    }

    fn serverById(r: *const Runtime, id: u64) ?usize {
        return std.mem.findScalar(u64, r.ids, id);
    }

    fn newId(r: *Runtime) u64 {
        defer r.next_id += 1;
        return r.next_id;
    }

    fn shutdown(r: *Runtime) void {
        while (r.logins.items.len > 0) {
            // Only a config change ends a host while it signs in: the
            // shell's "Signing in" clears, and it says why.
            const server = r.logins.items[0].server;
            const name = r.resolved.servers[server].name;
            var buf: [320]u8 = undefined;
            const reason = fmt_rt.bufPrint(&buf, "the MCP config changed before the browser came back; run /mcp login {s} again", .{name}) catch
                "the MCP config changed before the browser came back; sign in again";
            r.signInEnded(.{ .sign_in_failed = .{ .server = name, .reason = reason } }, .{ .host = .config_changed });
            r.endLogin(server);
        }
        // A shared call still waiting ends as cancelled: the owner is told,
        // and its request ends as a stopped one, like a local call's.
        if (r.shared) |*s| {
            var waiting = r.calls.iterator();
            while (waiting.next()) |entry| if (s.owns(entry.key_ptr.*)) s.cancel(entry.key_ptr.*);
        }
        var it = r.calls.valueIterator();
        while (it.next()) |req| r.finish(req.*, .{ .failed = error.Stopped });
        r.calls.clearRetainingCapacity();
        while (r.held.items.len > 0) r.endHeld(r.held.items[0], .{ .failed = error.Stopped });
        for (r.required.items) |q| r.gpa.free(q.need.params);
        r.required.clearRetainingCapacity();
        for (r.tool_waiters.items) |w| r.finish(w.request, .{ .failed = error.Stopped });
        r.tool_waiters.clearRetainingCapacity();
        for (r.logouts.items) |l| r.endLogout(l, .unanswered);
        r.logouts.clearRetainingCapacity();
        for (r.refreshes.items) |*f| if (f.lock) |*l| l.release();
        r.refreshes.clearRetainingCapacity();
        // Requests queued after the last drain.
        _ = r.drain();
        r.flush();
        // Before the engine: the adapter's reader thread wakes it.
        if (r.shared) |*s| s.deinit();
        r.engine.deinit();
        // A retired host was replaced while tx may stay running (including when
        // loadHost returns null for zero servers), so collect its dropped mod
        // versions once its servers stop (`tests/tla/mods/ModServe.tla`
        // RemovedVersionsGo, `tests/tla/mcp_host/HostSwap.tla` Destroyed).
        r.pin_tracker.releaseAll(r.gpa, r.retired.load(.acquire));
    }

    /// Rebuilds the status snapshot from the engine.
    fn publish(r: *Runtime) Allocator.Error!void {
        var next_arena: std.heap.ArenaAllocator = .init(r.gpa);
        errdefer next_arena.deinit();
        const a = next_arena.allocator();
        const out = try a.alloc(Status, r.resolved.servers.len);
        for (r.resolved.servers, out, 0..) |s, *o, i| {
            o.* = .{ .name = s.name, .source = s.source, .mod_name = s.mod_name, .transport = s.transport, .state = .idle, .missing = s.missing };
            if (s.held) |h| {
                o.state = switch (h) {
                    .disabled => .disabled,
                    .waiting_for_approval => .waiting_for_approval,
                    .rejected => .rejected,
                    .unsupported => .unsupported,
                    .missing_env => .missing_env,
                    .invalid_env => .invalid_env,
                };
                continue;
            }
            const st = r.statusOf(i) orelse continue;
            o.state = switch (st.phase) {
                .idle => .idle,
                .connecting => .connecting,
                .ready => .ready,
                .backoff => .retrying,
                .failed => .failed,
            };
            o.version = if (st.version) |v| try a.dupe(u8, v) else null;
            o.tools = st.tools;
            // The engine keeps its last failure; it explains a server that is
            // down, not one that is back or stopped to wait for a sign-in.
            o.last_error = if (explainsFailure(st.phase)) try r.failureText(a, i) else null;
            // A shared server runs in the owner, which keeps no sign-in state
            // for this session: a login there belongs to no session.
            const on_owner = if (r.shared) |*sh| sh.has(s.name) else false;
            if (!on_owner) {
                o.needs_login = r.flags[i].needs_login;
                o.signed_in = r.flags[i].signed_in;
                o.signing_in = r.loginFor(i) != null;
                if (try r.unreadText(a, i)) |why| {
                    o.state = .failed;
                    o.needs_login = false;
                    o.last_error = why;
                }
                if (o.needs_login) {
                    o.reason = try login_words.copy(a, r.flags[i].login.view());
                    // A refused login is what `last_error` says, for every surface that shows it.
                    if (try login_words.errorText(a, s.name, o.reason)) |text| o.last_error = text;
                }
            }
            // The engine lends the words until its next refusal.
            if (o.state == .ready and !o.needs_login) {
                o.tools_error = if (st.list_refusal) |words| try a.dupe(u8, words) else null;
                o.tools_unavailable = if (o.tools_error != null) st.list_unavailable else 0;
            }
            if (o.state == .ready) {
                o.tools_pending = st.tools_pending;
                o.dropped = st.dropped;
                // The tools it counts are the ones it lists and the model gets: the host's reading keeps them.
                if (r.hostReading(i, s.name)) |read| {
                    o.dropped.merge(read.dropped);
                    o.tools = read.kept;
                }
            }
            if (r.instructionsOf(s.name)) |t| o.instructions = try a.dupe(u8, t);
        }
        r.mutex.lockUncancelable(r.io);
        defer r.mutex.unlock(r.io);
        r.snapshot_arena.deinit();
        r.snapshot_arena = next_arena;
        r.snapshot = out;
    }

    fn waitMs(r: *const Runtime) u32 {
        var wait: i64 = idle_wait_ms;
        const now = r.nowMs();
        for (r.logins.items) |l| wait = @min(wait, @max(0, l.deadline_ms - now));
        for (r.logouts.items) |l| wait = @min(wait, @max(0, l.deadline_ms - now));
        for (r.refreshes.items) |f| if (!f.sent) {
            wait = @min(wait, refresh_retry_ms);
        };
        if (r.waitsForRetired() or r.holding) wait = @min(wait, retiring_wait_ms);
        return @intCast(wait);
    }

    fn nowMs(r: *const Runtime) i64 {
        return std.Io.Clock.awake.now(r.io).toMilliseconds();
    }

    /// Hands `result` to the waiting caller, or frees a request the owner posted.
    fn finish(r: *Runtime, req: *Request, result: Request.Outcome) void {
        if (req.owned) {
            if (req.owned_url) |url| r.gpa.free(url);
            switch (req.kind) {
                .answer => |*a| {
                    a.pending.deinit(r.gpa);
                    if (a.json) |json| r.gpa.free(json);
                },
                else => {},
            }
            return r.gpa.destroy(req);
        }
        // A question the caller hadn't taken goes with the call.
        r.mutex.lockUncancelable(r.io);
        var question = req.question;
        req.question = null;
        r.mutex.unlock(r.io);
        if (question) |*p| p.deinit(r.gpa);
        req.result = result;
        r.finished.append(r.gpa, req) catch req.done.set(r.io);
    }

    /// Leaves `pending` for the call's thread to ask; false when one waits.
    fn offer(r: *Runtime, req: *Request, pending: Pending) bool {
        r.mutex.lockUncancelable(r.io);
        defer r.mutex.unlock(r.io);
        if (req.question != null) return false;
        req.question = pending;
        return true;
    }

    /// A call on server `name` that can ask the user and isn't asking yet.
    fn callAsking(r: *Runtime, name: []const u8) ?*Request {
        r.mutex.lockUncancelable(r.io);
        defer r.mutex.unlock(r.io);
        var it = r.calls.valueIterator();
        while (it.next()) |req| {
            if (req.*.asker == null or req.*.question != null) continue;
            if (std.mem.eql(u8, req.*.kind.call.server, name)) return req.*;
        }
        return null;
    }

    /// Keeps the round's requests for the question UI and the answer, as copies of the slices the engine read.
    fn inputQuestion(r: *Runtime, i: usize, call_handle: engine.Handle, requests: []const mcp.mrtr.Request) Allocator.Error!Pending {
        const kept = try keepRequests(r.gpa, requests);
        errdefer kept.free(r.gpa);
        const json = try r.gpa.alloc(u8, 0);
        return .{ .name = r.resolved.servers[i].name, .server = r.ids[i], .json = json, .version = r.versionCopy(i), .reply = .{ .input = .{ .call = call_handle, .requests = kept.requests, .bytes = kept.bytes } } };
    }

    fn versionCopy(r: *Runtime, i: usize) ?[]u8 {
        const version = (r.statusOf(i) orelse return null).version orelse return null;
        return r.gpa.dupe(u8, version) catch null;
    }

    fn notify(r: *Runtime, notice: Notice) void {
        if (r.options.notify) |n| n.notice(n.context, notice);
    }

    /// A sign-in's end: kept for `/trace` first (`sign_in_events`), so what the shell then
    /// says is already in the report.
    fn signInEnded(r: *Runtime, notice: Notice, reason: sign_in_events.Reason) void {
        if (signInEvent(notice)) |event| sign_in_events.record(event.server, event.kind, reason);
        r.notify(notice);
    }

    fn serverIndex(r: *const Runtime, name: []const u8) ?usize {
        for (r.resolved.servers, 0..) |s, i| if (std.mem.eql(u8, s.name, name)) return i;
        return null;
    }

    /// A server the engine runs, by name.
    fn engineServer(r: *const Runtime, name: []const u8) ?usize {
        const i = r.serverIndex(name) orelse return null;
        return if (r.resolved.servers[i].held == null) i else null;
    }

    // ---- which side runs a server ----
    //
    // A shared server runs in the owner (`shared_servers.zig`), not in this
    // runtime's engine, so every engine call it can reach goes through one of
    // these and is sent there instead.

    fn needToolsOf(r: *Runtime, name: []const u8) (engine.Error || shared_servers.Error)!void {
        if (r.shared) |*s| if (s.has(name)) {
            s.needTools(name) catch |err| {
                if (err != error.SharingUnavailable) return err;
                try r.runHere(name);
                return r.engine.needTools(name);
            };
            return;
        };
        return r.engine.needTools(name);
    }

    /// What the host's reading makes of server `name`'s list now, read again only when the list changed: the tools it
    /// keeps and the ones it leaves out. Null when the list can't be read now, or the count ran out of memory, which
    /// the next snapshot tries again.
    fn hostReading(r: *Runtime, i: usize, name: []const u8) ?dropped_tools.Reading {
        const list = r.toolListOf(name) catch return null;
        const key = list.fingerprint();
        const flags = &r.flags[i];
        if (flags.dropped_key == key) return flags.read_here;
        flags.read_here = dropped_tools.reading(r.gpa, list) catch |err| {
            debug_trace.logf("mcp", "MCP left-out tools not counted server={s} err={s}", .{ name, @errorName(err) });
            flags.dropped_key = null;
            return null;
        };
        flags.dropped_key = key;
        return flags.read_here;
    }

    fn toolListOf(r: *Runtime, name: []const u8) engine.Error!*const mcp.tools.List {
        if (r.shared) |*s| if (s.has(name)) return s.toolList(name);
        return r.engine.toolList(name);
    }

    fn callOnServer(r: *Runtime, name: []const u8, tool: []const u8, arguments: ?[]const u8) (engine.Error || shared_servers.Error)!engine.Handle {
        if (r.shared) |*s| if (s.has(name)) {
            const handle_ = s.call(name, tool, arguments) catch |err| {
                if (err != error.SharingUnavailable) return err;
                try r.runHere(name);
                return r.engine.call(name, tool, arguments);
            };
            return handle_;
        };
        return r.engine.call(name, tool, arguments);
    }

    fn callSentOf(r: *Runtime, handle_: engine.Handle) bool {
        if (r.shared) |*s| if (s.owns(handle_)) return s.callSent(handle_);
        return r.engine.callSent(handle_);
    }

    fn cancelCall(r: *Runtime, handle_: engine.Handle) engine.Error!void {
        if (r.shared) |*s| if (s.owns(handle_)) return s.cancel(handle_);
        return r.engine.cancel(handle_);
    }

    fn respondCall(r: *Runtime, handle_: engine.Handle, values: []const []const u8) (engine.Error || shared_servers.Error)!void {
        if (r.shared) |*s| if (s.owns(handle_)) return s.respond(r.gpa, handle_, values);
        return r.engine.respond(handle_, values);
    }

    fn answerOn(r: *Runtime, name: []const u8, id: mcp.core.elicitation.Id, answer: mcp.elicitation.Answer) engine.Error!void {
        if (r.shared) |*s| if (s.has(name)) return s.answerElicitation(name, id, answer);
        return r.engine.answerElicitation(name, id, answer);
    }

    /// A server's status, from whichever side runs it; null when this runtime
    /// runs neither (a server held back before it starts).
    fn statusOf(r: *Runtime, i: usize) ?engine.Status {
        const name = r.resolved.servers[i].name;
        if (r.shared) |*s| if (s.has(name)) return s.status(name);
        const k = std.mem.findScalar(usize, r.resolved.engine_server, i) orelse return null;
        return r.engine.status(k);
    }

    fn stderrTailOf(r: *Runtime, i: usize, out: *[mcp.stdio.tail_max]u8) ?[]const u8 {
        const name = r.resolved.servers[i].name;
        if (r.shared) |*s| if (s.has(name)) return s.stderrTail(name, out);
        const k = std.mem.findScalar(usize, r.resolved.engine_server, i) orelse return null;
        return r.engine.stderrTail(k, out);
    }

    fn instructionsOf(r: *Runtime, name: []const u8) ?[]const u8 {
        if (r.shared) |*s| if (s.has(name)) return s.instructions(name);
        return r.engine.instructions(name);
    }

    fn reconnectOf(r: *Runtime, name: []const u8) (engine.Error || shared_servers.Error)!void {
        if (r.shared) |*s| if (s.has(name)) return s.reconnect(name);
        return r.engine.reconnect(name);
    }

    /// The owner cannot run server `name` after all: it moves into this
    /// session's engine with the config it registered, and stays there until
    /// the next reload. The request that met the failure then runs here, so
    /// its caller never sees the owner's.
    fn runHere(r: *Runtime, name: []const u8) !void {
        const s = if (r.shared) |*sh| sh else return error.SharingUnavailable;
        const config_ = s.configOf(name) orelse return error.SharingUnavailable;
        const i = r.serverIndex(name) orelse return error.SharingUnavailable;
        var configs: std.ArrayList(mcp.engine.Config) = .empty;
        defer configs.deinit(r.gpa);
        try configs.appendSlice(r.gpa, r.resolved.engine);
        try configs.append(r.gpa, config_);
        var server_indexes: std.ArrayList(usize) = .empty;
        defer server_indexes.deinit(r.gpa);
        try server_indexes.appendSlice(r.gpa, r.resolved.engine_server);
        try server_indexes.append(r.gpa, i);
        // The engine copies what it keeps, so a reload that fails changes
        // nothing here and the slot stays for the next try.
        try r.engine.reload(configs.items);
        _ = s.remove(name);
        const arena = r.arena.allocator();
        const engine_configs = try arena.dupe(mcp.engine.Config, configs.items);
        const engine_servers = try arena.dupe(usize, server_indexes.items);
        r.mutex.lockUncancelable(r.io);
        r.resolved.engine = engine_configs;
        r.resolved.engine_server = engine_servers;
        r.mutex.unlock(r.io);
        debug_trace.logf("mcp", "MCP server runs in this session server={s} reason=owner unavailable", .{name});
    }

    /// Ends the waits for server `i`'s tools: with the reason it failed, or
    /// because it needs a login.
    fn endToolWaiters(r: *Runtime, i: usize, how: enum { failed, needs_login }) void {
        var k: usize = 0;
        while (k < r.tool_waiters.items.len) {
            const w = r.tool_waiters.items[k];
            if (w.server != i) {
                k += 1;
                continue;
            }
            _ = r.tool_waiters.swapRemove(k);
            if (how == .needs_login) {
                r.finish(w.request, .{ .tools = .needs_login });
                continue;
            }
            const why = r.lastError(w.request.alloc, i);
            r.finish(w.request, if (why) |text| .{ .tools = .{ .failed = text } } else |err| .{ .failed = err });
        }
    }

    fn enginePhase(r: *Runtime, i: usize) ?engine.Phase {
        return if (r.statusOf(i)) |st| st.phase else null;
    }

    fn lastError(r: *Runtime, alloc: Allocator, i: usize) Allocator.Error![]u8 {
        if (try r.unreadText(alloc, i)) |why| return why;
        if (r.statusOf(i)) |st| switch (saysWhy(st.phase, st.last_error != null, st.list_refusal != null)) {
            .failure => if (try r.failureText(alloc, i)) |why| return why,
            .refusal => if (try r.refusalText(alloc, i)) |why| return why,
            .none => {},
        };
        return try alloc.dupe(u8, "the server is unavailable");
    }

    /// Why tx refused server `i`'s last tool list, in `alloc`: the words `Status.tools_error` has, so a screen, a
    /// status and what the model is told all give one reason. Null when it refused none.
    fn refusalText(r: *Runtime, alloc: Allocator, i: usize) Allocator.Error!?[]u8 {
        const st = r.statusOf(i) orelse return null;
        // The engine lends the words until its next refusal.
        return if (st.list_refusal) |words| try alloc.dupe(u8, words) else null;
    }

    /// Why server `i` has no login, in `alloc`, when that's because the
    /// store of saved logins couldn't be read; null otherwise. Such a server
    /// isn't asked to sign in: it's down until the store reads.
    fn unreadText(r: *const Runtime, alloc: Allocator, i: usize) Allocator.Error!?[]u8 {
        const err = r.store_unread orelse return null;
        if (!r.flags[i].needs_login) return null;
        const store = switch (r.options.credentials) {
            .store => |s| s,
            .detect => return null,
        };
        var buffer: [256]u8 = undefined;
        return try alloc.dupe(u8, store.readFailure(&buffer, err));
    }

    /// Why server `i` is down, in `alloc`, with what its process said when
    /// it ran over stdio: how it ended, the stdout line it wrote instead of
    /// MCP, and its last stderr lines. Null with no failure.
    fn failureText(r: *Runtime, alloc: Allocator, i: usize) Allocator.Error!?[]u8 {
        const st = r.statusOf(i) orelse return null;
        const why = st.last_error orelse return null;
        var tail_buf: [mcp.stdio.tail_max]u8 = undefined;
        const tail = r.stderrTailOf(i, &tail_buf);
        var out: std.Io.Writer.Allocating = .init(alloc);
        errdefer out.deinit();
        writeFailure(&out.writer, why, st.exit, st.stray_line, tail) catch return error.OutOfMemory;
        return try out.toOwnedSlice();
    }

    /// Why a held-back server has no tools, in `alloc`; null when the engine runs it.
    fn heldReason(r: *const Runtime, alloc: Allocator, i: usize) ?Allocator.Error![]u8 {
        const s = r.resolved.servers[i];
        const held = s.held orelse return null;
        return switch (held) {
            .disabled => alloc.dupe(u8, "the server is disabled"),
            .waiting_for_approval => alloc.dupe(u8, "the project server is waiting for approval"),
            .rejected => alloc.dupe(u8, "the project server was rejected"),
            .unsupported => alloc.dupe(u8, if (s.transport == .sse)
                "HTTP+SSE servers are not supported"
            else
                "servers of \"type\": \"acp\" are not supported: ACP v1 defines stdio, HTTP, and SSE"),
            .missing_env => fmt_rt.allocPrint(alloc, "{s} is not set", .{s.missing orelse "a variable"}),
            .invalid_env => fmt_rt.allocPrint(alloc, "{s} holds a line break or another character a header can't carry", .{s.missing orelse "a variable"}),
        };
    }

    /// The tools of server `name`'s list that the host keeps (`dropped_tools.read`), each copied into `alloc`. One it
    /// leaves out is traced here and is in no list.
    fn copyTools(r: *Runtime, alloc: Allocator, name: []const u8) Allocator.Error![]Tool {
        const list = r.toolListOf(name) catch return &.{};
        var out: std.ArrayList(Tool) = .empty;
        var scratch: std.heap.ArenaAllocator = .init(r.gpa);
        defer scratch.deinit();
        for (0..list.len()) |k| {
            const tool = list.get(k);
            _ = scratch.reset(.retain_capacity);
            switch (try dropped_tools.read(scratch.allocator(), tool.raw)) {
                .tool => {},
                .left_out => |left_out| {
                    debug_trace.logf("mcp", "MCP tool left out server={s} tool={s} err={s}", .{ name, tool.name, @errorName(left_out.err) });
                    continue;
                },
            }
            try out.append(alloc, .{ .name = try alloc.dupe(u8, tool.name), .raw = try alloc.dupe(u8, tool.raw) });
        }
        return out.items;
    }

    /// A login saved since by another tx, taken in place of asking for one;
    /// true when server `i` took it. One already had or tried is skipped,
    /// and so is a server signing in here.
    fn pickUpLogin(r: *Runtime, i: usize) !bool {
        const s = r.resolved.servers[i];
        // Only HTTP servers sign in, and a shared server is stdio: the
        // transport decides first, so this is never an assert.
        if (s.transport != .http or s.held != null or r.loginFor(i) != null) return false;
        if (!try r.takeSaved(i)) return false;
        // A new login was just refused: the saved login back in use is the one from before it.
        // That is no sign-in, and "Signed in to NAME." after "Couldn't sign in to NAME" would be
        // false. A login another tx saved within `refusal_pickup_ms` of it is taken the same way,
        // without the notice; one saved later is a new login, and is announced.
        const after_refusal = refusalRecent(r.flags[i].refused_new_ms, r.nowMs());
        r.flags[i].needs_login = false;
        r.flags[i].login.clear();
        r.flags[i].signed_in = true;
        r.flags[i].refused_new_ms = null;
        if (after_refusal) {
            debug_trace.logf("mcp", "MCP saved login taken again after a refused new login server={s}", .{s.name});
            return true;
        }
        debug_trace.logf("mcp", "MCP login saved by another tx taken server={s}", .{s.name});
        r.signInEnded(.{ .signed_in = s.name }, .none);
        return true;
    }

    /// Server `i`'s refresh is due. One left over, whose end was
    /// dropped, goes first: a server refreshes once at a time.
    fn refreshDue(r: *Runtime, i: usize) !void {
        r.endRefresh(i);
        try r.refreshes.append(r.gpa, .{ .server = i, .started_ms = r.nowMs() });
        try r.tryRefresh(&r.refreshes.items[r.refreshes.items.len - 1]);
    }

    /// Under the login's refresh lock, one tx refreshes it at a time: this one
    /// takes the login another tx saved meanwhile, or refreshes its own. It
    /// waits for as long as the tx holding the lock is still refreshing;
    /// behind one that stopped (ctrl+z), or without the lock at all, it
    /// refreshes anyway.
    fn tryRefresh(r: *Runtime, f: *Refresh) !void {
        const s = r.resolved.servers[f.server];
        const store = r.ensureCredentialStore();
        if (store.tryRefreshLock(s.credentialKey())) |maybe| {
            if (maybe) |lock| {
                f.lock = lock;
            } else if (!store.refreshHolderStopped(s.credentialKey(), f.started_ms, refresh_answer_ms)) {
                return;
            } else debug_trace.logf("mcp", "MCP refresh went ahead server={s} reason=another tx stopped refreshing started={d} at={d}", .{ s.name, f.started_ms, r.nowMs() });
        } else |err| debug_trace.logf("mcp", "MCP refresh went ahead server={s} reason=no refresh lock err={s}", .{ s.name, @errorName(err) });
        f.sent = true;
        const saved = store.lookup(r.gpa, s.credentialKey()) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            // Whether it's still saved can't be told, so it's refreshed as before.
            else => {
                debug_trace.logf("mcp", "MCP saved login not read server={s} err={s}", .{ s.name, @errorName(err) });
                return r.sendRefresh(f);
            },
        };
        if (saved) |c| {
            defer secret.zeroAndFree(r.gpa, c);
            if (try r.take(f.server, c)) debug_trace.logf("mcp", "MCP refresh replaced server={s} reason=another tx refreshed", .{s.name});
        } else if (r.flags[f.server].tried != null) {
            // This tx's login was saved and is gone: another tx logged out of
            // it, or removed the server. Refreshing would save it back and
            // undo that, so this tx signs out too
            // (`tests/tla/mcp_host/SharedLogins.tla` LogoutStays).
            debug_trace.logf("mcp", "MCP login ended server={s} reason=signed out in another tx", .{s.name});
            if (f.lock) |*l| l.release();
            f.lock = null;
            try r.engine.signOut(s.name);
            r.flags[f.server] = .{};
            return;
        }
        // Nothing goes out once a saved login replaced the refresh.
        try r.sendRefresh(f);
    }

    /// Sends `f`'s refresh, stamping its refresh lock first: the answer comes
    /// within `refresh_answer_ms` of the stamp.
    fn sendRefresh(r: *Runtime, f: *Refresh) !void {
        if (f.lock) |*l| l.restamp();
        try r.engine.refresh(r.resolved.servers[f.server].name);
    }

    /// Keeps the sign-out of the login server `i` holds now, which its next
    /// `signOut` revokes. Returns it, owned, or null when nothing was kept.
    fn keepHeldSignOut(r: *Runtime, i: usize) !?KeptSignOut {
        const s = r.resolved.servers[i];
        var out: std.Io.Writer.Allocating = .init(r.gpa);
        defer {
            std.crypto.secureZero(u8, out.writer.buffer);
            out.deinit();
        }
        if (!try r.engine.writeSignOutCredential(s.name, &out.writer)) return null;
        return r.keepSignOut(out.written(), s.url.?);
    }

    /// Keeps the sign-out of `saved`, a login of the server at `url`, before
    /// its revocation is sent. Returns it, owned, or null when it revokes
    /// nothing or wasn't kept; the debug trace says why.
    fn keepSignOut(r: *Runtime, saved: []const u8, url: []const u8) ?KeptSignOut {
        var arena: std.heap.ArenaAllocator = .init(r.gpa);
        defer arena.deinit();
        const found = kept_sign_outs.tokensOf(arena.allocator(), saved, url) catch |err| {
            debug_trace.logf("mcp", "MCP sign-out not kept err={s}", .{@errorName(err)});
            return null;
        };
        const tokens = found orelse {
            debug_trace.logf("mcp", "MCP sign-out not kept reason=its login has no revocation endpoint tx may use", .{});
            return null;
        };
        const lease = kept_sign_outs.keep(r.gpa, r.ensureCredentialStore(), tokens) orelse return null;
        const token = r.gpa.dupe(u8, tokens.refresh_token) catch {
            // It stays kept, and a later retry revokes it.
            debug_trace.logf("mcp", "MCP kept sign-out not tracked reason=out of memory", .{});
            return null;
        };
        return .{ .token = token, .lease = lease };
    }

    /// Whether `saved` is the login server `i` last saved or took.
    fn holds(r: *const Runtime, i: usize, saved: []const u8) bool {
        const tried = r.flags[i].tried orelse return false;
        return std.mem.eql(u8, &tried, &credentials.digest(saved));
    }

    fn retryRefreshes(r: *Runtime) void {
        for (r.refreshes.items) |*f| if (!f.sent) r.tryRefresh(f) catch |err| {
            debug_trace.logf("mcp", "MCP refresh not started server={s} err={s}", .{ r.resolved.servers[f.server].name, @errorName(err) });
        };
    }

    /// Server `i`'s refresh ended, or a sign-in or sign-out replaced it.
    fn endRefresh(r: *Runtime, i: usize) void {
        for (r.refreshes.items, 0..) |*f, k| if (f.server == i) {
            if (f.lock) |*l| l.release();
            _ = r.refreshes.swapRemove(k);
            return;
        };
    }

    /// The login another tx saved under server `i`'s key, given to it; false
    /// when there is none, it's one `i` had or tried already, or the server
    /// can't use it.
    fn takeSaved(r: *Runtime, i: usize) !bool {
        const s = r.resolved.servers[i];
        const saved = r.ensureCredentialStore().lookup(r.gpa, s.credentialKey()) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                debug_trace.logf("mcp", "MCP saved login not read server={s} err={s}", .{ s.name, @errorName(err) });
                if (r.store_unread != null) r.store_unread = err;
                return false;
            },
        };
        r.store_unread = null;
        const c = saved orelse return false;
        defer secret.zeroAndFree(r.gpa, c);
        return r.take(i, c);
    }

    /// `saved` given to server `i`, as `takeSaved` does.
    fn take(r: *Runtime, i: usize, saved: []const u8) !bool {
        const s = r.resolved.servers[i];
        if (r.holds(i, saved)) return false;
        r.flags[i].tried = credentials.digest(saved);
        // One the server can't use isn't a login: the server still needs one.
        if (!try r.engine.useCredential(s.name, saved)) {
            debug_trace.logf("mcp", "MCP saved login not usable, ignored server={s}", .{s.name});
            return false;
        }
        return true;
    }

    fn hasHttpServer(r: *const Runtime) bool {
        for (r.resolved.engine_server) |i| {
            if (r.resolved.servers[i].url != null) return true;
        }
        return false;
    }

    fn ensureCredentialStore(r: *Runtime) credentials.Store {
        switch (r.options.credentials) {
            .store => |s| return s,
            .detect => |home| {
                const store = credentials.Store.detect(r.gpa, home);
                r.options.credentials = .{ .store = store };
                return store;
            },
        }
    }

    /// Before any request: picks the store when `start` left that to the
    /// owner, reads it once, and gives each HTTP server the login saved
    /// under its key, so no server starts without it. Stdio-only configs
    /// skip detection and snapshotting completely until an HTTP server is
    /// added via reload (`ensureCredentialStore`). A store that can't be
    /// read leaves every server signed out, and `store_unread` says why.
    fn restoreCredentials(r: *Runtime) void {
        defer r.credentials_restored.set(r.io);
        if (!r.hasHttpServer()) return;
        const store = r.ensureCredentialStore();
        var saved = store.snapshot(r.gpa) catch |err| {
            debug_trace.logf("mcp", "MCP credentials not loaded err={s}", .{@errorName(err)});
            r.store_unread = err;
            return;
        };
        defer saved.deinit(r.gpa);
        for (r.resolved.engine_server) |i| {
            const s = r.resolved.servers[i];
            if (s.url == null) continue;
            const credential = saved.get(s.credentialKey()) orelse continue;
            r.engine.restoreCredential(s.name, credential) catch |err| {
                debug_trace.logf("mcp", "MCP credential not loaded server={s} err={s}", .{ s.name, @errorName(err) });
                continue;
            };
            r.flags[i].signed_in = true;
            // The login this process starts with, so a refusal removes only
            // its own and a login another tx saves since is taken.
            r.flags[i].tried = credentials.digest(credential);
        }
        r.publish() catch |err| debug_trace.logf("mcp", "MCP status not published err={s}", .{@errorName(err)});
    }

    /// Permission is tx's tool admission, before the call reaches the
    /// runtime, and only the runtime calls the engine.
    fn allow(_: *anyopaque, _: []const u8, _: []const u8, _: ?[]const u8) bool {
        return true;
    }

    fn log(_: *anyopaque, server: []const u8, line: []const u8) void {
        debug_trace.logf("mcp", "MCP server stderr server={s} line={s}", .{ server, line[0..@min(line.len, 512)] });
    }

    fn onSlotDestroyed(context: *anyopaque, host_tag: u64) void {
        const r: *Runtime = @ptrCast(@alignCast(context));
        r.pin_tracker.onSlotDestroyed(r.gpa, host_tag);
    }
};

/// Wakes the runtime's owner thread when the owner client has a frame.
fn wakeEngine(context: *anyopaque) void {
    const r: *Runtime = @ptrCast(@alignCast(context));
    r.engine.wake();
}

/// The trace's reason for a request that the owner never took: out of memory, the runtime stopping,
/// or any other error's name.
fn dropReason(err: anyerror) []const u8 {
    return switch (err) {
        error.OutOfMemory => "out of memory",
        error.Stopped => "stopped",
        else => @errorName(err),
    };
}

/// The client capabilities that declare `questions`.
fn declaredCapabilities(questions: elicitation.Capabilities) []const u8 {
    if (questions.form and questions.url) return "{\"elicitation\":{\"form\":{},\"url\":{}}}";
    if (questions.form) return "{\"elicitation\":{\"form\":{}}}";
    if (questions.url) return "{\"elicitation\":{\"url\":{}}}";
    return "{}";
}

/// The event a notice leaves for `/trace`. The address a login opens at is no end.
fn signInEvent(notice: Notice) ?struct { server: []const u8, kind: sign_in_events.Kind } {
    return switch (notice) {
        .authorize => null,
        .signed_in => |server| .{ .server = server, .kind = .signed_in },
        .signed_in_unchecked => |server| .{ .server = server, .kind = .signed_in_unchecked },
        .sign_in_failed => |failed| .{ .server = failed.server, .kind = .sign_in_failed },
        .needs_login => |server| .{ .server = server, .kind = .needs_login },
        .not_saved => |saved| .{ .server = saved.server, .kind = .not_saved },
    };
}

/// Why a sign-in failed, in words, with the authorization server's own when
/// it gave some.
fn signInFailure(buffer: []u8, why: mcp.auth.client.Failure, message: ?[]const u8) []const u8 {
    const what = switch (why) {
        .discovery => "tx couldn't find how to sign in to it",
        .registration => "it didn't register tx as a client; set oauth.client_id for it in mcp.json",
        .response => "the sign-in page returned an error",
        .mismatch => "the answer that came back wasn't for this sign-in",
        .redemption => "it didn't accept the sign-in",
        .cancelled => "the sign-in was cancelled",
        .refused => "tx has tried to sign in to it too many times; restart tx to try again",
        .insecure_endpoint => "its sign-in server uses plain HTTP, not HTTPS",
        .internal_endpoint => "its sign-in server points at an internal address tx won't contact",
        .metadata_not_json => "its sign-in metadata isn't JSON",
    };
    // Every byte the terminal-safe encoding turns into a space, at either end,
    // and dots at the end, cut again after the 300-byte cut, so the words
    // never start with "( " or end in " )".
    const ends = "." ++ std.ascii.whitespace;
    var said = std.mem.trimEnd(u8, std.mem.trimStart(u8, message orelse return what, &std.ascii.whitespace), ends);
    // At most 300 bytes of it, never inside a character.
    if (said.len > 300) {
        var end: usize = 300;
        while (end > 0 and said[end] & 0xC0 == 0x80) end -= 1;
        said = std.mem.trimEnd(u8, said[0..end], ends);
    }
    if (said.len == 0) return what;
    return fmt_rt.bufPrint(buffer, "{s} ({s})", .{ what, said }) catch what;
}

/// Counts what the host tells the shell about sign-ins.
const SignInNotices = struct {
    failed: usize = 0,

    fn notice(context: *anyopaque, n: Notice) void {
        const counts: *SignInNotices = @ptrCast(@alignCast(context));
        if (n == .sign_in_failed) counts.failed += 1;
    }
};

/// Whether the engine's last failure explains a server in `phase`: it is down (retrying or failed), not back and not
/// stopped to wait for a sign-in. The engine keeps the failure after the server is ready again, so the status and
/// what the model is told both ask this before they say it.
fn explainsFailure(phase: engine.Phase) bool {
    return switch (phase) {
        .backoff, .failed => true,
        .idle, .connecting, .ready => false,
    };
}

/// What says why a server has no tools: its failure while it is down, else the refusal of its list, else nothing.
const WhySaid = enum { failure, refusal, none };

fn saysWhy(phase: engine.Phase, has_failure: bool, has_refusal: bool) WhySaid {
    if (has_failure and explainsFailure(phase)) return .failure;
    return if (has_refusal) .refusal else .none;
}

fn writeFailure(w: *std.Io.Writer, why: []const u8, exit: ?mcp.stdio.Exit, stray: ?[]const u8, tail: ?[]const u8) std.Io.Writer.Error!void {
    try w.writeAll(describeFailure(why));
    // "its process exited" says how; another failure adds it.
    const own = std.mem.eql(u8, why, "process");
    if (exit) |e| switch (e) {
        .code => |c| try w.print("{s} with code {d}", .{ if (own) "" else "; its process exited", c }),
        .signal => |n| try w.print("{s} on signal {d}", .{ if (own) "" else "; its process exited", n }),
    };
    if (stray) |line| try w.print("; it wrote \"{s}\" instead of MCP", .{line});
    if (tail) |t| try w.print("; its last stderr lines: \"{s}\"", .{t});
}

/// Whether a new login that was refused at `refused_ms` was refused a moment ago, so that the saved
/// login taken back now is the one from before it (`refusal_pickup_ms`). Never, for no refusal.
fn refusalRecent(refused_ms: ?i64, now_ms: i64) bool {
    const at = refused_ms orelse return false;
    return now_ms - at <= refusal_pickup_ms;
}

/// The engine names why a server is down; tx says it in words. Anything else,
/// such as an HTTP failure's own text, is shown as it is.
fn describeFailure(why: []const u8) []const u8 {
    const known = [_]struct { []const u8, []const u8 }{
        .{ "no_shared_version", "it supports no MCP version tx speaks" },
        .{ "rejected", "it refused tx's MCP version" },
        .{ "went_quiet", "it stopped answering while starting" },
        .{ "unsupported_version", "it answered with an MCP version tx doesn't support (tx speaks 2025-03-26 and newer)" },
        .{ "initialize_failed", "it refused or never answered tx's initialize request" },
        .{ "session", "its session ended" },
        .{ "initialized_timed_out", "it never answered tx's initialized notification" },
        .{ "needs_auth", "it needs a login" },
        .{ "auth_unavailable", "its login couldn't be renewed: the sign-in server didn't answer; tx tries again" },
        .{ "process", "its process exited" },
        .{ "FileNotFound", "its command was not found" },
        .{ "AccessDenied", "its command could not be run (permission denied)" },
        .{ "SslCertFileUnusable", tls_roots.unusable_file_text },
        .{ "CertificateBundleLoadFailure", tls_roots.load_failed_text },
    };
    for (known) |entry| if (std.mem.eql(u8, entry[0], why)) return entry[1];
    return why;
}

/// The answers to a call's input requests, in the order of `requests`.
fn inputValuesOf(a: Allocator, json: []const u8, requests: []const core_mrtr.RawRequest) ?[]const []const u8 {
    const keys = a.alloc([]const u8, requests.len) catch return null;
    for (requests, keys) |request, *key| key.* = request.key;
    return inputValues(a, json, keys);
}

/// The answers to a call's input requests, in the order of `keys` (JSON string tokens as the server wrote them), as
/// the slices of `json` that hold them: each is given back as it was written, and the engine writes it under its own
/// key. A key matches whichever way its name is spelled. Null when one is missing or the answers aren't an object.
fn inputValues(a: Allocator, json: []const u8, keys: []const []const u8) ?[]const []const u8 {
    const values = a.alloc([]const u8, keys.len) catch return null;
    const found = a.alloc(bool, keys.len) catch return null;
    @memset(found, false);
    var fields: mcp.wire.Fields = undefined;
    fields.init(json) catch return null;
    while (fields.next() catch return null) |field| {
        for (keys, values, found) |token, *value, *seen| {
            if (seen.* or !mcp.wire.sameString(token, field.key)) continue;
            value.* = field.value;
            seen.* = true;
            break;
        }
    }
    for (found) |seen| if (!seen) return null;
    return values;
}

/// A round's requests copied out of the call's memory, which the engine frees with the call: the engine's bytes, kept
/// as they are. The slices of `requests` point into `bytes`.
const KeptRequests = struct {
    requests: []core_mrtr.RawRequest,
    bytes: []u8,

    fn free(kept: KeptRequests, gpa: Allocator) void {
        gpa.free(kept.requests);
        gpa.free(kept.bytes);
    }
};

fn keepRequests(gpa: Allocator, requests: []const mcp.mrtr.Request) Allocator.Error!KeptRequests {
    var total: usize = 0;
    for (requests) |request| {
        const params: []const u8 = request.params orelse "";
        total += request.key.len + request.raw.len + params.len;
    }
    const bytes = try gpa.alloc(u8, total);
    errdefer gpa.free(bytes);
    const kept = try gpa.alloc(core_mrtr.RawRequest, requests.len);
    var at: usize = 0;
    for (requests, kept) |request, *out| {
        out.* = .{
            .key = copyInto(bytes, &at, request.key),
            .kind = switch (request.kind) {
                .elicitation => .elicitation,
                .sampling => .sampling,
                .roots => .roots,
            },
            .raw = copyInto(bytes, &at, request.raw),
            .params = if (request.params) |params| copyInto(bytes, &at, params) else null,
        };
    }
    return .{ .requests = kept, .bytes = bytes };
}

fn copyInto(bytes: []u8, at: *usize, from: []const u8) []const u8 {
    const out = bytes[at.*..][0..from.len];
    @memcpy(out, from);
    at.* += from.len;
    return out;
}

/// A held call that ended with its -32042 answer because tx failed at `step`.
fn logUrlCallEnded(server: []const u8, step: []const u8, err: anyerror) void {
    debug_trace.logf("mcp", "MCP URL call ended server={s} step={s} err={s}", .{ server, step, @errorName(err) });
}

/// The user's choice for a held call's `n` URLs, from tx's `inputResponses`
/// object: accepted only when every URL was.
fn urlChoice(a: Allocator, json: ?[]const u8, n: usize) enum { accepted, declined, cancelled } {
    const answers = std.json.parseFromSliceLeaky(std.json.Value, a, json orelse return .cancelled, .{ .parse_numbers = false }) catch return .cancelled;
    if (answers != .object or answers.object.count() != n) return .cancelled;
    var declined = false;
    for (answers.object.values()) |reply| {
        if (reply != .object) return .cancelled;
        const action = reply.object.get("action") orelse return .cancelled;
        if (action != .string) return .cancelled;
        if (std.mem.eql(u8, action.string, "decline")) {
            declined = true;
        } else if (!std.mem.eql(u8, action.string, "accept")) return .cancelled;
    }
    return if (declined) .declined else .accepted;
}

/// A 2025 elicitation's answer from tx's `inputResponses` object.
fn elicitAnswer(a: Allocator, json: ?[]const u8) ?mcp.elicitation.Answer {
    const answers = std.json.parseFromSliceLeaky(std.json.Value, a, json orelse return null, .{ .parse_numbers = false }) catch return null;
    if (answers != .object) return null;
    const reply = answers.object.get("elicitation") orelse return null;
    if (reply != .object) return null;
    const action_value = reply.object.get("action") orelse return null;
    if (action_value != .string) return null;
    const action = std.meta.stringToEnum(@FieldType(mcp.elicitation.Answer, "action"), action_value.string) orelse return null;
    const content = if (reply.object.get("content")) |c| std.json.Stringify.valueAlloc(a, c, .{}) catch return null else null;
    return .{ .action = action, .content = content };
}

/// The most bytes of a server's error data the model sees. When the data's
/// compact JSON text fits, the model sees that text. Otherwise it sees one JSON
/// string literal: a prefix of the data, then a marker. The literal's quotes
/// and the prefix as it is written, with escapes, take at most `data_cap`
/// bytes, so the whole literal is at most `data_cap` plus the marker, and the
/// marker is at most `data_marker_max` bytes. The cut falls where a character
/// ends, and keeps as much as fits: one more character would not. Nothing later
/// in the path changes these lengths: `sanitizeModelText` leaves text with no NUL
/// byte and valid UTF-8 as it is, and core's JSON round trip leaves both forms as
/// they are, because the host writes the compact text and the escapes with
/// `std.json` itself (a round trip of the raw text would grow `1e-300` from 6
/// bytes to 302). Data the host cannot read safely is left out.
/// (`tests/tla/mcp_host/ErrorData.tla` `Bounded`, `KeepsMost` and `CutOnBoundary`)
const data_cap = 8 * 1024;
/// Data longer than this is cut without being read; its marker names its length.
const data_parse_max = 2 * data_cap;
/// The most bytes of the compact text the host holds at once: the cut needs the first
/// `data_cap` bytes of it, and this leaves the same again for a character that ends past them.
const data_hold_max = 2 * data_cap;
/// Data nested deeper than this is left out: `std.json` keeps the nesting of what it
/// writes in a stack of 256 levels and core writes the data again, so the 2,000
/// levels the engine reads would crash tx.
const data_depth_max = 128;

/// The host's copy of a server's error data, bounded as `data_cap` says and
/// allocated in `alloc`; null when there is none to keep, or the data is left out:
/// it is null, nested past `data_depth_max`, or not text. `scratch` holds the parse
/// of data short enough to read, and is empty again on return. Of the compact text
/// it never holds more than `data_hold_max` bytes: the rest is counted, not kept.
fn boundErrorData(scratch: Allocator, alloc: Allocator, raw: []const u8) Allocator.Error!?[]const u8 {
    if (std.mem.eql(u8, raw, "null")) return null;
    if (raw.len > data_parse_max) return try cutErrorData(alloc, raw, raw.len);
    var arena: std.heap.ArenaAllocator = .init(scratch);
    defer arena.deinit();
    var held: [data_hold_max]u8 = undefined;
    const compact = (try compactText(arena.allocator(), raw, &held)) orelse {
        debug_trace.logf("mcp", "MCP error data left out reason=unreadable bytes={d}", .{raw.len});
        return null;
    };
    if (compact.len <= data_cap) return try alloc.dupe(u8, compact.head);
    return try cutErrorData(alloc, compact.head, compact.len);
}

/// The data written as `std.json` writes it with no spaces: its first bytes, as many as fit
/// `buffer`, and the length of the whole text.
const CompactText = struct { head: []const u8, len: usize };

/// The compact text of `raw`, or null when it is nested past `data_depth_max` or is not JSON.
/// The parse is in `a`. The text is written twice into writers that keep nothing of it
/// beyond `buffer`: once to count its length, once to fill `buffer` until it is full. A compact
/// text can be 47 times as long as the data (`5e-324` is 6 bytes and writes 47), so it is never held whole.
fn compactText(a: Allocator, raw: []const u8, buffer: []u8) Allocator.Error!?CompactText {
    if (json_depth.exceedsDepth(raw, data_depth_max)) return null;
    const value = std.json.parseFromSliceLeaky(std.json.Value, a, raw, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    var counted: std.Io.Writer.Discarding = .init(&.{});
    text_utils.writeJsonCompact(value, &counted.writer) catch return error.OutOfMemory;
    var held: std.Io.Writer = .fixed(buffer);
    text_utils.writeJsonCompact(value, &held) catch |err| switch (err) {
        error.WriteFailed => {}, // `buffer` is full: the rest is only counted
    };
    return .{ .head = held.buffered(), .len = @intCast(counted.fullCount()) };
}

/// The bytes `std.json` writes for one character of a string.
fn escapedCost(char: []const u8) usize {
    if (char.len > 1) return char.len;
    return switch (char[0]) {
        '"', '\\', 0x08, 0x09, 0x0a, 0x0c, 0x0d => 2,
        0x00...0x07, 0x0b, 0x0e...0x1f => 6,
        else => 1,
    };
}

/// A JSON string literal: the longest prefix of `text` that fits `data_cap`
/// with its quotes and escapes and ends where a character ends, then the marker,
/// which names `total` bytes, how long the whole text is. `text` is the whole text,
/// or its first bytes, at least `data_cap` of them, and the whole text is longer than `data_cap`.
fn cutErrorData(alloc: Allocator, text: []const u8, total: usize) Allocator.Error!?[]const u8 {
    const budget = data_cap - 2;
    var end: usize = 0;
    var used: usize = 0;
    while (end < text.len) {
        const width = @min(std.unicode.utf8ByteSequenceLength(text[end]) catch 1, text.len - end);
        const cost = escapedCost(text[end..][0..width]);
        if (used + cost > budget) break;
        used += cost;
        end += width;
    }
    const prefix = text[0..end];
    if (!std.unicode.utf8ValidateSlice(prefix)) {
        debug_trace.logf("mcp", "MCP error data left out reason=not_utf8 bytes={d}", .{text.len});
        return null;
    }
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    out.writer.writeByte('"') catch return error.OutOfMemory;
    std.json.Stringify.encodeJsonStringChars(prefix, .{}, &out.writer) catch return error.OutOfMemory;
    out.writer.print(" ... [data truncated: {d} bytes, cap is {d}]\"", .{ total, data_cap }) catch return error.OutOfMemory;
    return try out.toOwnedSlice();
}

/// Room for one `MCP call lost` line; a longer one is cut.
const lost_call_line_max_bytes: usize = 512;

/// The `MCP call lost` line: names, enum tags, numbers, and a flag, never content.
fn lostCallLine(buf: []u8, server: []const u8, transport: []const u8, why: []const u8, protocol: ?[]const u8, status: u16, restarted: bool) []const u8 {
    var out = std.Io.Writer.fixed(buf);
    // A name too long for `buf` cuts the line; what fits is still written.
    out.print("MCP call lost server={s} transport={s} why={s} protocol={s} status={d} restarted={}", .{ server, transport, why, protocol orelse "none", status, restarted }) catch {};
    return out.buffered();
}

fn copyCall(scratch: Allocator, alloc: Allocator, c: anytype) Allocator.Error!CallResult {
    const answer = c.answer orelse return .{ .ended = .{ .outcome = c.outcome, .maybe_ran = c.maybe_ran, .timed_out = c.timed_out } };
    return switch (answer) {
        .result => |res| .{ .result = .{
            .content = try alloc.dupe(u8, res.content),
            .structured = if (res.structured) |s| try alloc.dupe(u8, s) else null,
            .is_error = res.is_error,
        } },
        .failure => |f| .{
            .failure = .{
                .code = f.code,
                .message = try alloc.dupe(u8, f.message),
                // A -32042 lists URLs for the user to answer, through the questions the engine hands
                // the host while it holds the call (`tests/tla/mcp_host/UrlRetry.tla`): the model
                // gets that answer's words as before. A null data says nothing.
                .data = if (f.code == url_elicitation_required) null else if (f.data) |data| try boundErrorData(scratch, alloc, data) else null,
            },
        },
        // An answer that isn't a result ended the call: say how the engine ended it.
        .input_required, .invalid => .{ .ended = .{
            .outcome = if (c.outcome == .result) .malformed else c.outcome,
            .maybe_ran = true,
            .timed_out = false,
        } },
    };
}

const owner = @import("owner.zig");

/// Counts the bytes an allocator holds at once, to see what a call keeps in its scratch.
const PeakAllocator = struct {
    backing: Allocator,
    live: usize = 0,
    peak: usize = 0,

    fn allocator(self: *PeakAllocator) Allocator {
        return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }

    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, return_address: usize) ?[*]u8 {
        const self: *PeakAllocator = @ptrCast(@alignCast(ctx));
        const out = self.backing.rawAlloc(len, alignment, return_address) orelse return null;
        self.live += len;
        self.peak = @max(self.peak, self.live);
        return out;
    }

    // Never grows or shrinks in place, so the peak does not depend on what the backing allocator can do.
    fn resize(_: *anyopaque, _: []u8, _: std.mem.Alignment, _: usize, _: usize) bool {
        return false;
    }

    fn remap(_: *anyopaque, _: []u8, _: std.mem.Alignment, _: usize, _: usize) ?[*]u8 {
        return null;
    }

    fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, return_address: usize) void {
        const self: *PeakAllocator = @ptrCast(@alignCast(ctx));
        self.live -= memory.len;
        self.backing.rawFree(memory, alignment, return_address);
    }
};

/// Reads the fuzzer's bytes one choice at a time; past the end it reads zeros.
const ErrorDataScript = struct {
    bytes: []const u8,
    at: usize = 0,

    fn next(s: *ErrorDataScript) u8 {
        if (s.at >= s.bytes.len) return 0;
        defer s.at += 1;
        return s.bytes[s.at];
    }
};
