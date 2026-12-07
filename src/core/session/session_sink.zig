//! A session's sink: every fact a host saves about a session, and every read
//! of what was saved, goes through it, whichever store keeps the session.
//! The calls name facts, not storage steps. A fact that a later step depends
//! on, such as the tools a turn is about to run, returns an `Unstored` mark,
//! and the caller passes it to `store` before that step.
//!
//! Each store is one case of the union, and every call switches over all of
//! them, so a store added here does not compile until it answers every fact.
//! Today the sink has the native session log; the libfx journal and the
//! snapshot store come next, and keep their own formats
//! (`tests/tla/session_manager/system-design.md` D63). `src/acp` reaches the
//! session log only through here (the last test in this file).

const std = @import("std");
const types = @import("../shared/types.zig");
const session_adapter = @import("session_adapter.zig");
const session_codec = @import("session_codec.zig");
const session_child_store = @import("session_child_store.zig");

const Allocator = std.mem.Allocator;
const Session = session_adapter.Session;

/// A fact that a later step depends on, written but perhaps not stored yet.
/// The caller passes it to `store` before that step, and Zig refuses to leave
/// it unused. The session log has written such a fact before its call
/// returns, and a process that dies keeps what it wrote, so its marks are
/// stored already.
pub const Unstored = enum { stored };

/// A kind of fact that a store may keep.
pub const Fact = enum {
    /// The turn: it opens before the model is asked, its pieces and the
    /// record of each send are kept as they finish, and its end is kept.
    turns,
    /// Each reply's usage.
    usage,
    /// A prompt's images, kept once by name.
    prompt_images,
    /// The workspace's state at each step of a turn.
    workspace_captures,
    /// The session's preferences: provider, model, effort, and modes.
    preferences,
    /// The inputs the host accepted, and those it took back.
    inputs,
};

