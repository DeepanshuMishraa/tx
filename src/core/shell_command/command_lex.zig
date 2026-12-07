const std = @import("std");

/// The shell's blanks and newline. A `\r` is part of a word, as the shell reads it.
pub const whitespace = " \t\n";

pub const LexError = error{
    EmbeddedNul,
    InvalidUtf8,
    MalformedEscape,
    UnbalancedQuote,
};

pub const PipeSegment = struct {
    text: []const u8,
    start: usize,
    end: usize,
};

pub const ArgvToken = struct {
    raw: []const u8,
    value: []u8,
    start: usize,
    end: usize,
    quoted: bool = false,
};

pub const Argv = struct {
    tokens: []ArgvToken = &.{},

    pub fn deinit(self: *Argv, alloc: std.mem.Allocator) void {
        for (self.tokens) |token| alloc.free(token.value);
        alloc.free(self.tokens);
        self.* = .{};
    }
};

pub const RedirectionKind = enum {
    read_path,
    write_path,
    read_write_path,
    unsupported,
};

const ShellScan = struct {
    in_single: bool = false,
    in_double: bool = false,
    escaped: bool = false,

    fn unquoted(self: *ShellScan, input: []const u8, index: usize) LexError!?u8 {
        const ch = input[index];
        if (self.escaped) {
            self.escaped = false;
            return null;
        }
        if (ch == '\\' and !self.in_single) {
            if (index + 1 >= input.len) return error.MalformedEscape;
            self.escaped = true;
            return null;
        }
        if (ch == '\'' and !self.in_double) {
            self.in_single = !self.in_single;
            return null;
        }
        if (ch == '"' and !self.in_single) {
            self.in_double = !self.in_double;
            return null;
        }
        if (self.in_single or self.in_double) return null;
        return ch;
    }

    fn finish(self: ShellScan) LexError!void {
        if (self.escaped) return error.MalformedEscape;
        if (self.in_single or self.in_double) return error.UnbalancedQuote;
    }
};

/// The first index at or after `i` that is not in a line continuation: the
/// shell removes each `\` and newline before it reads words, so `|\<newline>|`
/// is `||` and `$\<newline>(` opens `$(`.
pub fn skipLineContinuations(input: []const u8, i: usize) usize {
    var at = i;
    while (at + 1 < input.len and input[at] == '\\' and input[at + 1] == '\n') at += 2;
    return at;
}

/// The byte at or after `i` once line continuations are skipped, or 0 at
/// the end. `i` must not follow an escaping `\`.
pub fn byteAfterContinuations(input: []const u8, i: usize) u8 {
    const at = skipLineContinuations(input, i);
    return if (at < input.len) input[at] else 0;
}

/// Where the byte before `i` is once line continuations are skipped, or null
/// at the start. A newline after an escaped `\`, as in `a\\` and a newline,
/// is no continuation, so the backslashes before it are counted.
fn indexBeforeContinuations(input: []const u8, i: usize) ?usize {
    var at = i;
    while (at >= 2 and input[at - 1] == '\n' and input[at - 2] == '\\') {
        if (escapedAt(input, at - 2)) break;
        at -= 2;
    }
    return if (at > 0) at - 1 else null;
}

/// Where the words before `i` end once the line continuations right before
/// `i` are skipped, as the shell reads `a=\<newline>(` as `a=(`. A `\` that
/// another `\` quotes joins no lines.
pub fn endBeforeContinuations(input: []const u8, i: usize) usize {
    return if (indexBeforeContinuations(input, i)) |at| at + 1 else 0;
}

/// Whether the byte at `i` follows an odd run of backslashes, so one of
/// them quotes it.
fn escapedAt(input: []const u8, i: usize) bool {
    var backslashes: usize = 0;
    while (backslashes < i and input[i - 1 - backslashes] == '\\') backslashes += 1;
    return backslashes % 2 == 1;
}

/// Whether the byte at `i` ends a word: a blank, a newline, or an operator
/// (`word_delimiters`) that no `\` quotes. A quoted one is a byte of the
/// word, as the space of `x\ #y` and the `;` of `x\;(#qN)`.
pub fn delimitsWordAt(input: []const u8, i: usize) bool {
    return std.mem.findScalar(u8, word_delimiters, input[i]) != null and !escapedAt(input, i);
}

