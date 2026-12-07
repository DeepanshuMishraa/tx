const std = @import("std");
const lex = @import("command_lex.zig");

const is_whitespace = lex.is_whitespace;

/// The operators that end a top-level word and the command in it. A
/// redirection, `<` or `>`, also ends a word, but it does not change which
/// command runs, so `word_end` keeps it in the word: `CI=a>out rm` still names `rm`.
const control_operators = ";&|()";

/// What the bytes read so far leave of a redirection operator: none, or one
/// that waits for its target word. Only bytes read on their own count; a
/// quote, an escape, or a substitution starts the target.
const Redirection = enum {
    none,
    /// A `<` that can still join `<`, `&`, or `>`, as in `<<EOF`, `<&0`, or `<>f`.
    lt,
    /// `<<`, which can still join `<` or `-`, as in `<<<word` or `<<-EOF`.
    lt_lt,
    /// A `>` that can still join `>`, `&`, or `|`, as in `>>f`, `>&2`, or `>|f`.
    gt,
    /// The `&` of `&>`.
    amp,
    /// `&>`, which can still join `>`, as in `&>>f`.
    amp_gt,
    /// A whole operator that joins no more bytes, such as `>>`, `>&`, or `<<<`.
    operator,

    /// Whether the `&` or `|` at `i` is part of a redirection, and so ends no
    /// command: the second byte of `>&`, `<&`, or `>|`, or the first of `&>`.
    /// An operator that already has its two bytes joins nothing, so the
    /// second `&` of `>&&>out` ends the command.
    fn joins(self: Redirection, input: []const u8, i: usize) bool {
        return switch (input[i]) {
            '|' => self == .gt,
            '&' => self == .gt or self == .lt or (self == .none and lex.byteAfterContinuations(input, i + 1) == '>'),
            else => false,
        };
    }

    /// The state after the `&` or `|` at which `joins` is true.
    fn afterJoin(self: Redirection) Redirection {
        return if (self == .none) .amp else .operator;
    }

    /// Whether the byte `ch` is the `>` of `&>`, `&>>`, or `<>`, so a `(`
    /// right after it opens no `>( )`: sh, bash, and zsh reject `&>(cat)`,
    /// `&>>(cat)`, and `<>(cat)`. zsh reads `>>(cat)` and `<<(cat)` as a
    /// `>` or `<` and a process substitution, so those stay one.
    fn takesGreaterThan(self: Redirection, ch: u8) bool {
        return ch == '>' and (self == .amp or self == .amp_gt or self == .lt);
    }

    /// The state after the byte `ch`, read on its own and joining no
    /// redirection as `&` or `|`. Null when `ch` is a `<` or `>` that no
    /// operator takes, as in `>&>`, `>>>`, or `><`, which the shell rejects.
    fn after(self: Redirection, ch: u8) ?Redirection {
        return switch (ch) {
            '<' => switch (self) {
                .none => .lt,
                .lt => .lt_lt,
                .lt_lt => .operator,
                else => null,
            },
            '>' => switch (self) {
                .none => .gt,
                .amp => .amp_gt,
                .lt, .gt, .amp_gt => .operator,
                else => null,
            },
            // `<<-` strips leading tabs from its here-document, so the `-` is
            // part of the operator and the word after it is the delimiter.
            '-' => if (self == .lt_lt) .operator else .none,
            // A blank ends the operator, as in `> >out`, which joins nothing,
            // and the operator still waits for its target word after it.
            ' ', '\t' => if (self == .none) .none else .operator,
            else => .none,
        };
    }
};

/// Whether the backslash at `i` is followed by a newline: the shell removes
/// both before it reads words, so they join two lines into one.
fn joinsLines(input: []const u8, i: usize) bool {
    return i + 1 < input.len and input[i] == '\\' and input[i + 1] == '\n';
}

pub const Token = struct {
    text: []const u8,
    start: usize,
    end: usize,
};

fn command_hides_base_token(token: []const u8) bool {
    return is_shell_command(token) or
        is_delegating_command(token) or
        is_privilege_prefix(token);
}

fn is_shell_command(token: []const u8) bool {
    return std.mem.eql(u8, token, "sh") or
        std.mem.eql(u8, token, "bash") or
        std.mem.eql(u8, token, "zsh") or
        std.mem.eql(u8, token, "dash") or
        std.mem.eql(u8, token, "ksh") or
        std.mem.eql(u8, token, "csh") or
        std.mem.eql(u8, token, "tcsh") or
        std.mem.eql(u8, token, "fish") or
        std.mem.eql(u8, token, "cmd") or
        std.mem.eql(u8, token, "powershell") or
        std.mem.eql(u8, token, "pwsh");
}

