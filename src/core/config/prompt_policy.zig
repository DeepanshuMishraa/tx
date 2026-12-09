const ModelPromptOverlayFn = *const fn (model: []const u8) ?[]const u8;

pub const Policy = struct {
    system_prompt: []const u8,
    /// Lazy builder for hosts that present tx inside another application
    /// instead of a terminal, avoiding a duplicate 6 KiB static copy when only
    /// a few sentences differ from `system_prompt`. Falls back to
    /// `system_prompt` when absent.
    embedded_system_prompt_fn: ?*const fn () []const u8 = null,
    model_prompt_overlay_fn: ?ModelPromptOverlayFn = null,

    pub fn modelPromptOverlay(self: Policy, model: []const u8) ?[]const u8 {
        const overlay_fn = self.model_prompt_overlay_fn orelse return null;
        return overlay_fn(model);
    }
};