/// Whether the byte before `i` is a ksh pattern's operator that no `\`
/// quotes, so a `(` at `i` opens a pattern even when only blanks or nothing
/// come before its `)`, as bash with extglob reads `@( )` and `*()`. bash
/// reads `f\@()` as a function's `()`.
pub fn followsPatternOperator(input: []const u8, i: usize) bool {
    return i > 0 and std.mem.findScalar(u8, ksh_pattern_operators, input[i - 1]) != null and !escapedAt(input, i - 1);
}

/// Whether a `(` follows a word with no space, as a zsh glob qualifier or
/// a ksh pattern does, and is no function's empty `()`. The words before
/// the `(` end at `before`, and `after` is the byte after it. A blank or an
/// operator that a `\` quotes is the word's last byte, as in `x\ (#qN)`.
pub fn qualifiesWordAt(command: []const u8, before: usize, after: usize) bool {
    if (before == 0) return false;
    if (delimitsWordAt(command, before - 1)) return false;
    return patternAfterWord(command, before, after);
}

/// Whether a `(` right after a word's last byte opens a pattern: it is no
/// function's empty `()`, which may hold blanks and line continuations, as
/// in `f( )`. After a ksh pattern's `@`, `?`, `*`, `+`, or `!` that no `\`
/// quotes, bash with extglob reads `( )` and `()` as a pattern too. The
/// word ends at `before`, and `after` is the byte after the `(`.
fn patternAfterWord(command: []const u8, before: usize, after: usize) bool {
    if (followsPatternOperator(command, before)) return true;
    var next = after;
    while (true) {
        var at = skipLineContinuations(command, next);
        while (at < command.len and (command[at] == ' ' or command[at] == '\t')) at += 1;
        if (at == next) break;
        next = at;
    }
    return next < command.len and command[next] != ')';
}

/// Whether the `(` at `open` opens a ksh pattern or a zsh glob qualifier,
/// as in `@(a|b)`, `*( )`, `test(N)`, or `'a'(N)`, whose `)` the word goes
/// on after, so a `#` in it or right after it starts no comment. The
/// caller's own scan knows that the byte before the `(`, past line
/// continuations, is a word's: a blank or an operator that a `\` quotes,
/// as in `/tmp\ (N)`, and the `)` of a `$( )` or of a pattern, as in
/// `$(echo /tmp)(N)` or `/tmp(N)(.)`, are. An array's `(`, as in `a=(`,
/// and a function's empty `()` open none. When a comment ends the line
/// before, `command` starts at that comment's newline: a `\` at the end of
/// a comment joins no line, so the look-back for an array's name stops there.
pub fn opensPatternAfterWordAt(command: []const u8, open: usize) bool {
    const before = endBeforeContinuations(command, open);
    return !opensArrayAt(command, before) and patternAfterWord(command, before, open + 1);
}

/// Whether the `|` or `&` at `i` joins the `>` before it, past line
/// continuations, into `>|` or `>&`. An escaped `\>` is a plain byte, so
/// the `|` after it is a pipe and the `&` a background job.
fn followsRedirect(input: []const u8, i: usize) bool {
    return followsAngle(input, i, ">");
}

pub fn pipe_segments(alloc: std.mem.Allocator, command: []const u8) ![]PipeSegment {
    try check_input(command);

    var segments: std.ArrayList(PipeSegment) = .empty;
    errdefer segments.deinit(alloc);

    var scan: ShellScan = .{};
    var segment_start: usize = 0;
    var i: usize = 0;
    while (i < command.len) : (i += 1) {
        const ch = try scan.unquoted(command, i) orelse continue;

        if (ch == '|') {
            if (followsRedirect(command, i)) continue;
            const next = skipLineContinuations(command, i + 1);
            if (next < command.len and command[next] == '|') {
                i = next;
                continue;
            }
            try segments.append(alloc, trim_segment(command, segment_start, i));
            segment_start = i + 1;
        }
    }

    try scan.finish();
    try segments.append(alloc, trim_segment(command, segment_start, command.len));
    return segments.toOwnedSlice(alloc);
}