fn is_delegating_command(token: []const u8) bool {
    return std.mem.eql(u8, token, "env") or
        std.mem.eql(u8, token, "xargs") or
        std.mem.eql(u8, token, "nice") or
        std.mem.eql(u8, token, "stdbuf") or
        std.mem.eql(u8, token, "unbuffer") or
        std.mem.eql(u8, token, "nohup") or
        std.mem.eql(u8, token, "timeout") or
        std.mem.eql(u8, token, "time");
}

fn is_privilege_prefix(token: []const u8) bool {
    return std.mem.eql(u8, token, "sudo") or
        std.mem.eql(u8, token, "doas") or
        std.mem.eql(u8, token, "su");
}

fn is_safe_env_command(token: []const u8) bool {
    return std.mem.eql(u8, token, "env");
}

fn is_safe_priority_prefix(token: []const u8) bool {
    return std.mem.eql(u8, token, "nice");
}

fn is_safe_stdio_prefix(token: []const u8) bool {
    return std.mem.eql(u8, token, "stdbuf");
}

fn is_safe_passthrough_prefix(token: []const u8) bool {
    return std.mem.eql(u8, token, "unbuffer") or
        std.mem.eql(u8, token, "nohup") or
        std.mem.eql(u8, token, "time");
}

fn is_safe_timeout_prefix(token: []const u8) bool {
    return std.mem.eql(u8, token, "timeout");
}

/// Returns the first non-env command token when it is safe to identify.
/// Each word is read as the shell reads it, past the redirections before it
/// and without the ones in it, so `>/dev/null grep foo`,
/// `CI=1 >/dev/null grep foo`, and `CI=1 grep>/dev/null foo` run `grep`.
pub fn base_command_token(command: []const u8) ?[]const u8 {
    if (std.mem.findScalar(u8, command, '\n') != null) return null;

    var cursor: usize = 0;
    while (true) {
        const token = nextArgument(command, cursor, .word) orelse return null;
        if (token.text.len == 0) return null;
        if (is_env_assignment(token.text)) {
            if (!is_safe_env_assignment(token.text)) return null;
            cursor = token.end;
            continue;
        }

        if (command_hides_base_token(token.text)) return null;
        if (!is_accepted_command_identifier(token.text)) return null;
        return token.text;
    }
}

/// How a shell reads two or more digits right before `<` or `>`, as the `10`
/// of `10>out`: dash, `/bin/sh` on Linux, and zsh read a word, and bash reads
/// the file descriptor that the redirection opens.
pub const RedirectDigits = enum { word, descriptor };

/// Returns the command tail after peeling only safe analysis prefixes, as
/// dash and zsh read them.
pub fn analysis_command_tail(command: []const u8) []const u8 {
    return analysisCommandTailAs(command, .word);
}

/// Returns the command tail after peeling only safe analysis prefixes, as
/// bash reads them: `nice -n 5 10>/dev/null rm` runs `rm` in bash, and
/// `nice -n 10>/dev/null rm` runs it in dash and zsh.
pub fn bashAnalysisCommandTail(command: []const u8) []const u8 {
    return analysisCommandTailAs(command, .descriptor);
}

