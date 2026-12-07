//! Chooses how a table fits a width, and the column widths of a grid: a boxed
//! grid when every column can keep its words whole inside the frame, then a
//! borderless grid, then cards. It reads only its arguments, so the same table
//! and width always give the same layout.
const std = @import("std");
const display_width = @import("../../core/shared/display_width.zig");

/// A word up to this many cells is never split: no column's kept word is
/// capped below it, and a path, URL, or hash column keeps at least this many
/// cells. A longer token may break at its marks, then anywhere.
pub const whole_word_cells: usize = 16;

/// A column never gets fewer cells than this unless its widest cell is
/// narrower, so one row of a cell shows at least this much of a token
/// (`text_utils.min_secret_cell_piece_bytes` relies on it).
pub const min_column_cells: usize = 3;

/// A token at least this many cells wide reads as a path, URL, or hash.
const long_token_cells: usize = 20;

/// Marks a word may break after, so `src/ui/`, `github-`, `not_`, and `a,`
/// end a line instead of a cut inside a name.
pub const token_break_marks = "/-_,";

/// Marks that stay with the word they close instead of starting a line alone.
pub const closing_punctuation = ",.;:)]}!?";

pub const Layout = enum {
    /// `│ a │ b │` inside a frame.
    boxed,
    /// Columns two cells apart, with a rule under the header.
    borderless,
    /// Each row as `Label: value` fields.
    cards,
};

pub const Column = struct {
    /// Width of the widest cell on one line.
    natural: usize = 0,
    /// Width of the widest run between spaces.
    word: usize = 0,
    /// Width of the widest run that may not break (`longestPiece`).
    piece: usize = 0,
    /// Words in body cells, and how many of them are at least `long_token_cells` wide.
    body_words: usize = 0,
    long_words: usize = 0,

    pub fn addCell(column: *Column, cell: []const u8, is_body: bool) void {
        const words = cellWords(cell);
        column.natural = @max(column.natural, display_width.visibleWidthIgnoringAnsi(cell));
        column.word = @max(column.word, words.longest);
        column.piece = @max(column.piece, words.longest_piece);
        if (is_body) {
            column.body_words += words.count;
            column.long_words += words.long;
        }
    }

    /// The narrowest width that keeps every piece up to `whole_word_cells`
    /// whole, and never below `min_column_cells` unless the column is narrower.
    pub fn need(column: Column) usize {
        const kept = @max(@min(column.piece, whole_word_cells), min_column_cells);
        return @min(kept, column.natural);
    }

    /// Paths, URLs, and hashes make up at least half of the body words.
    fn tokenHeavy(column: Column) bool {
        return column.long_words > 0 and column.long_words * 2 >= column.body_words;
    }
};

/// Cells between two columns of a borderless grid. `/trace` finds the pieces of
/// a secret that a column wraps by splitting a row at every gap of
/// `text_utils.column_gap_spaces` or more spaces, so this gap is at least that.
pub const borderless_gap_cells: usize = 2;

/// Cells the boxed frame takes around `count` columns: `│ ` before each, and
/// ` │` after the last, so three per column and one more.
fn boxedFrameCells(count: usize) usize {
    return count * 3 + 1;
}

/// Cells between `count` borderless columns.
fn borderlessGapCells(count: usize) usize {
    return borderless_gap_cells * (count -| 1);
}

/// The first layout that keeps every column at its need within `cols`. Fills
/// `widths` for a grid; for cards it leaves `widths` unspecified.
pub fn choose(columns: []const Column, cols: usize, widths: []usize) Layout {
    std.debug.assert(columns.len > 0 and columns.len == widths.len);
    if (fitWidths(columns, cols, boxedFrameCells(columns.len), widths)) return .boxed;
    if (fitWidths(columns, cols, borderlessGapCells(columns.len), widths)) return .borderless;
    return .cards;
}

/// Marks a column whose width is still being chosen.
const column_open = std.math.maxInt(usize);

/// Fractional bits of the shared scale applied to natural widths.
const scale_bits = 16;