/// `text` without the blanks, newlines, and line continuations at its ends,
/// which run no command, as trim_segment cuts a pipe segment.
pub fn trimCommand(text: []const u8) []const u8 {
    return trim_segment(text, 0, text.len).text;
}

/// The segment without the blanks, newlines, and line continuations at its
/// ends, which run no command. An escaped blank, as in `x\ `, is part of the
/// last word, and a `\` and newline go together, so the segment never ends
/// in a `\` that escapes nothing.
fn trim_segment(command: []const u8, raw_start: usize, raw_end: usize) PipeSegment {
    const segment = command[0..raw_end];
    var start = raw_start;
    while (start < raw_end) {
        const next = skipLineContinuations(segment, start);
        if (next != start) {
            start = next;
        } else if (is_whitespace(command[start])) {
            start += 1;
        } else break;
    }
    var end = raw_end;
    while (end > start) {
        const last = end - 1;
        if (!escapedAt(command, last)) {
            if (!is_whitespace(command[last])) break;
            end = last;
        } else if (command[last] == '\n' and last > start) {
            end = last - 1;
        } else break;
    }
    return .{ .text = command[start..end], .start = start, .end = end };
}

/// Conservative shell-shape detector for syntax that needs a real shell parser.
/// It recognizes common unquoted compound/subshell ASCII metacharacters only;
/// it intentionally does not model every POSIX shell grammar production.
pub fn unsafe_compound_indicator(command: []const u8) bool {
    if (check_input(command)) |_| {} else |_| return true;

    var scan: ShellScan = .{};
    var i: usize = 0;
    while (i < command.len) : (i += 1) {
        const maybe_ch = scan.unquoted(command, i) catch return true;
        const ch = maybe_ch orelse continue;

        if (ch == '$' and byteAfterContinuations(command, i + 1) == '(') return true;
        if (ch == '`') return true;
        if (ch == '(' or ch == ')' or ch == '{' or ch == '}') return true;
        if (ch == ';' or ch == '\n') return true;
        if (ch == '&') {
            if (byteAfterContinuations(command, i + 1) == '>') continue;
            if (followsRedirect(command, i)) continue;
            return true;
        }
        if (ch == '|' and byteAfterContinuations(command, i + 1) == '|') return true;
    }
    scan.finish() catch return true;
    return false;
}

pub fn tokenize_argv(alloc: std.mem.Allocator, command: []const u8) !Argv {
    try check_input(command);

    var tokens: std.ArrayList(ArgvToken) = .empty;
    errdefer {
        for (tokens.items) |token| alloc.free(token.value);
        tokens.deinit(alloc);
    }
    var value: std.ArrayList(u8) = .empty;
    defer value.deinit(alloc);

    var token_start: usize = 0;
    var token_active = false;
    var token_quoted = false;
    var in_single = false;
    var in_double = false;

    var i: usize = 0;
    while (i < command.len) {
        const ch = command[i];

        if (!in_single and !in_double) {
            if (is_whitespace(ch)) {
                if (token_active) try finish_token(alloc, &tokens, &value, command, token_start, i, token_quoted);
                token_active = false;
                token_quoted = false;
                i += 1;
                continue;
            }

            if (redirection_operator(command, i)) |op| {
                if (token_active) try finish_token(alloc, &tokens, &value, command, token_start, i, token_quoted);
                try append_operator_token(alloc, &tokens, command, i, i + op.len, op.value);
                token_active = false;
                token_quoted = false;
                i += op.len;
                continue;
            }

            if (control_operator_len(command, i)) |op_len| {
                if (token_active) try finish_token(alloc, &tokens, &value, command, token_start, i, token_quoted);
                try append_operator_token(alloc, &tokens, command, i, i + op_len, control_operator_value(command, i, op_len));
                token_active = false;
                token_quoted = false;
                i += op_len;
                continue;
            }
        }

        // A backslash before a newline, outside single quotes, continues the
        // line: the shell removes both before it splits words, so they start
        // no word and add nothing to one.
        if (ch == '\\' and !in_single and i + 1 < command.len and command[i + 1] == '\n') {
            i += 2;
            continue;
        }

        if (!token_active) {
            token_start = i;
            token_active = true;
        }

        if (ch == '\'' and !in_double) {
            in_single = !in_single;
            token_quoted = true;
            i += 1;
            continue;
        }
        if (ch == '"' and !in_single) {
            in_double = !in_double;
            token_quoted = true;
            i += 1;
            continue;
        }
        if (ch == '\\' and !in_single) {
            if (i + 1 >= command.len) return error.MalformedEscape;
            const next = command[i + 1];
            // Inside double quotes, a backslash quotes only `$`, `` ` ``, `"`,
            // and `\`; before a newline it continues the line, handled above.
            // Before any other character the shell keeps it.
            const keeps_backslash = in_double and switch (next) {
                '$', '`', '"', '\\' => false,
                else => true,
            };
            if (keeps_backslash) try value.append(alloc, ch);
            try value.append(alloc, next);
            i += 2;
            continue;
        }

        try value.append(alloc, ch);
        i += 1;
    }

    if (in_single or in_double) return error.UnbalancedQuote;
    if (token_active) try finish_token(alloc, &tokens, &value, command, token_start, command.len, token_quoted);
    return .{ .tokens = try tokens.toOwnedSlice(alloc) };
}