fn analysisCommandTailAs(command: []const u8, digits: RedirectDigits) []const u8 {
    // What the tail is when the loop refuses a word: the command as written,
    // or, past a line whose prefixes the loop peeled, the lines after it.
    var original = command;
    var cursor = skip_whitespace(command, 0);
    var peeled = false;

    // A skipped word that ends at a control operator, as in
    // `CI=a;rm -rf /tmp/x`, leaves the cursor on it, so the tail starts
    // there, `;rm -rf /tmp/x`, and the analysis splits it at its operators.
    // Each word is read as the shell reads it, past the redirections before
    // it, so `>/dev/null nohup rm` and `nohup>/dev/null rm` run `rm`.
    while (true) {
        // A word that never closes, or one that opens a here-document, as
        // `CI=1<<EOF` does, whose body is no command, keeps the command.
        const token = nextArgument(command, cursor, digits) orelse return original;
        // The end, a control operator, or a comment ends the command's words.
        if (token.text.len == 0) {
            if (token.start >= command.len) break;
            // A newline ends the command, also after a comment, so the next
            // line starts a command of its own: the loop reads its prefixes
            // from the start, and a word there that it refuses gives that
            // line and the ones after it. A line with no program, as
            // `>/dev/null` or `CI=1 # quiet`, runs none, so it is no part of
            // the tail.
            if (nextLineStart(command, token.start)) |line| {
                original = command[line..];
                cursor = skip_whitespace(command, line);
                peeled = false;
                continue;
            }
            return command[token.start..];
        }
        // A prefix's name may hold a line continuation, as the shell reads
        // `no\<newline>hup` as `nohup`.
        var name_buffer: [16]u8 = undefined;
        const name = joinedWord(token.text, &name_buffer);
        // A line continuation may split the name, as the shell reads
        // `NODE\<newline>_ENV=test` as `NODE_ENV=test`, also where a `$`
        // keeps the policy from joining the lines first. The redirections
        // after the assignment go with it, as in `CI=1 > out rm`.
        if (startsAssignment(command[token.start..])) {
            const assignment = command[token.start..token.end];
            if (!isSafeEnvArgument(assignment)) return original;
            cursor = programStart(command, token.end, digits) orelse return original;
            peeled = true;
            continue;
        }

        // A newline ends env's arguments, as it ends the command, and a word
        // that holds a here-document is refused. The redirections after the
        // assignment go with it, as in `env CI=1 > out rm`.
        if (is_safe_env_command(name)) {
            const env_arg = nextArgument(command, token.end, digits) orelse return original;
            if (!isSafeEnvArgument(env_arg.text)) return original;
            cursor = programStart(command, env_arg.end, digits) orelse return original;
            peeled = true;
            continue;
        }

        if (is_safe_priority_prefix(name)) {
            cursor = skip_nice_args(command, token.end, digits) orelse return original;
            peeled = true;
            continue;
        }
        if (is_safe_stdio_prefix(name)) {
            cursor = skip_stdbuf_args(command, token.end, digits) orelse return original;
            peeled = true;
            continue;
        }
        // The redirections after the prefix go with it, as in
        // `nohup >/dev/null rm`.
        if (is_safe_passthrough_prefix(name)) {
            cursor = programStart(command, token.end, digits) orelse return original;
            peeled = true;
            continue;
        }
        // A newline ends timeout's arguments too: `timeout` on a line of its
        // own runs no command, and `5 rm` on the next line runs `5`. The
        // redirections after the duration go with it, as in
        // `timeout 5 > out rm`.
        if (is_safe_timeout_prefix(name)) {
            const duration = nextArgument(command, token.end, digits) orelse return original;
            if (!is_timeout_duration(duration.text)) return original;
            cursor = programStart(command, duration.end, digits) orelse return original;
            peeled = true;
            continue;
        }

        return command[token.start..];
    }

    return if (peeled) command[cursor..] else original;
}

/// Where the next line starts when a command's words end at `at`, at a
/// newline or at a comment that runs to one. Null when the command ends
/// another way, at a control operator or at the end of the text.
fn nextLineStart(command: []const u8, at: usize) ?usize {
    const newline = switch (command[at]) {
        '\n' => at,
        '#' => std.mem.findScalarPos(u8, command, at, '\n') orelse return null,
        else => return null,
    };
    return newline + 1;
}

fn skip_whitespace(input: []const u8, start: usize) usize {
    var cursor = start;
    while (cursor < input.len and is_whitespace(input[cursor])) : (cursor += 1) {}
    return cursor;
}

/// Where the shell word that starts at `start` ends, reading quotes,
/// backslash escapes, and `$(...)`, `${...}`, and backquoted substitutions
/// as the shell does, or null when one is never closed or the input ends in
/// a backslash. The word ends at a blank or at an unquoted control operator
/// (`control_operators`), but not at the `&` or `|` of a redirection such as
/// `>&2` or `>|out` (`Redirection`), and not at the blanks after a
/// redirection that waits for its target: the target is part of the word, so
/// the word of `CI=a> out rm` is `CI=a> out`. It is also null when a
/// redirection still waits for its target at a control operator, a comment,
/// or the end, as in `>;`, `>&;`, `<(`, `> #`, or `> `.
fn word_end(input: []const u8, start: usize) ?usize {
    return shellTextEnd(input, start, .word, 0);
}

/// Where the word of a command that starts at `start` ends, read as
/// `word_end` reads it, with two more pieces that bash and zsh read: a
/// `<( )` or `>( )` anywhere in it, also as a redirection's target, as in
/// `--prompt=<(pwd)` or `> >(cat)`, and a `\` at the very end of the input,
/// which the shell keeps as a byte of the word, also as a redirection's
/// target. Null when a piece never closes or a redirection never gets its
/// target, as the `>` of `&>`, `&>>`, or `<>` before a `(`.
pub fn commandWordEnd(input: []const u8, start: usize) ?usize {
    return shellTextEnd(input, start, .command_word, 0);
}

/// What ends the text `shellTextEnd` reads. A `command_word` is a `word`
/// with the pieces that `commandWordEnd` adds. A `pattern` is the text of a
/// ksh pattern or a zsh glob qualifier after its `(`, as in `@(a|b)` or
/// `test(N)`, which its `)` ends.
const ShellText = enum { word, command_word, double_quote, command, parameter, backquote, pattern };

/// How deeply quotes and substitutions may nest before `word_end` gives up.
const max_shell_nesting = 32;

