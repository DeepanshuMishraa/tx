const std = @import("std");
const block = @import("../agent/presentation/block_parse.zig");
const text_util = @import("../agent/presentation/text_util.zig");
const ansi = @import("../agent/presentation/ansi.zig");
const collections = @import("../shared/collections.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const command_lex = @import("../shell_command/command_lex.zig");

pub const Target = struct {
    name: []const u8,
    text: []const u8,
};

const max_name_len = 48;
// Reserve one extra byte for a trailing underscore removed after truncation.
const suffix_group_len = max_name_len - 1 - 20 - 1;

const Names = struct {
    used: collections.StringArrayMap(void) = .empty,
    next_suffix: collections.StringArrayMap(usize) = .empty,
    /// The most targets to keep; `collect` sets `max_targets`.
    limit: usize = std.math.maxInt(usize),
};

/// The caller owns the returned slice, names, and text until `free`.
/// Replies are supplied newest first; the caller selects at most three.
/// Candidate names are ASCII, at most 48 bytes, and unique within this result.
/// At most `max_targets` targets come back, the newest reply's first.
/// Unclosed fences run to the end of their container. Tables require pipe rows.
pub fn collect(alloc: std.mem.Allocator, replies: []const []const u8) ![]Target {
    var targets: std.ArrayList(Target) = .empty;
    errdefer {
        for (targets.items) |target| {
            alloc.free(target.name);
            alloc.free(target.text);
        }
        targets.deinit(alloc);
    }
    var names: Names = .{ .limit = max_targets };
    defer names.used.deinit(alloc);
    defer names.next_suffix.deinit(alloc);
    try add(alloc, &targets, &names, "all", "", if (replies.len == 0) "" else replies[0]);

    for (replies) |reply| try scan(alloc, &targets, &names, reply, 0);
    if (targets.items.len == max_targets) debug_trace.logf("input", "copy targets reached cap={d}; later blocks are not offered", .{max_targets});
    return targets.toOwnedSlice(alloc);
}

const max_nesting = 16;
/// The most targets `/copy` offers from its replies, so the picker's lists have a cap (RULES.md R3.7).
const max_targets = 1000;

fn scan(alloc: std.mem.Allocator, targets: *std.ArrayList(Target), names: *Names, reply: []const u8, depth: usize) anyerror!void {
    var pos: usize = 0;
    var previous_blank = true;
    while (pos < reply.len and targets.items.len < names.limit) {
        const start = pos;
        const line = nextLine(reply, &pos);
        const was_blank = previous_blank;
        previous_blank = text_util.isBlankMarkdownLine(line);
        if (previous_blank) continue;

        // Match the renderer's treatment of indented code after a blank line.
        const list_item = listContent(line);
        if (was_blank and block.hasIndentedCodePrefix(line) and
            (list_item == null or std.mem.startsWith(u8, text_util.leftTrim(line), "+ ")))
        {
            // Blank lines join the block only when more code follows them.
            var label = firstContent(line);
            var code_end = pos;
            while (pos < reply.len) {
                var next = pos;
                const code_line = nextLine(reply, &next);
                const blank = text_util.isBlankMarkdownLine(code_line);
                if (!blank and !block.hasIndentedCodePrefix(code_line)) break;
                pos = next;
                if (blank) continue;
                if (label.len == 0) label = firstContent(code_line);
                code_end = pos;
            }
            pos = code_end;
            const code = try deindent(alloc, reply[start..code_end], 0, true);
            defer alloc.free(code);
            try add(alloc, targets, names, "code", label, code);
            continue;
        }
        if (block.parseFootnoteDefinition(line)) |footnote| {
            while (pos < reply.len) {
                var next = pos;
                if (block.footnoteContinuationBody(nextLine(reply, &next)) == null) break;
                pos = next;
            }
            if (depth == 0) try add(alloc, targets, names, "footnote", footnote.label, reply[start..pos]);
            if (depth < max_nesting) {
                const inner = try unwrapFootnote(alloc, reply[start..pos]);
                defer alloc.free(inner);
                try scan(alloc, targets, names, inner, depth + 1);
            }
            continue;
        }
        if (block.parseCodeFence(line)) |fence| {
            const content_start = pos;
            var content_end = reply.len;
            while (pos < reply.len) {
                const closing_start = pos;
                if (block.closesCodeFence(nextLine(reply, &pos), fence)) {
                    content_end = closing_start;
                    break;
                }
            }
            const code = try deindent(alloc, reply[content_start..content_end], fence.indent, false);
            defer alloc.free(code);
            try addCode(alloc, targets, names, block.codeFenceLanguage(line), code);
            previous_blank = false;
            continue;
        }
        if (block.parseBlockquote(line)) |quote| {
            var label = firstContent(quote.content);
            var state: QuoteState = .{};
            state.advance(quote.content);
            while (pos < reply.len) {
                var next = pos;
                const quote_line = nextLine(reply, &next);
                if (block.parseBlockquote(quote_line)) |parsed| {
                    if (label.len == 0) label = firstContent(parsed.content);
                    state.advance(parsed.content);
                } else if (!state.lazy or !block.isLazyBlockquoteContinuation(quote_line)) {
                    break;
                } else if (label.len == 0) {
                    label = firstContent(quote_line);
                }
                pos = next;
            }
            if (depth == 0) try add(alloc, targets, names, "quote", label, reply[start..pos]);
            if (depth < max_nesting) {
                const inner = try unwrapQuote(alloc, reply[start..pos]);
                defer alloc.free(inner);
                try scan(alloc, targets, names, inner, depth + 1);
            }
            continue;
        }
        if (block.isPipeLine(line) and !listOwnsPipe(line, reply, pos)) {
            const pipe = pipeBlock(reply, line, pos);
            pos = pipe.end;
            if (pipe.is_table or depth == 0) try add(alloc, targets, names, if (pipe.is_table) "table" else "paragraph", line, reply[start..pos]);
            continue;
        }
        if (block.isHorizontalRule(line)) {
            if (depth == 0) try add(alloc, targets, names, "thematic_break", "", reply[start..pos]);
            continue;
        }
        if (list_item) |content| {
            const Level = struct { indent: usize, column: usize };
            const base_indent = indentation(line);
            var levels: std.ArrayList(Level) = .empty;
            defer levels.deinit(alloc);
            try levels.append(alloc, .{ .indent = base_indent, .column = listContentColumn(line).? });
            var fence: ?block.CodeFence = block.parseCodeFence(content);
            while (pos < reply.len) {
                var next = pos;
                var item_start = pos;
                var item_line = nextLine(reply, &next);
                var had_blank = false;
                while (text_util.isBlankMarkdownLine(item_line) and next < reply.len) {
                    had_blank = true;
                    item_start = next;
                    item_line = nextLine(reply, &next);
                }
                if (text_util.isBlankMarkdownLine(item_line)) {
                    if (fence != null) pos = next;
                    break;
                }
                const indent = indentation(item_line);
                if (fence) |open| {
                    if (indent < levels.items[levels.items.len - 1].column) {
                        pos = item_start;
                        break;
                    }
                    if (block.closesCodeFence(item_line, open)) fence = null;
                } else if (listContentColumn(item_line)) |column| {
                    if (indent < base_indent) break;
                    while (levels.items.len > 0 and levels.items[levels.items.len - 1].indent >= indent) {
                        _ = levels.pop();
                    }
                    try levels.append(alloc, .{ .indent = indent, .column = column });
                    const item_content = listContent(item_line).?;
                    fence = block.parseCodeFence(item_content);
                } else {
                    while (levels.items.len > 1 and indent < levels.items[levels.items.len - 1].column and
                        indent >= levels.items[levels.items.len - 2].column)
                    {
                        _ = levels.pop();
                    }
                    if (indent >= levels.items[levels.items.len - 1].column) {
                        fence = block.parseCodeFence(item_line);
                    } else if (had_blank or startsBlock(item_line, reply, next)) {
                        break;
                    }
                }
                pos = next;
            }
            try add(alloc, targets, names, "list", content, reply[start..pos]);
            if (depth < max_nesting) {
                const inner = try unwrapList(alloc, reply[start..pos], base_indent);
                defer alloc.free(inner);
                try scan(alloc, targets, names, inner, depth + 1);
            }
            continue;
        }
        if (block.parseHeader(line)) |header| {
            try add(alloc, targets, names, "heading", header.content, reply[start..pos]);
            continue;
        }
        if (pos < reply.len and block.isSetextCandidate(line)) {
            var after_next = pos;
            const next_line = nextLine(reply, &after_next);
            if (block.parseSetextUnderline(next_line) != null) {
                pos = after_next;
                try add(alloc, targets, names, "heading", line, reply[start..pos]);
                continue;
            }
            if (block.definitionMarkerBody(next_line) != null) {
                pos = after_next;
                while (pos < reply.len) {
                    var next = pos;
                    const definition = nextLine(reply, &next);
                    if (block.isPipeLine(definition) or block.definitionMarkerBody(definition) == null) break;
                    pos = next;
                }
                if (depth == 0) try add(alloc, targets, names, "definition", line, reply[start..pos]);
                continue;
            }
        }
        while (pos < reply.len) {
            var next = pos;
            const paragraph_line = nextLine(reply, &next);
            if (text_util.isBlankMarkdownLine(paragraph_line) or startsBlock(paragraph_line, reply, next)) break;
            pos = next;
        }
        if (depth == 0) try add(alloc, targets, names, "paragraph", line, reply[start..pos]);
    }
}

pub fn free(alloc: std.mem.Allocator, targets: []Target) void {
    for (targets) |target| {
        alloc.free(target.name);
        alloc.free(target.text);
    }
    alloc.free(targets);
}

const QuoteState = struct {
    fence: ?block.CodeFence = null,
    pipe: bool = false,
    lazy: bool = false,

    fn advance(self: *QuoteState, line: []const u8) void {
        if (self.fence) |fence| {
            if (block.closesCodeFence(line, fence)) self.fence = null;
            self.lazy = false;
            return;
        }
        if (self.pipe and block.isPipeLine(line)) {
            self.lazy = false;
            return;
        }
        self.pipe = false;
        var content = line;
        while (listContent(content)) |item| content = item;
        if (block.parseCodeFence(content)) |fence| {
            self.fence = fence;
            self.lazy = false;
        } else if (block.isPipeLine(line)) {
            self.pipe = true;
            self.lazy = false;
        } else {
            self.lazy = block.isBlockquoteParagraph(line);
        }
    }
};

fn listContent(line: []const u8) ?[]const u8 {
    const content = if (block.parseUnorderedList(line)) |item| item.content else if (block.parseOrderedList(line)) |item| item.content else return null;
    return if (block.parseTaskListItem(content)) |task| task.content else content;
}

fn listOwnsPipe(line: []const u8, reply: []const u8, after_line: usize) bool {
    const content = listContent(line) orelse return false;
    if (std.mem.startsWith(u8, text_util.leftTrim(content), "|") or
        block.parseBlockquote(content) != null or block.parseCodeFence(content) != null or
        listContent(content) != null) return true;
    if (after_line == reply.len) return false;
    var next = after_line;
    const separator = nextLine(reply, &next);
    return indentation(separator) >= listContentColumn(line).? and
        block.isPipeLine(separator) and block.isSeparatorLine(separator);
}

fn indentation(line: []const u8) usize {
    return line.len - text_util.leftTrim(line).len;
}

fn listContentColumn(line: []const u8) ?usize {
    const content = if (block.parseUnorderedList(line)) |item| item.content else if (block.parseOrderedList(line)) |item| item.content else return null;
    return @intFromPtr(content.ptr) - @intFromPtr(line.ptr);
}

fn startsBlock(line: []const u8, reply: []const u8, after_line: usize) bool {
    if (block.parseFootnoteDefinition(line) != null or block.parseCodeFence(line) != null or
        block.parseBlockquote(line) != null or block.parseHeader(line) != null or
        block.isHorizontalRule(line) or listContent(line) != null) return true;
    if (after_line == reply.len) return false;
    var next = after_line;
    const following = nextLine(reply, &next);
    if (block.isSetextCandidate(line) and
        (block.parseSetextUnderline(following) != null or block.definitionMarkerBody(following) != null)) return true;
    return block.isPipeLine(line);
}

/// The bytes around a line's content that do not count as content.
const line_space = " \t\r";

fn firstContent(line: []const u8) []const u8 {
    return std.mem.trim(u8, line, line_space);
}

fn isShellLanguage(language: []const u8) bool {
    for ([_][]const u8{ "sh", "shell", "bash", "zsh", "fish" }) |name| {
        if (std.ascii.eqlIgnoreCase(language, name)) return true;
    }
    return false;
}

/// The first line of `content` with code in it, as written: not blank, and in
/// a shell block not a `#` comment.
fn firstCodeLine(content: []const u8, shell: bool) []const u8 {
    var pos: usize = 0;
    while (pos < content.len) {
        const line = nextLine(content, &pos);
        const code = firstContent(line);
        if (code.len == 0 or (shell and code[0] == '#')) continue;
        return line;
    }
    return "";
}

fn addCode(alloc: std.mem.Allocator, targets: *std.ArrayList(Target), names: *Names, language: []const u8, content: []const u8) !void {
    const shell = isShellLanguage(language);
    const first_line = firstCodeLine(content, shell);
    // A block is a prompted transcript only when its first command shows the
    // prompt, so a later `$ ` line, such as one inside a heredoc, is just text.
    const prompted = promptCommand(first_line) != null;
    if (!shell and !(prompted and language.len == 0)) {
        try add(alloc, targets, names, "code", if (first_line.len == 0) language else first_line, content);
        return;
    }
    if (!prompted) {
        try add(alloc, targets, names, "cmd", if (first_line.len == 0) language else first_line, content);
        return;
    }
    const commands = try promptedCommands(alloc, content);
    defer alloc.free(commands);
    const label = firstCodeLine(commands, true);
    try add(alloc, targets, names, "cmd", if (label.len == 0) language else label, commands);
}

/// The text after a `$ ` prompt, or null when the line has no prompt. Both the
/// block's kind and its copied text read each line through this one function.
fn promptCommand(line: []const u8) ?[]const u8 {
    const trimmed = std.mem.trimStart(u8, line, line_space);
    return if (std.mem.startsWith(u8, trimmed, "$ ")) trimmed[2..] else null;
}

/// What a person pastes into a shell from a prompted transcript: each
/// prompted command without its prompt, and each line a continued command
/// goes on to, as written. The other lines are the commands' output. The
/// caller owns the result.
fn promptedCommands(alloc: std.mem.Allocator, content: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    var pos: usize = 0;
    // The command being read while it goes on past its line.
    var command: ?ShellCommand = null;
    while (pos < content.len) {
        const start = pos;
        const line = nextLine(content, &pos);
        const kept = if (command != null) line else blk: {
            const prompted = promptCommand(line) orelse continue;
            command = .{};
            break :blk prompted;
        };
        try out.appendSlice(alloc, kept);
        try out.appendSlice(alloc, content[start + line.len .. pos]);
        if (!command.?.continuesAfter(kept)) command = null;
    }
    return out.toOwnedSlice(alloc);
}

/// One command as a POSIX shell reads it, line by line (Shell Command
/// Language 2.2, 2.3, and 2.6): the quotes and substitutions still open,
/// innermost last, and whether the next byte starts a word, since only a `#`
/// that starts a word starts a comment. Quotes nest inside `$(...)`, `${...}`,
/// and backquotes, so a `"` there does not close the `"` around them. It reads
/// no grammar: a `case` pattern without its optional `(`, such as `foo)`,
/// closes a `$(...)` early.
const ShellCommand = struct {
    const Context = enum {
        single,
        double,
        /// `$'...'`, where a backslash quotes the next byte.
        ansi_c,
        /// `` `...` ``, which ends at the next backquote a backslash does not quote.
        backquote,
        /// `$(...)`, `<(...)`, or `>(...)`: a command of its own, after which
        /// the word goes on, so a `#` right after its `)` starts no comment.
        command,
        /// A `(` inside a command: a subshell, after whose `)` a new word
        /// starts, so a `#` there starts a comment.
        subshell,
        /// A ksh pattern or a zsh glob qualifier, as in `@(a|b)` or
        /// `test(N)`: part of the word before its `(`, so a `#` in it or
        /// right after its `)` starts no comment, and a newline in it is
        /// part of the word.
        pattern,
        /// `${...}`.
        parameter,
    };
    /// Deeper than anyone writes. A deeper command ends at its line, so a
    /// hostile reply cannot make the reader keep more state.
    const max_depth = 16;
    /// Far more than the name and `=` or `+=` before an array's `(` need.
    const joined_capacity = 256;

    open: [max_depth]Context = undefined,
    depth: usize = 0,
    word_start: bool = true,
    /// Set when a line ends in `$` and a line continuation, so the first byte
    /// of the next line is the one after the `$`, as in `$\<newline>(`. Its
    /// value says whether `$'` quotes there.
    pending_dollar: ?bool = null,
    /// Set when a line ends in an unquoted `<` or `>` and a line
    /// continuation, so a `(` that starts the next line opens a process
    /// substitution, as bash reads `<\<newline>(`.
    pending_angle: bool = false,
    /// The end of the command's text as the shell reads it: the bytes read
    /// so far, without line continuations, and a newline where a line ends.
    /// The rules in `command_lex` that look back from a `(` read it, so a
    /// line continuation between `a=` or `@` and its `(` changes nothing. A
    /// NUL stands for older text that no longer fits, and no rule reads it
    /// as part of a word.
    joined: [joined_capacity]u8 = undefined,
    joined_len: usize = 0,
    /// Set while the innermost part is a `(` after a word that has read
    /// only blanks and line continuations, as in `f( `. When its `)` comes
    /// next, it is a function's empty `()`, not a pattern, so a new word
    /// starts after it. After a ksh pattern's operator, as in `@( )`, it is
    /// a pattern still.
    empty_parens: bool = false,

    /// What one byte does in the innermost open context.
    const Step = union(enum) {
        /// Part of a word, or text inside quotes.
        word,
        /// Ends a word, so a `#` after it starts a comment.
        separator,
        /// Opens a context. After `$`, the next byte is part of the opener.
        opens: Context,
        closes,
        comment,
    };

    /// Reads `line`, without its line ending, and says whether the command
    /// goes on to the next line: through a backslash right before the newline,
    /// outside single quotes and comments, or through a quote or substitution
    /// still open.
    fn continuesAfter(self: *ShellCommand, line: []const u8) bool {
        // Whether the byte before is a `<` or `>` that a command reads, so a
        // `(` right after it opens a process substitution. A line
        // continuation carries it to the next line.
        var after_angle = self.pending_angle;
        self.pending_angle = false;
        var i: usize = 0;
        while (i < line.len) : (i += 1) {
            const byte = line[i];
            const follows_angle = after_angle;
            after_angle = false;
            const innermost: ?Context = if (self.depth == 0) null else self.open[self.depth - 1];
            if (byte == '\\' and innermost != .single) {
                // The removed newline joins the next line to this word.
                if (i + 1 == line.len) {
                    self.pending_angle = follows_angle;
                    return true;
                }
                // An escaped byte after a `$`, as in `$\<newline>\(`, opens nothing.
                self.pending_dollar = null;
                self.join(line[i .. i + 2]);
                i += 1;
                self.word_start = false;
                self.empty_parens = false;
                continue;
            }
            const next: u8 = if (i + 1 < line.len) line[i + 1] else '\n';
            // The byte after a `$` that ended the line before, past its line continuation.
            const after_dollar: ?Step = if (self.pending_dollar) |ansi_c| blk: {
                self.pending_dollar = null;
                const opened = expansion(byte, ansi_c);
                break :blk if (opened == .opens) opened else null;
            } else null;
            if (byte == '$' and next == '\\' and i + 2 == line.len) self.pending_dollar = dollarQuotes(self, innermost);
            const step: Step = if (after_dollar) |opened| opened else if (innermost) |context| switch (context) {
                .single, .ansi_c => if (byte == '\'') .closes else .word,
                .backquote => if (byte == '`') .closes else .word,
                .double => switch (byte) {
                    '"' => .closes,
                    '`' => .{ .opens = .backquote },
                    '$' => expansion(next, false),
                    else => .word,
                },
                .parameter => switch (byte) {
                    '}' => .closes,
                    '"' => .{ .opens = .double },
                    '\'' => if (self.inDoubleQuotes()) .word else .{ .opens = .single },
                    '`' => .{ .opens = .backquote },
                    '$' => expansion(next, !self.inDoubleQuotes()),
                    else => .word,
                },
                .command, .subshell => switch (byte) {
                    '(' => .{ .opens = if (follows_angle) .command else if (self.opensPattern()) .pattern else .subshell },
                    ')' => .closes,
                    else => self.commandStep(byte, next),
                },
                .pattern => switch (byte) {
                    '(' => .{ .opens = if (follows_angle) .command else .pattern },
                    ')' => .closes,
                    '#' => .word,
                    else => self.commandStep(byte, next),
                },
            } else switch (byte) {
                '(' => if (follows_angle) .{ .opens = .command } else if (self.opensPattern()) .{ .opens = .pattern } else .separator,
                ')' => .separator,
                else => self.commandStep(byte, next),
            };
            // A byte other than a blank in a `( )` makes it a pattern's.
            if (byte != ' ' and byte != '\t' and step != .closes) self.empty_parens = false;
            const from = i;
            switch (step) {
                .word => self.word_start = false,
                .separator => {
                    self.word_start = true;
                    after_angle = byte == '<' or byte == '>';
                },
                .opens => |context| {
                    if (self.depth == max_depth) return false;
                    // A pattern opened here may be a function's `()`, unless
                    // a ksh pattern's operator comes before it. One opened
                    // in a pattern is a part of it.
                    self.empty_parens = context == .pattern and innermost != .pattern and !self.followsPatternOperator();
                    self.open[self.depth] = context;
                    self.depth += 1;
                    if (byte == '$') i += 1;
                    self.word_start = context == .command or context == .subshell;
                },
                .closes => {
                    self.depth -= 1;
                    // The word goes on after quotes or a part that closes in
                    // it, and a new one starts after a subshell or a
                    // function's empty `()`.
                    const closed = self.open[self.depth];
                    self.word_start = closed == .subshell or (closed == .pattern and self.empty_parens);
                    self.empty_parens = false;
                },
                // A comment ends the line. Inside `$(...)` the command goes on.
                .comment => {
                    self.join("\n");
                    return self.depth > 0;
                },
            }
            self.join(line[from .. i + 1]);
        }
        // A real newline ends the line, so a `$` that a line continuation
        // carried onto this empty line is followed by the newline and opens
        // nothing: in `$\<newline><newline>(`, the `(` is plain. A newline in
        // a `( )` makes it a pattern's.
        self.pending_dollar = null;
        self.empty_parens = false;
        self.join("\n");
        // Inside `$(...)` or a subshell in it, the newline ends the word, so a
        // `#` that starts the next line starts a comment. Inside quotes it is
        // part of the word.
        if (self.depth > 0) switch (self.open[self.depth - 1]) {
            .command, .subshell => self.word_start = true,
            else => {},
        };
        return self.depth > 0;
    }

    /// A byte where a command's words are read: at the top or inside `$(...)`.
    fn commandStep(self: *const ShellCommand, byte: u8, next: u8) Step {
        return switch (byte) {
            '\'' => .{ .opens = .single },
            '"' => .{ .opens = .double },
            '`' => .{ .opens = .backquote },
            '$' => expansion(next, true),
            '#' => if (self.word_start) .comment else .word,
            ' ', '\t', ';', '&', '|', '<', '>' => .separator,
            else => .word,
        };
    }

    /// Whether a `$` in `innermost` can open anything, and if so whether `$'`
    /// quotes there, as `expansion` reads it. Null where `$` is plain text.
    fn dollarQuotes(self: *const ShellCommand, innermost: ?Context) ?bool {
        const context = innermost orelse return true;
        return switch (context) {
            .single, .ansi_c, .backquote => null,
            .double => false,
            .parameter => !self.inDoubleQuotes(),
            .command, .subshell, .pattern => true,
        };
    }

    /// Whether a `(` read next opens a pattern: it follows a word with no
    /// blank, as in `@(a|b)`, `test(N)`, or zsh's `'a'(N)`, and opens no
    /// array, as `files=(a b)` does. A line continuation may come before
    /// it. A function's empty `()`, as in `f( )`, opens one too, and its `)`
    /// tells the two apart (`empty_parens`).
    fn opensPattern(self: *const ShellCommand) bool {
        return !self.word_start and !command_lex.opensArrayAt(self.joined[0..self.joined_len], self.joined_len);
    }

    /// Whether the byte read last is a ksh pattern's operator that no `\`
    /// quotes, so a `(` next opens a pattern even when only blanks or
    /// nothing come before its `)`, as bash with extglob reads `@( )` and
    /// `*()`. `joined` keeps each `\` and the byte it quotes.
    fn followsPatternOperator(self: *const ShellCommand) bool {
        return command_lex.followsPatternOperator(self.joined[0..self.joined_len], self.joined_len);
    }

    /// Adds `bytes` to the end of `joined`. When it is full, the older half
    /// goes, and a NUL takes its place.
    fn join(self: *ShellCommand, bytes: []const u8) void {
        for (bytes) |byte| {
            if (self.joined_len == joined_capacity) {
                // A run of `\` that the cut splits keeps its parity: when an
                // odd number of them would go, one more stays, so the byte
                // after the run reads as quoted or not as before, as
                // `followsPatternOperator` reads it.
                var start: usize = joined_capacity - joined_capacity / 2;
                var backslashes: usize = 0;
                while (backslashes < start and self.joined[start - 1 - backslashes] == '\\') backslashes += 1;
                if (backslashes % 2 == 1) start -= 1;
                const keep = joined_capacity - start;
                @memmove(self.joined[1 .. keep + 1], self.joined[start..]);
                self.joined[0] = 0;
                self.joined_len = keep + 1;
            }
            self.joined[self.joined_len] = byte;
            self.joined_len += 1;
        }
    }

    /// What `$` opens with the byte after it. `$'` quotes only outside
    /// double quotes.
    fn expansion(next: u8, ansi_c: bool) Step {
        return switch (next) {
            '(' => .{ .opens = .command },
            '{' => .{ .opens = .parameter },
            '\'' => if (ansi_c) .{ .opens = .ansi_c } else .word,
            else => .word,
        };
    }

    /// Whether the innermost `${...}` sits inside double quotes, where a `'`
    /// is plain text. A `$(...)` starts its own quoting.
    fn inDoubleQuotes(self: *const ShellCommand) bool {
        var i = self.depth - 1;
        while (i > 0) {
            i -= 1;
            switch (self.open[i]) {
                .double => return true,
                .command, .subshell => return false,
                else => {},
            }
        }
        return false;
    }
};

// Only ASCII letters and digits enter labels; source control bytes cannot reach the terminal.
fn add(alloc: std.mem.Allocator, targets: *std.ArrayList(Target), names: *Names, kind: []const u8, content: []const u8, text: []const u8) !void {
    if (targets.items.len >= names.limit) return;
    var buf: [max_name_len]u8 = undefined;
    @memcpy(buf[0..kind.len], kind);
    var len = kind.len;
    var words: usize = 0;
    var in_word = false;
    for (content) |byte| {
        if (!std.ascii.isAlphanumeric(byte)) {
            in_word = false;
            continue;
        }
        if (!in_word) {
            if (words == 4 or len + 2 > buf.len) break;
            buf[len] = '_';
            len += 1;
            words += 1;
            in_word = true;
        }
        if (len == buf.len) break;
        buf[len] = std.ascii.toLower(byte);
        len += 1;
    }
    const base = buf[0..len];
    var candidate: []const u8 = base;
    var suffixed: [max_name_len]u8 = undefined;
    if (names.used.getEntry(base)) |entry| {
        // Every truncated suffix collision shares this prefix, even as digit counts grow.
        const stored = entry.key_ptr.*;
        const group = stored[0..@min(stored.len, suffix_group_len)];
        const next = try names.next_suffix.getOrPut(alloc, group);
        if (!next.found_existing) next.value_ptr.* = 2;
        while (true) {
            const number = next.value_ptr.*;
            next.value_ptr.* += 1;
            var digits: [20]u8 = undefined;
            var writer = std.Io.Writer.fixed(&digits);
            try writer.print("{d}", .{number});
            const suffix = writer.buffered();
            const base_len = @min(base.len, max_name_len - suffix.len - 1);
            const prefix = std.mem.trimEnd(u8, base[0..base_len], "_");
            @memcpy(suffixed[0..prefix.len], prefix);
            suffixed[prefix.len] = '_';
            @memcpy(suffixed[prefix.len + 1 ..][0..suffix.len], suffix);
            candidate = suffixed[0 .. prefix.len + 1 + suffix.len];
            if (!names.used.contains(candidate)) break;
        }
    }
    const owned_name = try alloc.dupe(u8, candidate);
    errdefer alloc.free(owned_name);
    const owned_text = try alloc.dupe(u8, text);
    errdefer alloc.free(owned_text);
    try names.used.put(alloc, owned_name, {});
    errdefer _ = names.used.remove(owned_name);
    try targets.append(alloc, .{ .name = owned_name, .text = owned_text });
}

// Strip one container layer at a time. The depth cap bounds repeated scanning.
fn unwrapQuote(alloc: std.mem.Allocator, source: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    var pos: usize = 0;
    while (pos < source.len) {
        const start = pos;
        const line = nextLine(source, &pos);
        var body = line;
        if (block.parseBlockquote(line) != null) {
            var prefix = indentation(line) + 1;
            if (prefix < line.len and line[prefix] == ' ') prefix += 1;
            body = line[prefix..];
        }
        try out.appendSlice(alloc, body);
        try out.appendSlice(alloc, source[start + line.len .. pos]);
    }
    return out.toOwnedSlice(alloc);
}

fn unwrapFootnote(alloc: std.mem.Allocator, source: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    var pos: usize = 0;
    var first = true;
    while (pos < source.len) {
        const start = pos;
        const line = nextLine(source, &pos);
        const body = if (first)
            block.parseFootnoteDefinition(line).?.body
        else
            block.footnoteContinuationBody(line).?;
        first = false;
        try out.appendSlice(alloc, body);
        try out.appendSlice(alloc, source[start + line.len .. pos]);
    }
    return out.toOwnedSlice(alloc);
}

fn unwrapList(alloc: std.mem.Allocator, source: []const u8, base_indent: usize) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    var pos: usize = 0;
    var column: usize = 0;
    // An item's block starts after its task box, as `scan` reads it, and a
    // fence that opens there strips each body line to the column that
    // `fenceBodyColumn` picks, until it closes.
    var item_fence: ?block.CodeFence = null;
    var fence_body_column: usize = 0;
    while (pos < source.len) {
        const start = pos;
        const line = nextLine(source, &pos);
        const item_column = if (indentation(line) == base_indent) listContentColumn(line) else null;
        var body: []const u8 = undefined;
        if (item_fence) |open| {
            body = block.stripFenceIndent(line, fence_body_column);
            if (block.closesCodeFence(line, open)) item_fence = null;
        } else if (item_column) |next_column| {
            column = next_column;
            body = listContent(line).?;
            item_fence = block.parseCodeFence(body);
            if (item_fence) |open| {
                var fence_column = @intFromPtr(body.ptr) - @intFromPtr(line.ptr);
                // After a task box, the spaces before the fence count in its
                // column and leave its line, so the inner scan does not strip
                // them from the body a second time.
                if (fence_column > column) {
                    fence_column += open.indent;
                    body = body[open.indent..];
                }
                fence_body_column = fenceBodyColumn(source[pos..], open, column, fence_column);
            }
        } else {
            body = block.stripFenceIndent(line, column);
        }
        try out.appendSlice(alloc, body);
        try out.appendSlice(alloc, source[start + line.len .. pos]);
    }
    return out.toOwnedSlice(alloc);
}