fn finish_token(
    alloc: std.mem.Allocator,
    tokens: *std.ArrayList(ArgvToken),
    value: *std.ArrayList(u8),
    command: []const u8,
    start: usize,
    end: usize,
    quoted: bool,
) !void {
    const owned = try alloc.dupe(u8, value.items);
    value.clearRetainingCapacity();
    errdefer alloc.free(owned);
    try tokens.append(alloc, .{
        .raw = command[start..end],
        .value = owned,
        .start = start,
        .end = end,
        .quoted = quoted,
    });
}

fn append_operator_token(
    alloc: std.mem.Allocator,
    tokens: *std.ArrayList(ArgvToken),
    command: []const u8,
    start: usize,
    end: usize,
    value: []const u8,
) !void {
    const owned = try alloc.dupe(u8, value);
    errdefer alloc.free(owned);
    try tokens.append(alloc, .{
        .raw = command[start..end],
        .value = owned,
        .start = start,
        .end = end,
    });
}

/// A redirection operator at `start`: how many bytes it spans, with the
/// line continuations between its bytes, and its value without them.
const RedirectionOperator = struct { len: usize, value: []const u8 };

/// The redirection operators, each before any that starts it.
pub const redirection_operators = [_][]const u8{ "&>>", "<<<", "&>", "<<", "<&", "<>", ">>", ">|", ">&", "<", ">" };

fn redirection_operator(input: []const u8, start: usize) ?RedirectionOperator {
    for (redirection_operators) |operator| {
        var at = start;
        for (operator, 0..) |byte, n| {
            // The shell removes each `\` and newline first, so `>\<newline>&` is `>&`.
            if (n > 0) at = skipLineContinuations(input, at);
            if (at >= input.len or input[at] != byte) break;
            at += 1;
        } else return .{ .len = at - start, .value = operator };
    }
    return null;
}

pub fn redirection_kind(value: []const u8) ?RedirectionKind {
    if (std.mem.eql(u8, value, "<")) return .read_path;
    if (std.mem.eql(u8, value, "<>")) return .read_write_path;
    if (std.mem.eql(u8, value, "<<") or std.mem.eql(u8, value, "<<<") or std.mem.eql(u8, value, "<&")) return .unsupported;

    if (std.mem.eql(u8, value, ">") or
        std.mem.eql(u8, value, ">>") or
        std.mem.eql(u8, value, ">|") or
        std.mem.eql(u8, value, "&>") or
        std.mem.eql(u8, value, "&>>") or
        std.mem.eql(u8, value, ">&"))
    {
        return .write_path;
    }
    return null;
}

/// The control operators that end a command in a list or a pipeline.
const list_operators = [_][]const u8{ ";", "|", "||", "&", "&&" };

/// The control operators that `tokenize_argv` gives as tokens of their own,
/// the ones control_operator_len reads: the list operators and the ones
/// that group commands.
pub const control_operators = list_operators ++ [_][]const u8{ "(", ")", "{", "}" };

/// Whether `value` is one of `list_operators`.
pub fn isListOperator(value: []const u8) bool {
    return isOneOf(&list_operators, value);
}