/// Reads shell text from `start` until what ends `text`: whitespace for a
/// word, or the character that closes a quote or substitution, which it
/// reads past. Returns null when the text is never closed.
fn shellTextEnd(input: []const u8, start: usize, text: ShellText, depth: usize) ?usize {
    if (depth > max_shell_nesting) return null;
    // Parentheses inside `$(...)`, as in `$((1 + 2))` or a subshell.
    var parens: usize = 0;
    // Inside `$(...)`, whether the next byte starts a word: only a `#` there
    // starts a comment, which runs to the end of its line and can hide a `)`.
    var word_start = true;
    // Inside `$(...)`, where a comment ended the line before: its `\` joins
    // no line, so a look-back from a `(` stops at its newline.
    var line_start: usize = 0;
    var redirection: Redirection = .none;
    var i = start;
    while (i < input.len) {
        const ch = input[i];
        // Whether the byte before is a word's, so a `(` here can open a pattern.
        var follows_word = false;
        if (text == .command) {
            if (ch == '#' and word_start) {
                i = std.mem.findScalarPos(u8, input, i, '\n') orelse return null;
                line_start = i;
                continue;
            }
            follows_word = !word_start;
            // A line continuation keeps the state. Only the shell's blanks and
            // operators end a word: `\r` is part of one, so `a\r#` starts no comment.
            if (!joinsLines(input, i)) word_start = std.mem.findScalar(u8, lex.word_delimiters, ch) != null;
        }
        // Whether this `&` or `|` is part of a redirection, in a word.
        var joined = false;
        switch (text) {
            .word, .command_word => {
                if (text == .command_word and !redirection.takesGreaterThan(ch)) {
                    if (processSubstitutionOpen(input, i)) |open| {
                        // The substitution is a piece of the word, and it is
                        // the target of a redirection before it.
                        i = shellTextEnd(input, open + 1, .command, depth + 1) orelse return null;
                        redirection = .none;
                        continue;
                    }
                }
                // A redirection still waiting for its target: the shell
                // rejects `>;`, `>&;`, and `>` before a newline, and bash reads
                // `<(` as a process substitution, which this reader does not follow.
                if (ch == '\n') return if (redirection == .none) i else null;
                // A `#` there starts a comment, as in `>#note`, so the target is missing too.
                if (ch == '#' and redirection != .none) return null;
                // Blanks between a redirection and its target, as in
                // `CI=a> out rm`, stay in the word, so `rm` is the program.
                if (is_whitespace(ch) and redirection == .none) return i;
                // A pattern's `(` right after the word's own bytes, as in
                // `CI=@(a|b)` or `test(N)`, is read to its `)`, and the word
                // goes on after it. A `(` that starts the word, an array's,
                // a function's empty `()`, and one that a redirection waits
                // at end the word, as before.
                if (ch == '(' and redirection == .none and lex.endBeforeContinuations(input, i) > start and
                    lex.opensPatternAfterWordAt(input[start..], i - start))
                {
                    i = shellTextEnd(input, i + 1, .pattern, depth + 1) orelse return null;
                    continue;
                }
                if (std.mem.findScalar(u8, control_operators, ch) != null) {
                    joined = redirection.joins(input, i);
                    if (!joined) return if (redirection == .none) i else null;
                }
            },
            .double_quote => if (ch == '"') return i + 1,
            .parameter => if (ch == '}') return i + 1,
            .backquote => if (ch == '`') return i + 1,
            // A `(` in a pattern opens a part of it, as in `@(a|*(b))`.
            .pattern => if (ch == ')') {
                if (parens == 0) return i + 1;
                parens -= 1;
            } else if (ch == '(') {
                parens += 1;
            },
            .command => if (ch == ')') {
                if (parens == 0) return i + 1;
                parens -= 1;
            } else if (ch == '(') {
                // A pattern's `(`, as in `@(a|b)` or `test(N)`, is read to
                // its `)`: a `#` in it or right after it starts no comment,
                // and the word goes on after it.
                if (follows_word and lex.opensPatternAfterWordAt(input[line_start..], i - line_start)) {
                    i = shellTextEnd(input, i + 1, .pattern, depth + 1) orelse return null;
                    word_start = false;
                    continue;
                }
                parens += 1;
            } else if (processSubstitutionOpen(input, i)) |open| {
                // A `<( )` or `>( )` runs a command, read as a `$( )` is,
                // and the word goes on after it, so `<(echo 1)#2` is one word.
                i = shellTextEnd(input, open + 1, .command, depth + 1) orelse return null;
                word_start = false;
                continue;
            },
        }
        if (ch == '\\') {
            // sh, dash, and bash keep a `\` at the very end as a byte of the
            // word, also as a redirection's target, as in `> \`.
            if (i + 1 >= input.len) return if (text == .command_word) i + 1 else null;
            if (!joinsLines(input, i)) redirection = .none;
            i += 2;
            continue;
        }
        // A backquoted command is read as literal text up to its end.
        if (text == .backquote) {
            i += 1;
            continue;
        }
        const end = pieceEnd(input, i, text, depth) orelse return null;
        // Only a word's own bytes form a redirection; inside quotes or a
        // substitution they are text.
        if (text == .word or text == .command_word) redirection = if (end != i + 1)
            .none
        else if (joined)
            redirection.afterJoin()
        else
            (redirection.after(ch) orelse return null);
        i = end;
    }
    // A redirection at the very end has no target, as in `CI=a>`.
    return if ((text == .word or text == .command_word) and redirection == .none) i else null;
}