pub const SessionSink = union(enum) {
    /// No store keeps the session: a libfx session before its journal
    /// opens, or one in a host's snapshot store, which `src/acp` still
    /// writes beside the sink.
    none,
    /// The native session log. The sink owns it: `close` closes it.
    v2: *Session,

    /// Whether the store keeps facts of `fact`'s kind. A fact of a kind it
    /// does not keep is not written.
    pub fn keeps(self: SessionSink, fact: Fact) bool {
        return switch (self) {
            .none => false,
            .v2 => switch (fact) {
                .turns, .usage, .prompt_images, .workspace_captures, .preferences, .inputs => true,
            },
        };
    }

    /// The session's id in its store, or null when nothing keeps it.
    pub fn id(self: SessionSink) ?[]const u8 {
        return switch (self) {
            .none => null,
            .v2 => |log| log.id(),
        };
    }

    /// Ends the session's hold on its store.
    pub fn close(self: SessionSink) void {
        switch (self) {
            .none => {},
            .v2 => |log| log.close(),
        }
    }

    /// Waits until the store holds `mark` and every fact before it.
    pub fn store(self: SessionSink, mark: Unstored) !void {
        switch (self) {
            .none, .v2 => switch (mark) {
                .stored => {},
            },
        }
    }

    // -- the turn -----------------------------------------------------------

    /// The pieces of the open turn that finished so far and the calls that
    /// run now, with the record for the send that follows: the calls'
    /// intent is a fact their effects depend on.
    pub fn turnProgress(
        self: SessionSink,
        user: types.UserTurn,
        execution: types.ExecutionMemory,
        saved_execution: ?types.ExecutionMemory,
        running: Session.Running,
        record: types.RecoveryRecordWrite,
    ) !Unstored {
        switch (self) {
            .none => {},
            .v2 => |log| try log.appendProgressWithRecord(user, execution, saved_execution, running, record),
        }
        return .stored;
    }

    /// The recovery record of the send that comes next, or its removal.
    /// Null when the store kept nothing.
    pub fn requestRecord(self: SessionSink, record: types.RecoveryRecordWrite) !?Unstored {
        return switch (self) {
            .none => null,
            .v2 => |log| if (try log.saveRecovery(record)) .stored else null,
        };
    }

    /// Gives the store the host's flag that says the person cancelled the
    /// open turn (`turnCancelling`). `flag` outlives the session.
    pub fn watchCancel(self: SessionSink, flag: *const std.atomic.Value(bool)) void {
        switch (self) {
            .none => {},
            .v2 => |log| log.watchCancel(flag),
        }
    }

    /// Readies a turn's commit: what the store needs from `turn` first.
    pub fn prepareTurn(self: SessionSink, turn: *types.HistoryTurn) !void {
        switch (self) {
            .none => {},
            .v2 => |log| try log.prepareTurn(turn),
        }
    }

    /// The turn ended as `turn` says.
    pub fn commitTurn(self: SessionSink, turn: types.HistoryTurn, language: types.ConversationLanguage) !void {
        switch (self) {
            .none => {},
            .v2 => |log| try log.commitTurn(turn, language),
        }
    }

    /// `commitTurn`, with the workspace captures the turn took.
    pub fn commitTurnWithCaptures(self: SessionSink, turn: types.HistoryTurn, language: types.ConversationLanguage, capture: Session.CaptureTurn) !void {
        switch (self) {
            .none => {},
            .v2 => |log| try log.commitTurnWithCaptures(turn, language, capture),
        }
    }

    /// The history was compacted: it now starts with `summary`.
    pub fn commitCompaction(
        self: SessionSink,
        summary: types.CompactedSummaryHistoryTurn,
        active_prefix: bool,
        retained_from: ?types.ContextHistoryCut,
    ) !void {
        switch (self) {
            .none => {},
            .v2 => |log| try log.commitCompaction(summary, active_prefix, retained_from),
        }
    }

    /// The open turn is dropped, for `reason`: a host left it out.
    pub fn dropOpenTurn(self: SessionSink, reason: []const u8) !void {
        switch (self) {
            .none => {},
            .v2 => |log| try log.dropOpenTurn(reason),
        }
    }

    /// A continued turn failed before it wrote anything of its own.
    pub fn endFailedContinuation(self: SessionSink) void {
        switch (self) {
            .none => {},
            .v2 => |log| log.endFailedContinuation(),
        }
    }

    /// The request a crash or a close left unfinished, to continue, or
    /// null when there is none.
    pub fn interruptedRequest(self: SessionSink) !?Session.InterruptedRequest {
        return switch (self) {
            .none => null,
            .v2 => |log| try log.interruptedRequest(),
        };
    }

    // -- the session's facts ------------------------------------------------

    /// A reply's usage.
    pub fn replyUsage(self: SessionSink, usage: types.Usage) !void {
        switch (self) {
            .none => {},
            .v2 => |log| try log.recordUsage(usage),
        }
    }

    /// The status a model request's recovery shows.
    pub fn routeRecoveryStatus(self: SessionSink, status: types.RouteRecoveryStatus) !void {
        switch (self) {
            .none => {},
            .v2 => |log| try log.saveModelRecovery(status),
        }
    }

    /// A prompt's images, which the store keeps once by name.
    pub fn promptImages(self: SessionSink, alloc: Allocator, images: []types.ImageAttachment) !void {
        switch (self) {
            .none => {},
            .v2 => |log| try log.savePromptImages(alloc, images),
        }
    }

    /// The session's preferences as the store keeps them, owned by `alloc`.
    pub fn currentPreferences(self: SessionSink, alloc: Allocator) !session_codec.DurableSessionPreferences {
        return switch (self) {
            .none => error.SessionPersistenceUnavailable,
            .v2 => |log| try log.currentPreferences(alloc),
        };
    }

    // -- inputs -------------------------------------------------------------

    /// Reads the pending inputs page by page, or null when nothing keeps
    /// them.
    pub fn pendingInputsReader(self: SessionSink) ?session_adapter.PendingInputsReader {
        return switch (self) {
            .none => null,
            .v2 => |log| log.pendingInputsReader(),
        };
    }

    // -- reads --------------------------------------------------------------

    /// Visits the saved history, oldest turn first.
    pub fn visitHistory(self: SessionSink, alloc: Allocator, visitor: anytype) !void {
        switch (self) {
            .none => return error.SessionPersistenceUnavailable,
            .v2 => |log| try log.visitHistory(alloc, visitor),
        }
    }

    /// What the store says of the session, or null when nothing keeps it.
    pub fn info(self: SessionSink, alloc: Allocator) !?Session.Info {
        return switch (self) {
            .none => null,
            .v2 => |log| try log.info(alloc),
        };
    }

    /// The session as a reopen restores it.
    pub fn durableState(self: SessionSink, alloc: Allocator, workspace: []const u8) !session_adapter.Resumed {
        return switch (self) {
            .none => error.SessionPersistenceUnavailable,
            .v2 => |log| try log.durableState(alloc, workspace),
        };
    }

    /// The capability that lets the session's children and artifacts reach
    /// its folder.
    pub fn childCapability(self: SessionSink) !*session_child_store.SessionChildCapability {
        return switch (self) {
            .none => error.SessionPersistenceUnavailable,
            .v2 => |log| try log.childCapability(),
        };
    }

    // -- what other modules keep in the store -------------------------------

};
