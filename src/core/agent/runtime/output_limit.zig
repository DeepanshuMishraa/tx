//! What tx does after a reply that stopped at its output limit.
//!
//! A tool call the provider finished before the cut is whole, so tx runs it;
//! a call cut off mid-arguments never runs, nor does one the provider dropped
//! at the cut, which only the usage shows. A reply cut before any tool call
//! keeps its text, and the model goes on from where it stopped; a reply cut
//! before any text spent its limit thinking, and the model is asked to take a
//! smaller step. Either way tx tells the model in the same turn what was cut,
//! so it can go on without a person. The third cut reply in a row ends the
//! turn as failed. Pure: no I/O, no clock, no allocation
//! (`tests/tla/agent_runtime/OutputLimit.tla`).

/// Notes tx sends after cut replies in a row. The next cut reply ends the turn
/// (`tests/tla/agent_runtime/OutputLimit.tla` EndsAfterThird).
pub const max_notes_in_a_row: usize = 2;

pub const Reply = struct {
    /// Cut replies in a row before this one. A step that ends without a cut
    /// starts the count again.
    earlier_cuts: usize,
    /// Tool calls the provider finished before the cut, with arguments tx can
    /// read.
    complete_calls: usize,
    /// The complete calls pass the identity checks every finished reply's
    /// calls pass before one runs: ids that are set, distinct, and storable.
    complete_calls_admitted: bool,
    /// Tool calls that started and did not finish, or whose arguments were cut.
    cut_calls: usize,
    /// The reply showed text before the cut.
    text: bool,
    /// A tool the provider runs itself, such as a web search, came back in the
    /// reply, so tx cannot tell the model what did and did not run.
    provider_executed: bool,
    /// The step limit lets tx start another step.
    step_left: bool,
};

pub const Action = enum {
    /// Run the complete calls, then tell the model what was cut.
    run_complete_calls,
    /// Run nothing, and ask the model to do the same work in smaller steps.
    ask_smaller_steps,
    /// The reply started no tool call: keep its text, and ask the model to go
    /// on from where it stopped.
    continue_text,
    /// The reply had no text and no tool call, so it spent its limit
    /// thinking: ask the model to take a smaller step.
    act_now,
    /// End the turn as failed: the notes are spent, no step is left, or a
    /// provider tool ran.
    end_turn,
};

pub fn decide(reply: Reply) Action {
    if (reply.provider_executed) return .end_turn;
    if (reply.earlier_cuts >= max_notes_in_a_row) return .end_turn;
    const tool_cut = reply.complete_calls > 0 or reply.cut_calls > 0;
    // The calls run in this step, as a valid tool reply's do, even when no
    // step is left after it. Calls that fail the identity checks never run.
    if (reply.complete_calls > 0 and reply.complete_calls_admitted) return .run_complete_calls;
    if (!reply.step_left) return .end_turn;
    if (tool_cut) return .ask_smaller_steps;
    return if (reply.text) .continue_text else .act_now;
}

/// Output tokens past the streamed text that mark a dropped call, so a few
/// tokens of counting slack never do.
const min_dropped_call_tokens: u64 = 1024;

/// Whether a cut reply was writing a tool call that never reached tx. Gemini
/// through AI Gateway sends a call only once it is whole, so the cut drops the
/// call it was writing, and only the usage shows it: the reply's output beyond
/// its reasoning is far more than the text that arrived. Each token of text
/// holds at least one byte, so more such tokens than streamed bytes is output
/// that never came. Unknown, so false, when the provider counts no reasoning.
pub fn droppedToolCall(output_tokens: ?u64, reasoning_tokens: ?u64, streamed_text_bytes: usize) bool {
    const output = output_tokens orelse return false;
    const reasoning = reasoning_tokens orelse return false;
    if (reasoning >= output) return false;
    return output - reasoning >= @as(u64, streamed_text_bytes) + min_dropped_call_tokens;
}