/// Where the `(` of the process substitution that starts at `i`, `<(` or
/// `>(`, is, or null when none starts there. A line continuation may come
/// between its bytes, as bash reads `<\<newline>(`.
fn processSubstitutionOpen(input: []const u8, i: usize) ?usize {
    if (i >= input.len or (input[i] != '<' and input[i] != '>')) return null;
    const open = lex.skipLineContinuations(input, i + 1);
    return if (open < input.len and input[open] == '(') open else null;
}

/// Where the piece of shell text at `i` ends: a quote or a substitution
/// that starts there, read past its close, or else the one byte at `i`.
/// Returns null when the piece is never closed.
fn pieceEnd(input: []const u8, i: usize, text: ShellText, depth: usize) ?usize {
    const ch = input[i];
    if (ch == '\'' and text != .double_quote) {
        return (std.mem.findScalarPos(u8, input, i + 1, '\'') orelse return null) + 1;
    } else if (ch == '$') {
        // Line continuations go before words are read, so `$\<newline>(` still opens `$(`.
        const opener = lex.skipLineContinuations(input, i + 1);
        const next: u8 = if (opener < input.len) input[opener] else 0;
        if (next == '\'' and text != .double_quote) return ansiCQuoteEnd(input, opener + 1);
        if (next == '(') return shellTextEnd(input, opener + 1, .command, depth + 1);
        if (next == '{') return shellTextEnd(input, opener + 1, .parameter, depth + 1);
        return i + 1;
    } else if (ch == '`') {
        return shellTextEnd(input, i + 1, .backquote, depth + 1);
    } else if (ch == '"') {
        return shellTextEnd(input, i + 1, .double_quote, depth + 1);
    }
    return i + 1;
}

/// Where a `$'...'` quote whose text starts at `start` ends. A backslash
/// escapes the next character, so `\'` does not end it.
fn ansiCQuoteEnd(input: []const u8, start: usize) ?usize {
    var i = start;
    while (i < input.len) : (i += 1) {
        if (input[i] == '\\') {
            i += 1;
        } else if (input[i] == '\'') {
            return i + 1;
        }
    }
    return null;
}

fn is_env_assignment(token: []const u8) bool {
    const eq = std.mem.findScalar(u8, token, '=') orelse return false;
    if (eq == 0) return false;
    return is_env_name(token[0..eq]);
}

fn is_env_name(name: []const u8) bool {
    if (name.len == 0) return false;
    if (!is_ascii_upper(name[0]) and name[0] != '_') return false;
    for (name[1..]) |ch| {
        if (!is_ascii_upper(ch) and !is_ascii_digit(ch) and ch != '_') return false;
    }
    return true;
}

fn is_safe_env_assignment(token: []const u8) bool {
    return lex.is_safe_env_assignment(token);
}

fn is_accepted_command_identifier(token: []const u8) bool {
    if (std.mem.eql(u8, token, "[")) return true;
    if (token.len == 0) return false;

    var saw_letter = false;
    var prev_hyphen = false;
    for (token, 0..) |ch, i| {
        if (is_ascii_lower(ch)) {
            saw_letter = true;
            prev_hyphen = false;
            continue;
        }
        if (is_ascii_digit(ch)) {
            prev_hyphen = false;
            continue;
        }
        if (ch == '-') {
            if (i == 0 or i + 1 == token.len or prev_hyphen) return false;
            prev_hyphen = true;
            continue;
        }
        return false;
    }
    return saw_letter and !prev_hyphen;
}

/// The next argument a program gets after `start`, past blanks, line
/// continuations, and the redirections before it, and where its word starts
/// and ends. A word such as `-o> out` is the argument `-o` and a redirection,
/// and `> out` and `2>&1` are only redirections, so the program never gets
/// them. The text is empty at the end, at a newline, at a comment, or at a
/// control operator, where the command's arguments end. Null when a word is
/// never closed, or when a word it reads holds a here-document, whose body on
/// the lines after it is no command.
fn nextArgument(command: []const u8, start: usize, digits: RedirectDigits) ?struct { text: []const u8, start: usize, end: usize } {
    var cursor = start;
    while (true) {
        const at = skipArgumentBlanks(command, cursor);
        if (at >= command.len or command[at] == '\n' or command[at] == '#') return .{ .text = "", .start = at, .end = at };
        const end = word_end(command, at) orelse return null;
        if (end == at) return .{ .text = "", .start = at, .end = at };
        const word = command[at..end];
        if (opensHereDocument(word)) return null;
        const text = argumentPart(word, digits, .word);
        if (text.len > 0) return .{ .text = text, .start = at, .end = end };
        cursor = end;
    }
}