/// Whether `value` is one of `control_operators`.
pub fn isControlOperator(value: []const u8) bool {
    return isOneOf(&control_operators, value);
}

fn isOneOf(operators: []const []const u8, value: []const u8) bool {
    for (operators) |operator| {
        if (std.mem.eql(u8, operator, value)) return true;
    }
    return false;
}

/// The bytes that open a ksh pattern with the `(` right after them, as in
/// `@(a|b)`, `*( )`, or `!()`: bash with extglob reads such a `(` as a
/// pattern's even when only blanks or nothing come before its `)`.
const ksh_pattern_operators = "@?*+!";

/// The bytes after which a new word starts, so a `#` there starts a
/// comment: the shell's blanks and newline, and the bytes of its operators
/// and redirections.
pub const word_delimiters = whitespace ++ ";&|()<>";

/// Whether a `(` opens an array's words, as in `files=(a b)` or
/// `files+=(c)`. The words before the `(` end at `before_end`. A line
/// continuation may come before the `=` or the `+`, and in the name, as the
/// shell reads `files\<newline>+=(c)` as `files+=(c)`. A redirection's
/// target assigns nothing, so the `(` of `> a=(a|b)` or `>|a=(a|b)` opens no
/// array: zsh reads both as a file name pattern, as it reads `>a=(a|b)`.
pub fn opensArrayAt(command: []const u8, before_end: usize) bool {
    var start = endBeforeContinuations(command, before_end);
    if (start == 0 or command[start - 1] != '=') return false;
    start = endBeforeContinuations(command, start - 1);
    if (start > 0 and command[start - 1] == '+') start = endBeforeContinuations(command, start - 1);
    const name_end = start;
    // The name's first byte, which may be no digit: bash and zsh read
    // `1a=(x)` as no assignment.
    var first = start;
    while (start > 0 and (std.ascii.isAlphanumeric(command[start - 1]) or command[start - 1] == '_')) {
        first = start - 1;
        start = endBeforeContinuations(command, start - 1);
    }
    if (start == name_end or std.ascii.isDigit(command[first])) return false;
    if (start == 0) return true;
    // A blank or an operator that a `\` quotes is part of the word, as in
    // `x\ a=(`, so the name starts no word there.
    const delimiter = start - 1;
    if (std.mem.findScalar(u8, whitespace ++ ";&|(", command[delimiter]) == null or escapedAt(command, delimiter)) return false;
    return !startsRedirectionTarget(command, delimiter);
}

/// Whether the word after the byte at `i`, which no `\` quotes, is a
/// redirection's target: the byte is the last of the operator, as the `&`
/// of `>&` or the `|` of `>|`, or one of the blanks after it, as in `> a`.
fn startsRedirectionTarget(command: []const u8, i: usize) bool {
    var last = i;
    while (command[last] == ' ' or command[last] == '\t') {
        last = indexBeforeContinuations(command, last) orelse return false;
        // A quoted blank or operator is a byte of the word before.
        if (escapedAt(command, last)) return false;
    }
    return switch (command[last]) {
        '<', '>' => true,
        '&' => followsAngle(command, last, "<>"),
        '|' => followsAngle(command, last, ">"),
        // The `-` of `<<-`. After `<` or `<<<` the `-` is the target, so
        // `<<<- a=(1)` assigns an array, as bash and zsh read it.
        '-' => lessThansBefore(command, last) == 2,
        else => false,
    };
}

/// How many `<` that no `\` quotes come right before `i`, past line
/// continuations.
fn lessThansBefore(command: []const u8, i: usize) usize {
    var count: usize = 0;
    var at = i;
    while (indexBeforeContinuations(command, at)) |before| {
        if (command[before] != '<' or escapedAt(command, before)) break;
        count += 1;
        at = before;
    }
    return count;
}

/// Whether the byte before `i`, past line continuations, is one of
/// `angles` that no `\` quotes.
fn followsAngle(input: []const u8, i: usize, angles: []const u8) bool {
    const at = indexBeforeContinuations(input, i) orelse return false;
    return std.mem.findScalar(u8, angles, input[at]) != null and !escapedAt(input, at);
}