/// Chooses widths that fill `cols - frame`, each between the column's need
/// and its natural width. Token-heavy columns settle first at their longest
/// token, up to an even share and never below `whole_word_cells`, and prose
/// wraps around them. Columns that fit within an even share keep their natural
/// width. The rest grow by one shared factor of their natural width, keeping
/// their longest word whole up to an even share of the open width. Returns
/// false when the needs do not fit.
fn fitWidths(columns: []const Column, cols: usize, frame: usize, widths: []usize) bool {
    if (cols <= frame) return false;
    const available = cols - frame;

    var natural_total: usize = 0;
    var need_total: usize = 0;
    for (columns, widths) |column, *width| {
        width.* = column.natural;
        natural_total += column.natural;
        need_total += column.need();
    }
    if (natural_total <= available) return true;
    if (need_total > available) return false;

    @memset(widths, column_open);
    var open: OpenColumns = .{ .count = columns.len, .need_total = need_total };
    const heavy_settled = settleTokenHeavyColumns(columns, available, widths, &open);
    settleColumnsWithinShare(columns, available, widths, &open);
    const word_cap = @max(whole_word_cells, (available - open.settled_total) / @max(open.count, 1));

    var word_total = open.settled_total;
    for (columns, widths) |column, width| {
        if (width == column_open) word_total += columnSpan(column, false, word_cap).base;
    }
    const break_words = word_total > available;

    // At `low` the open columns fit, and at `high` each reaches its target,
    // which overflows `available`, so the answer is lower.
    var low: u64 = 0;
    var high: u64 = (@as(u64, available) + 1) << scale_bits;
    while (high - low > 1) {
        const middle = low + (high - low) / 2;
        if (open.settled_total + openColumnsWidth(columns, widths, break_words, middle, word_cap) <= available) {
            low = middle;
        } else {
            high = middle;
        }
    }
    var assigned = open.settled_total;
    for (columns, widths) |column, *width| {
        if (width.* != column_open) continue;
        width.* = scaledColumnWidth(column, break_words, low, word_cap);
        assigned += width.*;
    }
    // Settled columns sit at their natural or kept token width, and the open
    // targets sum above `available`, so each pass finds room.
    while (assigned < available) {
        const before = assigned;
        for (columns, widths) |column, *width| {
            if (assigned == available) break;
            if (heavy_settled and column.tokenHeavy()) continue;
            if (width.* >= columnSpan(column, break_words, word_cap).target) continue;
            width.* += 1;
            assigned += 1;
        }
        if (assigned == before) break;
    }
    return true;
}

/// What the columns still being chosen hold, as settling takes some away.
const OpenColumns = struct {
    count: usize,
    need_total: usize,
    settled_total: usize = 0,

    /// Whether settling a column at `width` leaves room for the needs of the
    /// other open columns.
    fn canSettle(open: OpenColumns, available: usize, column: Column, width: usize) bool {
        return open.settled_total + width + (open.need_total - column.need()) <= available;
    }

    fn settle(open: *OpenColumns, column: Column, width: usize) void {
        open.settled_total += width;
        open.need_total -= column.need();
        open.count -= 1;
    }
};

/// Token-heavy columns settle before the others, so prose wraps at its spaces
/// instead of paths breaking. When every other column fits on one line beside
/// token-heavy columns at their kept width, the others settle at their natural
/// width; otherwise token-heavy columns settle at their kept width while the
/// others' needs still fit. Returns whether the token-heavy columns settled.
fn settleTokenHeavyColumns(columns: []const Column, available: usize, widths: []usize, open: *OpenColumns) bool {
    const token_cap = available / columns.len;
    var heavy_count: usize = 0;
    var heavy_kept_total: usize = 0;
    var other_natural_total: usize = 0;
    var other_need_total: usize = 0;
    for (columns) |column| {
        if (column.tokenHeavy()) {
            heavy_count += 1;
            heavy_kept_total += keptTokenWidth(column, token_cap);
        } else {
            other_natural_total += column.natural;
            other_need_total += column.need();
        }
    }
    if (heavy_count == 0 or heavy_count == columns.len) return false;
    const settle_heavy = heavy_kept_total + other_natural_total > available;
    if (settle_heavy and heavy_kept_total + other_need_total > available) return false;
    for (columns, widths) |column, *width| {
        if (column.tokenHeavy() != settle_heavy) continue;
        width.* = if (settle_heavy) keptTokenWidth(column, token_cap) else column.natural;
        open.settle(column, width.*);
    }
    return settle_heavy;
}