/// The next argument the program of a command gets after `start`, with its
/// words read as `commandWordEnd` reads them, so a quote or a `<( )` stays in
/// its word, as in `--prompt=<(echo hi)`. A word that is only a redirection,
/// as `&>/dev/null`, `> out`, or `2>&1`, is no argument, and the reader goes
/// past it. Two or more digits before a `<` or `>` are read as `digits`
/// says. Null at the end, at a newline, at a comment, at a control operator,
/// or at a word that never closes.
pub fn nextCommandArgument(command: []const u8, start: usize, digits: RedirectDigits) ?Token {
    var cursor = start;
    while (true) {
        const at = skipArgumentBlanks(command, cursor);
        if (at >= command.len or command[at] == '\n' or command[at] == '#') return null;
        const end = commandWordEnd(command, at) orelse return null;
        if (end == at) return null;
        const text = argumentPart(command[at..end], digits, .command_word);
        if (text.len > 0) return .{ .text = text, .start = at, .end = end };
        cursor = end;
    }
}

/// Past the blanks and line continuations at `start`, but not past a newline,
/// which ends a command.
fn skipArgumentBlanks(command: []const u8, start: usize) usize {
    var at = start;
    while (at < command.len) {
        if (command[at] == ' ' or command[at] == '\t') {
            at += 1;
            continue;
        }
        const next = lex.skipLineContinuations(command, at);
        if (next == at) break;
        at = next;
    }
    return at;
}

/// The part of a shell word before its first redirection, which is all the
/// program gets of it: `-o` of `-o> out`, and nothing of `> out`, `&> out`,
/// or `2>&1`, whose digit names a file descriptor. Two or more digits, as the
/// `10` of `10>out`, are read as `digits` says: dash, `/bin/sh` on Linux, and
/// zsh read the word, so `nice -n 10>out rm -rf x` runs `rm` there, and bash
/// reads a file descriptor. A `<` or `>` after a `\` or in a quote or substitution,
/// read as `word_end` reads them, is part of the argument, and a line
/// continuation is no byte of it, as in `2\<newline>> out`. In a word that
/// `commandWordEnd` read, `text` is `command_word`, and a `<( )` or `>( )` is
/// part of the argument too, as in `a<(pwd)`. A pattern's `(`, read as
/// `word_end` reads it, holds its `<`, `>`, and `&>`, as bash with extglob
/// passes `@(a|b>out)` as one argument.
fn argumentPart(word: []const u8, digits: RedirectDigits, text: ShellText) []const u8 {
    var i: usize = 0;
    while (i < word.len) {
        switch (word[i]) {
            '\\' => {
                i += 2;
                continue;
            },
            '(' => if (lex.endBeforeContinuations(word, i) > 0 and lex.opensPatternAfterWordAt(word, i)) {
                i = shellTextEnd(word, i + 1, .pattern, 1) orelse return word;
                continue;
            },
            '<', '>' => {
                if (text == .command_word) {
                    if (processSubstitutionOpen(word, i)) |open| {
                        i = shellTextEnd(word, open + 1, .command, 1) orelse return word;
                        continue;
                    }
                }
                return if (isRedirectionPrefix(word[0..i], digits)) "" else word[0..i];
            },
            '&' => if (lex.byteAfterContinuations(word, i + 1) == '>') return word[0..i],
            else => {},
        }
        i = pieceEnd(word, i, .word, 0) orelse return word;
    }
    return word;
}

