const experiments = @import("../config/experiments.zig");
const stream_provider = @import("../agent/stream_provider.zig");
const model_provider = @import("../config/model_provider.zig");
const model_capabilities = @import("../config/model_capabilities.zig");
const provider_catalog = @import("../auth/provider_catalog.zig");
const gateway_provider = @import("gateway_provider.zig");
const web_search_provider = @import("../tooling/web_search_provider.zig");
const auto_classifier = @import("../permissions/auto_classifier.zig");
const model_catalog = @import("model_catalog.zig");
const http_pool = @import("../shared/http_pool.zig");

pub const Bundle = struct {
    pub const AuthStrategy = enum {
        vercel,
        chatgpt,
        grok,
    };
    pub const Capabilities = struct {
        gateway_prompt_caching: bool = false,
        fx_search: bool = false,
        vision_fallback: bool = false,
        /// The model the image fallback asks, borrowed from the provider's
        /// definition. Null: fx's own vision model, which the gateway serves.
        vision_model: ?[]const u8 = null,
        /// Whether a request carries fx's output limit. ChatGPT's Codex
        /// endpoint chooses its own and rejects the parameter.
        sends_output_limit: bool = true,
        /// Whether the provider's model catalog lists every model it accepts.
        /// Only then is a subagent model override checked against the catalog
        /// before the child starts; otherwise the override passes through.
        authoritative_model_catalog: bool = false,
    };

    capabilities: Capabilities = .{},
    presentation: ?*const provider_catalog.Entry = null,
    auth_strategy: ?AuthStrategy = null,
    /// Fixed low-cost model used for session title generation side calls.
    /// Null disables generated titles for the provider.
    title_model: ?[]const u8 = null,
    fallback_model_capabilities_fn: *const fn ([]const u8) model_capabilities.Capabilities = emptyModelCapabilities,
    agent_stream: ?stream_provider.Provider = null,
    cli_model_catalog: ?gateway_provider.CliModelCatalogProvider = null,
    model_catalog: ?model_catalog.Provider = null,
    permission_reviewer: ?auto_classifier.Provider = null,
    credits: ?gateway_provider.CreditsProvider = null,
    fx_search: ?web_search_provider.Provider = null,

    pub fn agent_stream_or_unavailable(self: Bundle) stream_provider.Provider {
        return self.agent_stream orelse stream_provider.unavailable_provider;
    }

    pub fn fallbackModelCapabilities(self: Bundle, model: []const u8) model_capabilities.Capabilities {
        return self.fallback_model_capabilities_fn(model);
    }
};

fn emptyModelCapabilities(_: []const u8) model_capabilities.Capabilities {
    return .{};
}

pub const Set = struct {
    gateway: Bundle,
    codex: Bundle,
    grok: Bundle,
    google: Bundle,
    definitions: []const @import("../config/configured_provider.zig").Definition = &.{},
    /// Builds a configured provider's bundle; `configured_context` is passed through.
    configured_fn: ?*const fn (?*anyopaque, *const @import("../config/configured_provider.zig").Definition) Bundle = null,
    configured_context: ?*anyopaque = null,

    pub fn select(self: Set, provider: model_provider.ProviderId) Bundle {
        return switch (provider) {
            // Built-in labels have static storage.
            .gateway => named(self.gateway, provider.label()),
            .codex => named(self.codex, provider.label()),
            .grok => named(self.grok, provider.label()),
            // While `experimental.google` is off, a resumed Google session gets
            // no stream, catalog, or reviewer, so nothing reaches Google.
            .google => named(if (experiments.on(.google)) self.google else .{}, provider.label()),
            .configured => blk: {
                const factory = self.configured_fn orelse break :blk .{};
                const registry = @import("../config/configured_provider.zig").Registry{ .definitions = self.definitions };
                const bound = provider.bind(registry) catch break :blk .{};
                const definition = registry.get(bound.label()).?;
                // The id is borrowed from `definitions`, which outlive the bundle.
                break :blk named(factory(self.configured_context, definition), definition.id);
            },
        };
    }

    /// Sends the gateway's chat stream through `pool`, a process-long pool of
    /// keep-alive connections, which the stream reads back from its context
    /// (`src/builtins/gateway.zig` streamAgentCompletion). The pool must
    /// outlive every request made with this set.
    pub fn useGatewayHttpPool(self: *Set, pool: *http_pool.HttpPool) void {
        if (self.gateway.agent_stream) |*stream| stream.context = pool;
    }
};

fn named(bundle: Bundle, trace_name: []const u8) Bundle {
    var out = bundle;
    if (out.agent_stream) |*stream| stream.trace_name = trace_name;
    return out;
}

pub fn gateway_only(gateway: Bundle) Set {
    return .{
        .gateway = gateway,
        .codex = .{},
        .grok = .{},
        .google = .{},
    };
}
