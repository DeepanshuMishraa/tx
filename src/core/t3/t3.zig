//! Native client for the T3 Code orchestration server.
const rpc = @import("rpc.zig");
const session = @import("session.zig");
const catalog = @import("catalog.zig");
pub const connection = @import("connection.zig");
pub const preference = @import("preference.zig");
pub const exit_settle = @import("exit_settle.zig");
pub const turn = @import("turn.zig");

pub const Endpoint = rpc.Endpoint;
pub const Exchange = rpc.Exchange;
pub const Reply = rpc.Reply;
pub const Method = rpc.Method;
pub const Catalog = catalog.Catalog;
pub const Model = catalog.Model;
pub const Fast = catalog.Fast;
pub const reasoningDefault = catalog.reasoningDefault;
pub const Session = session.Session;
pub const DispatchMode = session.DispatchMode;
pub const ModelSelection = session.ModelSelection;
pub const call = session.call;
pub const ApprovalDecision = session.ApprovalDecision;
pub const RuntimeMode = session.RuntimeMode;
pub const InteractionMode = session.InteractionMode;
pub const ImageUpload = session.ImageUpload;
pub const activity = @import("activity.zig");
pub const requests = @import("requests.zig");
pub const thread_group = @import("thread_group.zig");
pub const failure = @import("failure.zig");
pub const usage_limits = @import("usage_limits.zig");

pub const Outgoing = session.Outgoing;