/// Whether `command` opens a here-document outside quotes, substitutions,
/// and comments, with an unquoted `<<` or `<<-`. A here-string, `<<<`, opens
/// none. Quotes, `$'...'`, and substitutions are read as `word_end` reads
/// them, so a `<<` after a quote that one holds, as in `"$(echo '"')"<<EOF`,
/// is found where it is. A `#` that starts a word starts a comment that
/// runs to its newline, so `grep foo # <<bar` opens none, and the `'` of
/// `# don't` hides no `<<` on the next line. It reads one word, such as
/// `CI=1<<EOF`, as well as a whole command.
pub fn opensHereDocument(command: []const u8) bool {
    var word_start = true;
    // Where a comment ended the line before: its `\` joins no line, so a
    // look-back from a `(` stops at its newline.
    var line_start: usize = 0;
    var i: usize = 0;
    while (i < command.len) {
        const ch = command[i];
        if (ch == '\\') {
            // A line continuation joins the word around it.
            if (!joinsLines(command, i)) word_start = false;
            i += 2;
            continue;
        }
        if (ch == '#' and word_start) {
            i = std.mem.findScalarPos(u8, command, i, '\n') orelse return false;
            line_start = i;
            continue;
        }
        if (ch == '<') {
            const second = lex.skipLineContinuations(command, i + 1);
            if (second < command.len and command[second] == '<') {
                const third = lex.skipLineContinuations(command, second + 1);
                if (third >= command.len or command[third] != '<') return true;
                i = third + 1;
                word_start = true;
                continue;
            }
        }
        // A `<( )` or `>( )` is read as a `$( )` is, and the word goes on
        // after it, so the `#` of `<(echo 1)#2` starts no comment.
        if (processSubstitutionOpen(command, i)) |open| {
            i = shellTextEnd(command, open + 1, .command, 0) orelse return false;
            word_start = false;
            continue;
        }
        // A pattern's `(`, as in `@(a|b)`, is read to its `)`, and the word
        // goes on after it, so the `#` of `@(a|b)#2 <<EOF` hides no `<<`.
        if (ch == '(' and !word_start and lex.opensPatternAfterWordAt(command[line_start..], i - line_start)) {
            i = shellTextEnd(command, i + 1, .pattern, 0) orelse return false;
            word_start = false;
            continue;
        }
        const end = pieceEnd(command, i, .word, 0) orelse return false;
        word_start = end == i + 1 and std.mem.findScalar(u8, lex.word_delimiters, ch) != null;
        i = end;
    }
    return false;
}

/// Whether `text`, with its line continuations taken out, names no argument
/// before a `<` or `>`: it is empty, or one digit, which every shell reads as
/// a file descriptor, or more digits, which bash reads as one too, but dash
/// and zsh read as a word.
fn isRedirectionPrefix(text: []const u8, digits: RedirectDigits) bool {
    var bytes: JoinedBytes = .{ .text = text };
    const first = bytes.next() orelse return true;
    if (!is_ascii_digit(first)) return false;
    return switch (digits) {
        .word => bytes.next() == null,
        .descriptor => while (bytes.next()) |byte| {
            if (!is_ascii_digit(byte)) break false;
        } else true,
    };
}

/// The bytes of `text` with its line continuations taken out, as the shell
/// reads a word.
const JoinedBytes = struct {
    text: []const u8,
    at: usize = 0,

    fn next(self: *JoinedBytes) ?u8 {
        self.at = lex.skipLineContinuations(self.text, self.at);
        if (self.at >= self.text.len) return null;
        self.at += 1;
        return self.text[self.at - 1];
    }

    /// Whether no byte is left, past the line continuations at the end.
    fn atEnd(self: *const JoinedBytes) bool {
        return lex.skipLineContinuations(self.text, self.at) >= self.text.len;
    }
};

/// `text` with its line continuations taken out, in `buffer`, as the shell
/// reads the `no\<newline>hup` of a prefix as `nohup` and the
/// `-\<newline>-hard` of an option as `--hard`. `text` itself when it holds
/// none or is longer than `buffer`, so a caller gives a buffer longer than
/// every name it compares the word with.
pub fn joinedWord(text: []const u8, buffer: []u8) []const u8 {
    if (std.mem.findScalar(u8, text, '\\') == null) return text;
    var bytes: JoinedBytes = .{ .text = text };
    var len: usize = 0;
    while (bytes.next()) |byte| {
        if (len == buffer.len) return text;
        buffer[len] = byte;
        len += 1;
    }
    return buffer[0..len];
}

/// Whether `text`, with its line continuations taken out, is `want`.
fn joinedEql(text: []const u8, want: []const u8) bool {
    var bytes: JoinedBytes = .{ .text = text };
    for (want) |byte| {
        if ((bytes.next() orelse return false) != byte) return false;
    }
    return bytes.next() == null;
}

/// Where `nice`'s own arguments, `-n N` or `-N`, end after `start`. They are
/// read as the arguments nice gets, so a quoted space stays in one, a word
/// ends at a control operator or a newline, and a redirection is none: in
/// `nice -n > out rm`, `rm` is the value of `-n`. When `-n` has no value
/// before an operator, a newline, or a comment, nice fails there and the
/// command after it runs, so the arguments end there. The redirections after
/// the arguments go with them, as in `nice -n 5 > out; rm`, up to the
/// program or to what ends the command. Null when a word is never closed or
/// holds a here-document.
fn skip_nice_args(command: []const u8, start: usize, digits: RedirectDigits) ?usize {
    var cursor = start;
    const first = nextArgument(command, start, digits) orelse return null;
    if (joinedEql(first.text, "-n")) {
        const value = nextArgument(command, first.end, digits) orelse return null;
        if (value.text.len == 0) return if (value.end >= command.len) start else value.end;
        cursor = value.end;
    } else {
        var bytes: JoinedBytes = .{ .text = first.text };
        if (bytes.next() == '-') {
            if (bytes.next()) |second| {
                if (is_ascii_digit(second)) cursor = first.end;
            }
        }
    }
    return programStart(command, cursor, digits);
}