/// A token-heavy column keeps its longest token whole up to `token_cap`, an
/// even share of the width, and never drops below `whole_word_cells`.
fn keptTokenWidth(column: Column, token_cap: usize) usize {
    const kept = @max(whole_word_cells, @min(column.word, token_cap));
    return @min(column.natural, kept);
}

/// Settles every column that fits on one line within an even share of what
/// remains, while the other open columns' needs still fit. A settled column
/// takes no more than that share, so the share only grows for the rest.
fn settleColumnsWithinShare(columns: []const Column, available: usize, widths: []usize, open: *OpenColumns) void {
    var settled_any = true;
    while (settled_any and open.count > 0) {
        settled_any = false;
        const share = (available - open.settled_total) / open.count;
        for (columns, widths) |column, *width| {
            if (width.* != column_open or column.natural > share) continue;
            if (!open.canSettle(available, column, column.natural)) continue;
            width.* = column.natural;
            open.settle(column, column.natural);
            settled_any = true;
        }
    }
}

fn openColumnsWidth(columns: []const Column, widths: []const usize, break_words: bool, scale: u64, word_cap: usize) usize {
    var total: usize = 0;
    for (columns, widths) |column, width| {
        if (width == column_open) total += scaledColumnWidth(column, break_words, scale, word_cap);
    }
    return total;
}

fn scaledColumnWidth(column: Column, break_words: bool, scale: u64, word_cap: usize) usize {
    const span = columnSpan(column, break_words, word_cap);
    const scaled = (@as(u128, column.natural) * scale) >> scale_bits;
    if (scaled >= span.target) return span.target;
    return @max(span.base, @as(usize, @intCast(scaled)));
}

const ColumnSpan = struct { base: usize, target: usize };

/// The width an open column starts from and the width it grows toward. It
/// first keeps its longest word, up to `word_cap`, and grows toward one line;
/// when that does not fit, it starts at its need and grows toward its longest
/// word.
fn columnSpan(column: Column, break_words: bool, word_cap: usize) ColumnSpan {
    const word = @max(column.need(), @min(column.word, column.natural));
    return if (break_words)
        .{ .base = column.need(), .target = word }
    else
        .{ .base = @max(column.need(), @min(word, word_cap)), .target = column.natural };
}

const CellWords = struct {
    longest: usize = 0,
    /// Width of the widest run that may not break: words split at spaces, and
    /// after a `token_break_marks` mark that is not the word's first unit when
    /// more than closing punctuation follows it, as the cell wrapper breaks.
    longest_piece: usize = 0,
    count: usize = 0,
    long: usize = 0,

    fn addWord(words: *CellWords, width: usize, last_piece: usize) void {
        words.longest_piece = @max(words.longest_piece, last_piece);
        if (width == 0) return;
        words.longest = @max(words.longest, width);
        words.count += 1;
        words.long += @intFromBool(width >= long_token_cells);
    }
};

/// Measures every word of `text` in one pass, ignoring escapes.
fn cellWords(text: []const u8) CellWords {
    var words: CellWords = .{};
    var word: usize = 0;
    var piece: usize = 0;
    var units: usize = 0;
    // The piece width at the last mark; the piece ends there once a unit that
    // is not closing punctuation follows it.
    var piece_at_mark: ?usize = null;
    var index: usize = 0;
    while (index < text.len) {
        if (text[index] == 0x1b) {
            index = @max(display_width.ansiSequenceEnd(text, index), index + 1);
            continue;
        }
        if (text[index] == ' ' or text[index] == '\t') {
            words.addWord(word, piece);
            word = 0;
            piece = 0;
            units = 0;
            piece_at_mark = null;
            index += 1;
            continue;
        }
        const unit = display_width.displayUnitAt(text, index);
        const ascii = unit.byte_len == 1;
        if (piece_at_mark) |ended| {
            if (!(ascii and std.mem.findScalar(u8, closing_punctuation, text[index]) != null)) {
                words.longest_piece = @max(words.longest_piece, ended);
                piece -= ended;
                piece_at_mark = null;
            }
        }
        word += unit.cell_width;
        piece += unit.cell_width;
        if (unit.cell_width > 0) units += 1;
        if (ascii and units > 1 and std.mem.findScalar(u8, token_break_marks, text[index]) != null) piece_at_mark = piece;
        index += @max(unit.byte_len, 1);
    }
    words.addWord(word, piece);
    return words;
}