// A fence after a task box sits right of the item's column. Its body can sit
// at the fence or nearer the item, so strip the least indentation of its
// nonblank lines, kept between the two columns, to keep the code's own.
fn fenceBodyColumn(rest: []const u8, open: block.CodeFence, item_column: usize, fence_column: usize) usize {
    var least = fence_column;
    var pos: usize = 0;
    while (pos < rest.len) {
        const line = nextLine(rest, &pos);
        if (block.closesCodeFence(line, open)) break;
        if (!text_util.isBlankMarkdownLine(line)) least = @min(least, indentation(line));
    }
    return @max(least, item_column);
}

// Remove only Markdown indentation; preserve each original line ending.
fn deindent(alloc: std.mem.Allocator, source: []const u8, indent: usize, indented: bool) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    var pos: usize = 0;
    while (pos < source.len) {
        const start = pos;
        const line = nextLine(source, &pos);
        const body = if (indented and block.hasIndentedCodePrefix(line) and !text_util.isBlankMarkdownLine(line))
            block.deindentCodeLine(line)
        else if (!indented)
            block.stripFenceIndent(line, indent)
        else
            line;
        try out.appendSlice(alloc, body);
        try out.appendSlice(alloc, source[start + line.len .. pos]);
    }
    return out.toOwnedSlice(alloc);
}

// Return the line without its LF or CRLF, while retaining offsets into source.
fn nextLine(source: []const u8, pos: *usize) []const u8 {
    const start = pos.*;
    const end = std.mem.findScalarPos(u8, source, start, '\n') orelse source.len;
    pos.* = if (end < source.len) end + 1 else end;
    const content_end = if (end < source.len and end > start and source[end - 1] == '\r') end - 1 else end;
    return source[start..content_end];
}

// The renderer buffers consecutive pipe lines before validating the second line.
fn pipeBlock(reply: []const u8, first: []const u8, after_first: usize) struct { end: usize, is_table: bool } {
    var pos = after_first;
    var bytes = first.len + 1;
    var is_table = false;
    var second = true;
    while (pos < reply.len) {
        var next = pos;
        const line = nextLine(reply, &next);
        if (!block.isPipeLine(line) or bytes > ansi.max_pipe_buffer_bytes or
            line.len + 1 > ansi.max_pipe_buffer_bytes - bytes) break;
        if (second) is_table = block.isSeparatorLine(line);
        second = false;
        bytes += line.len + 1;
        pos = next;
    }
    return .{ .end = pos, .is_table = is_table };
}