/// Where the program starts after a wrapper's own arguments end at `cursor`:
/// past the redirections after them, or where an operator, a newline, or a
/// comment ends the command. Null when a word is never closed or holds a
/// here-document.
fn programStart(command: []const u8, cursor: usize, digits: RedirectDigits) ?usize {
    const program = nextArgument(command, cursor, digits) orelse return null;
    return if (program.text.len == 0 and program.start >= command.len) cursor else program.start;
}

/// Whether env's argument `text`, with its line continuations taken out, as
/// the shell reads the `C\<newline>I=1` of `env C\<newline>I=1`, sets a
/// variable that is safe to set: its name, up to the first `=`, passes
/// `is_env_assignment` and `is_safe_env_assignment`. A name too long for
/// the buffer is none of the safe ones.
fn isSafeEnvArgument(text: []const u8) bool {
    var assignment: [64]u8 = undefined;
    var len: usize = 0;
    var bytes: JoinedBytes = .{ .text = text };
    while (bytes.next()) |byte| {
        if (len == assignment.len) return false;
        assignment[len] = byte;
        len += 1;
        if (byte == '=') return is_env_assignment(assignment[0..len]) and is_safe_env_assignment(assignment[0..len]);
    }
    return false;
}

/// Whether `text` starts with a variable's name and `=`, with its line
/// continuations taken out, as the shell reads `NODE\<newline>_ENV=test`.
/// The name is read as `is_env_name` reads one: an uppercase letter or `_`,
/// then uppercase letters, digits, and `_`.
pub fn startsAssignment(text: []const u8) bool {
    var bytes: JoinedBytes = .{ .text = text };
    const first = bytes.next() orelse return false;
    if (!is_ascii_upper(first) and first != '_') return false;
    while (bytes.next()) |byte| {
        if (byte == '=') return true;
        if (!is_ascii_upper(byte) and !is_ascii_digit(byte) and byte != '_') return false;
    }
    return false;
}

/// Where `stdbuf`'s own arguments, the ones that start with `-`, end after
/// `start`. `-i`, `-o`, and `-e` without a mode of their own take the next
/// argument as it, so in `stdbuf -o> out rm`, `rm` is the mode. The
/// redirections after the last option go with it, up to the program or to
/// the operator, newline, or comment that ends the command. Null when a word
/// is never closed or holds a here-document.
fn skip_stdbuf_args(command: []const u8, start: usize, digits: RedirectDigits) ?usize {
    var cursor = start;
    while (true) {
        const option = nextArgument(command, cursor, digits) orelse return null;
        if (option.text.len == 0) return if (option.start >= command.len) cursor else option.start;
        // The program starts here, after any redirections before it.
        var bytes: JoinedBytes = .{ .text = option.text };
        if (bytes.next() != '-') return option.start;
        cursor = option.end;
        if (stdbufOptionTakesMode(option.text)) cursor = (nextArgument(command, cursor, digits) orelse return null).end;
    }
}

/// Whether a `stdbuf` option names no mode itself, so the next argument is it.
fn stdbufOptionTakesMode(option: []const u8) bool {
    for ([_][]const u8{ "-i", "-o", "-e", "--input", "--output", "--error" }) |name| {
        if (joinedEql(option, name)) return true;
    }
    return false;
}

/// Whether `token`, with its line continuations taken out, as the shell reads
/// the `1\<newline>0` of `timeout 1\<newline>0`, is a duration: digits, one
/// `.` before the last byte, and a unit of `s`, `m`, `h`, or `d` at the end.
fn is_timeout_duration(token: []const u8) bool {
    var bytes: JoinedBytes = .{ .text = token };
    const first = bytes.next() orelse return false;
    if (!is_ascii_digit(first)) return false;
    var saw_dot = false;
    while (bytes.next()) |ch| {
        if (is_ascii_digit(ch)) continue;
        const last = bytes.atEnd();
        if (ch == '.' and !saw_dot and !last) {
            saw_dot = true;
            continue;
        }
        return last and (ch == 's' or ch == 'm' or ch == 'h' or ch == 'd');
    }
    return true;
}

fn is_ascii_lower(ch: u8) bool {
    return ch >= 'a' and ch <= 'z';
}

fn is_ascii_upper(ch: u8) bool {
    return ch >= 'A' and ch <= 'Z';
}

fn is_ascii_digit(ch: u8) bool {
    return ch >= '0' and ch <= '9';
}
