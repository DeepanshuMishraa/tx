pub const default_max_picker_rows: u16 = 6;

pub const Window = struct {
    start: usize,
    end: usize,
};

pub fn centered(count: usize, selected: usize, max_rows: u16) Window {
    if (count == 0 or max_rows == 0) return .{ .start = 0, .end = 0 };
    const rows: usize = max_rows;
    if (count <= rows) return .{ .start = 0, .end = count };

    var start = if (selected >= rows / 2) selected - rows / 2 else 0;
    if (start + rows > count) start = count - rows;
    return .{ .start = start, .end = start + rows };
}

pub fn edgeFromStart(count: usize, start: usize, max_rows: u16) Window {
    if (count == 0 or max_rows == 0) return .{ .start = 0, .end = 0 };
    const rows: usize = max_rows;
    if (count <= rows) return .{ .start = 0, .end = count };

    const clamped_start = @min(start, count - rows);
    return .{ .start = clamped_start, .end = clamped_start + rows };
}

/// Moves a picker selection by `delta`, wrapping at both ends, and scrolls the
/// window of `max_rows` rows to keep it visible. The move starts from the
/// window those rows draw, which differs from `window_start` when it was set
/// for more rows, so the list does not jump on the first move.
pub fn advanceSelectionWithin(index: *usize, window_start: *usize, count: usize, delta: i32, max_rows: u16) void {
    if (count == 0) return;
    window_start.* = updateEdgeStart(window_start.*, count, index.* % count, max_rows);
    const current: i32 = @intCast(index.* % count);
    var next = current + delta;
    if (next < 0) next = @as(i32, @intCast(count)) - 1;
    if (next >= @as(i32, @intCast(count))) next = 0;
    index.* = @intCast(next);
    window_start.* = updateEdgeStart(window_start.*, count, index.*, max_rows);
}

/// Rows left for items when a list of `count` gets `rows` and, if it
/// overflows, gives one of them to a "↓ N more" row.
pub fn visibleRowsWithMore(count: usize, rows: u16) u16 {
    if (count > rows and rows > 1) return rows - 1;
    return @intCast(@min(count, rows));
}

pub fn updateEdgeStart(current_start: usize, count: usize, selected: usize, max_rows: u16) usize {
    if (count == 0 or max_rows == 0) return 0;
    const rows: usize = max_rows;
    if (count <= rows) return 0;

    const clamped_selected = @min(selected, count - 1);
    var start = @min(current_start, count - rows);
    if (clamped_selected < start) {
        start = clamped_selected;
    } else if (clamped_selected >= start + rows) {
        start = clamped_selected - rows + 1;
    }
    return start;
}