/// How many bytes the control operator at `start` spans: `||` and `&&` can
/// have line continuations between their two bytes. Null for other bytes.
fn control_operator_len(input: []const u8, start: usize) ?usize {
    return switch (input[start]) {
        ';', '(', ')', '{', '}' => 1,
        '|', '&' => blk: {
            const next = skipLineContinuations(input, start + 1);
            break :blk if (next < input.len and input[next] == input[start]) next + 1 - start else 1;
        },
        else => null,
    };
}

/// The value of the control operator at `start` that spans `len` bytes,
/// without the line continuations inside it.
fn control_operator_value(input: []const u8, start: usize, len: usize) []const u8 {
    if (len == 1) return input[start .. start + 1];
    return if (input[start] == '|') "||" else "&&";
}

pub fn is_safe_env_assignment(token: []const u8) bool {
    const eq = std.mem.findScalar(u8, token, '=') orelse return false;
    if (eq == 0) return false;
    return is_safe_env_name(token[0..eq]);
}

fn is_safe_env_name(name: []const u8) bool {
    return std.mem.eql(u8, name, "CI") or
        std.mem.eql(u8, name, "NODE_ENV") or
        std.mem.eql(u8, name, "BUN_ENV") or
        std.mem.eql(u8, name, "DENO_ENV") or
        std.mem.eql(u8, name, "PYTHONUNBUFFERED") or
        std.mem.eql(u8, name, "PYTHONWARNINGS") or
        std.mem.eql(u8, name, "RUST_LOG") or
        std.mem.eql(u8, name, "RUST_BACKTRACE") or
        std.mem.eql(u8, name, "TERM") or
        std.mem.eql(u8, name, "COLORTERM") or
        std.mem.eql(u8, name, "NO_COLOR") or
        std.mem.eql(u8, name, "FORCE_COLOR") or
        std.mem.eql(u8, name, "CLICOLOR") or
        std.mem.eql(u8, name, "CLICOLOR_FORCE") or
        std.mem.eql(u8, name, "LANG") or
        std.mem.eql(u8, name, "LC_ALL") or
        std.mem.eql(u8, name, "LC_CTYPE") or
        std.mem.eql(u8, name, "LC_MESSAGES") or
        std.mem.eql(u8, name, "TZ") or
        std.mem.eql(u8, name, "CC") or
        std.mem.eql(u8, name, "CXX") or
        std.mem.eql(u8, name, "AR") or
        std.mem.eql(u8, name, "AS") or
        std.mem.eql(u8, name, "LD") or
        std.mem.eql(u8, name, "CFLAGS") or
        std.mem.eql(u8, name, "CXXFLAGS") or
        std.mem.eql(u8, name, "CPPFLAGS") or
        std.mem.eql(u8, name, "LDFLAGS") or
        std.mem.eql(u8, name, "MAKEFLAGS") or
        std.mem.eql(u8, name, "CMAKE_BUILD_TYPE");
}

/// `word` as a POSIX shell reads it back as that one word: bare when it is
/// not empty and every byte is a letter, a digit, or one of `._/-`, and in
/// single quotes otherwise, with each `'` written as `'\''`. A word that
/// starts with `-` is still read as an option by the command it is passed
/// to. The caller owns the result.
pub fn quoteWord(alloc: std.mem.Allocator, word: []const u8) std.mem.Allocator.Error![]u8 {
    const bare = word.len > 0 and for (word) |byte| {
        if (!std.ascii.isAlphanumeric(byte) and std.mem.findScalar(u8, "._/-", byte) == null) break false;
    } else true;
    if (bare) return alloc.dupe(u8, word);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    try out.append(alloc, '\'');
    for (word) |byte| {
        if (byte == '\'') try out.appendSlice(alloc, "'\\''") else try out.append(alloc, byte);
    }
    try out.append(alloc, '\'');
    return out.toOwnedSlice(alloc);
}

fn check_input(input: []const u8) LexError!void {
    if (std.mem.findScalar(u8, input, 0) != null) return error.EmbeddedNul;
    if (!std.unicode.utf8ValidateSlice(input)) return error.InvalidUtf8;
}

/// Whether `ch` is one of the shell's blanks or a newline, which end a word.
pub fn is_whitespace(ch: u8) bool {
    return std.mem.findScalar(u8, whitespace, ch) != null;
}
