//! Saves a crash record when tx panics or takes a segfault, so `/trace` can show it as `last_crash`.
//!
//! When a panic or a segfault starts, the handler writes two JSON lines to
//! `~/.tx/diagnostics/last-crash.jsonl.<pid>.tmp`, syncs it to disk, and renames
//! it over `last-crash.jsonl`, so a failed write keeps the last saved record. The
//! lines are the `tx_trace` header and a `fatal_error` record. Its error is
//! `panic` for a panic and `signal` for a segfault. `trace_report.zig` reads that
//! file. The message is masked for secrets first, by
//! `text_utils.maskSecretsInto`. The handler then calls `std.debug.defaultPanic` or
//! `std.debug.defaultHandleSegfault`, so stderr and the abort stay as they were.
//!
//! The handler can run on any thread and in any state, so it does not allocate
//! or take a lock. `prepare` computes the paths at startup. The handler creates
//! the tx folder and the `diagnostics` folder when they are missing, both private
//! to the user, and writes only through folders it opened without following links.
//! A call that fails is ignored, except that a failed save, a refused folder, and
//! the saved path are written to stderr.
//! The renderer event ring is not saved, because reading it needs a blocking
//! lock that the handler does not take. tx's `main` attaches Zig's segfault
//! handler first, because tx exports its own C `main` and Zig's start code does
//! not attach it. That handler calls `root.debug.handleSegfault`, which
//! `main.zig` sets to `handleSegfault` here. It covers SIGSEGV, SIGBUS, SIGILL,
//! and SIGFPE, and ends in `std.debug.defaultHandleSegfault`, which prints the
//! signal and its address, then a stack trace only in builds with debug info.

const std = @import("std");
const builtin = @import("builtin");
const build_options = @import("build_options");
const io_mod = @import("../shared/io.zig");
const local_time = @import("../shared/local_time.zig");
const profile_paths = @import("../shared/profile_paths.zig");
const text_utils = @import("../shared/text_utils.zig");
const trace_report = @import("trace_report.zig");

/// The most bytes of a message that the record keeps. Escaping can make
/// the kept text up to six times longer, which still fits `record_buf_bytes`.
const max_message_bytes = 512;
/// The masked message is taken one byte past `max_message_bytes`, so the UTF-8
/// cut sees the byte after the kept text, as it does on the whole message.
const masked_buf_bytes = max_message_bytes + 1;
/// Holds both lines at the longest kept message, with room for long version
/// and commit text.
const record_buf_bytes = 8192;
const path_max_bytes = 1024;
const not_utf8_note = "panic message is not valid UTF-8";

/// The tx folder's path (`~/.tx` by default), with a zero after it. `prepare` sets it.
var tx_dir_buf: [path_max_bytes:0]u8 = undefined;
/// The diagnostics folder's path, with a zero after it. `prepare` sets it.
var dir_buf: [path_max_bytes:0]u8 = undefined;
/// The crash file's path, with a zero after it. `prepare` sets it.
var path_buf: [path_max_bytes:0]u8 = undefined;
/// The temporary file's path, with a zero after it. The handler writes the
/// record there, then renames it over the crash file. The name ends in the
/// process ID, so two tx processes that panic at once never share it.
/// `prepare` sets it.
var tmp_path_buf: [path_max_bytes:0]u8 = undefined;
/// Where the temporary file's name starts in `tmp_path_buf`, after the folder.
var tmp_name_offset: usize = 0;
/// Zero means no path is set, so the handler writes no record.
var path_len: usize = 0;
/// Set by the first crash, panic or segfault. A crash that finds it set skips the save.
var handling: std.atomic.Value(bool) = .init(false);
/// Storage for the record, so the handler needs no stack space for it.
var record_buf: [record_buf_bytes]u8 = undefined;

/// Computes the tx folder, the diagnostics folder, the crash file's path, and the
/// temporary file's path under `home`, in the folder that `trace_report.zig` reads
/// `last-crash.jsonl` from. It allocates nothing, does no file I/O, and creates
/// no folder. A path that does not fit leaves no path set, so the handler writes
/// no record.
pub fn prepare(home: []const u8) void {
    path_len = 0;
    const tx_len = printPath(&tx_dir_buf, "{s}/{s}", .{
        profile_paths.rootParent(home),
        profile_paths.rootName(),
    }) orelse return;
    const dir_len = printPath(&dir_buf, "{s}/{s}", .{
        tx_dir_buf[0..tx_len],
        profile_paths.diagnostics_dir_name,
    }) orelse return;
    const dir = dir_buf[0..dir_len];
    const file_len = printPath(&path_buf, "{s}/{s}", .{ dir, profile_paths.last_crash_report_file_name }) orelse return;
    _ = printPath(&tmp_path_buf, "{s}/{s}.{d}.tmp", .{
        dir,
        profile_paths.last_crash_report_file_name,
        std.c.getpid(),
    }) orelse return;
    tmp_name_offset = dir.len + 1;
    if (computeImageRange()) |range| {
        cached_image_base.store(range.base, .monotonic);
        cached_image_extent.store(range.extent, .release);
    }
    path_len = file_len;
}

/// Prints a path into `buf` with a zero after it, and returns its length. Null
/// when the path and its zero do not fit, so a path is never cut short.
fn printPath(buf: *[path_max_bytes:0]u8, comptime fmt: []const u8, args: anytype) ?usize {
    const text = std.mem.print(buf[0 .. path_max_bytes - 1], fmt, args) catch return null;
    buf[text.len] = 0;
    return text.len;
}

/// Called once a full crash report is saved. A crash that comes later in this
/// process, such as one during shutdown, then skips its save, so it does not
/// replace the full report with the short crash record. It still prints and aborts.
pub fn noteReportSaved() void {
    handling.store(true, .seq_cst);
}

/// Whether this crash may save its record: only the first one may.
fn claimSave() bool {
    return !handling.swap(true, .seq_cst);
}

const ImageRange = struct {
    base: usize,
    extent: usize,
};

extern const __ehdr_start: u8;

var cached_image_base: std.atomic.Value(usize) = .init(0);
var cached_image_extent: std.atomic.Value(usize) = .init(0);

/// Load address and executable extent of the main executable image, computed at
/// startup so crash handlers never call into dyld or walk headers while
/// panicking or handling a signal.
fn computeImageRange() ?ImageRange {
    if (comptime builtin.output_mode != .Exe) return null;
    return switch (comptime builtin.target.ofmt) {
        .macho => computeMachoImageRange(),
        .elf => computeElfImageRange(),
        else => null,
    };
}

fn computeMachoImageRange() ?ImageRange {
    // Zig's std.c exports a weak dummy `_mh_execute_header` in __DATA,
    // which sits above __TEXT when linked into an executable. Ask dyld
    // once at startup for image 0's real Mach-O header and walk its load
    // commands for `__TEXT`'s `vmsize`.
    const header = std.c._dyld_get_image_header(0) orelse return null;
    if (header.magic != std.macho.MH_MAGIC_64) return null;
    const base = @intFromPtr(header);
    const cmds_ptr: [*]const u8 = @ptrFromInt(base + @sizeOf(std.macho.mach_header_64));
    const total: usize = header.sizeofcmds;
    var offset: usize = 0;
    for (0..header.ncmds) |_| {
        if (offset + @sizeOf(std.macho.load_command) > total) break;
        const lc = std.mem.bytesToValue(
            std.macho.load_command,
            cmds_ptr[offset..][0..@sizeOf(std.macho.load_command)],
        );
        if (lc.cmdsize < @sizeOf(std.macho.load_command) or offset + lc.cmdsize > total) break;
        if (lc.cmd == .SEGMENT_64 and lc.cmdsize >= @sizeOf(std.macho.segment_command_64)) {
            const seg = std.mem.bytesToValue(
                std.macho.segment_command_64,
                cmds_ptr[offset..][0..@sizeOf(std.macho.segment_command_64)],
            );
            if (std.mem.eql(u8, std.mem.sliceTo(&seg.segname, 0), "__TEXT")) {
                const extent = std.math.cast(usize, seg.vmsize) orelse return null;
                if (extent == 0) return null;
                return .{ .base = base, .extent = extent };
            }
        }
        offset += lc.cmdsize;
    }
    return null;
}

fn computeElfImageRange() ?ImageRange {
    const base = @intFromPtr(&__ehdr_start);
    const base_bytes: [*]const u8 = @ptrFromInt(base);
    const ehdr = std.mem.bytesToValue(std.elf.ElfN.Ehdr, base_bytes[0..@sizeOf(std.elf.ElfN.Ehdr)]);
    if (!std.mem.eql(u8, &ehdr.ident.magic, std.elf.MAGIC)) return null;
    if (ehdr.phentsize < @sizeOf(std.elf.ElfN.Phdr) or ehdr.phnum == 0 or ehdr.phoff == 0) return null;
    const phoff = std.math.cast(usize, ehdr.phoff) orelse return null;
    const phentsize: usize = ehdr.phentsize;
    const phnum: usize = ehdr.phnum;

    var base_vaddr: ?std.elf.ElfN.Addr = null;
    for (0..phnum) |i| {
        const entry_off = std.math.add(usize, phoff, std.math.mul(usize, i, phentsize) catch return null) catch return null;
        const phdr = std.mem.bytesToValue(std.elf.ElfN.Phdr, base_bytes[entry_off..][0..@sizeOf(std.elf.ElfN.Phdr)]);
        if (phdr.type == .LOAD and phdr.offset == 0) {
            base_vaddr = phdr.vaddr;
            break;
        }
    }
    const load_vaddr = base_vaddr orelse return null;

    var max_exec_end: usize = 0;
    for (0..phnum) |i| {
        const entry_off = std.math.add(usize, phoff, std.math.mul(usize, i, phentsize) catch return null) catch return null;
        const phdr = std.mem.bytesToValue(std.elf.ElfN.Phdr, base_bytes[entry_off..][0..@sizeOf(std.elf.ElfN.Phdr)]);
        if (phdr.type != .LOAD or !phdr.flags.X) continue;
        if (phdr.vaddr < load_vaddr) continue;
        const rel_start = std.math.cast(usize, phdr.vaddr - load_vaddr) orelse return null;
        const memsz = std.math.cast(usize, phdr.memsz) orelse return null;
        const seg_end = std.math.add(usize, rel_start, memsz) catch return null;
        if (seg_end > max_exec_end) max_exec_end = seg_end;
    }
    if (max_exec_end == 0) return null;
    return .{ .base = base, .extent = max_exec_end };
}

/// Async-signal-safe load address and executable extent of the main executable
/// image, so crash PCs inside tx can be saved as ASLR-independent offsets
/// (`pc - base`) and PCs in external libraries return null.
fn imageRange() ?ImageRange {
    if (comptime builtin.output_mode != .Exe) return null;
    const extent = cached_image_extent.load(.acquire);
    if (extent == 0) return null;
    const base = cached_image_base.load(.monotonic);
    if (base == 0) return null;
    return .{ .base = base, .extent = extent };
}

/// Offset of `pc` from `range.base`, or null when `pc` or `range` is missing or
/// `pc` falls outside `[range.base, range.base + range.extent)`.
fn pcOffsetFromBase(pc: ?usize, range: ?ImageRange) ?usize {
    const addr = pc orelse return null;
    const image = range orelse return null;
    if (addr < image.base) return null;
    const offset = addr - image.base;
    if (offset >= image.extent) return null;
    return offset;
}

fn saveOnceWithPcOffset(error_name: []const u8, msg: []const u8, pc_offset: ?usize) void {
    if (claimSave()) saveRecordWithPcOffset(error_name, msg, pc_offset);
}

pub fn handle(msg: []const u8, first_trace_addr: ?usize) noreturn {
    const pc = first_trace_addr orelse @returnAddress();
    saveOnceWithPcOffset("panic", msg, pcOffsetFromBase(pc, imageRange()));
    std.debug.defaultPanic(msg, first_trace_addr);
}

/// Panic handler for release builds: keeps every safety check, one static
/// message per check kind, crash-record saving, and the failing check's return
/// address (for `pc_offset`), while dropping runtime arguments (`index`/`len`,
/// union tag names, error names) that bloat every safety-check call site.
pub fn SimplePanic(comptime panicFn: fn ([]const u8, ?usize) noreturn) type {
    return struct {
        pub const call = panicFn;
        pub fn sentinelMismatch(expected: anytype, found: @TypeOf(expected)) noreturn {
            @branchHint(.cold);
            _ = found;
            call("sentinel mismatch", @returnAddress());
        }
        pub fn unwrapError(err: anyerror) noreturn {
            @branchHint(.cold);
            _ = &err;
            call("attempt to unwrap error", @returnAddress());
        }
        pub fn outOfBounds(index: usize, len: usize) noreturn {
            @branchHint(.cold);
            _ = index;
            _ = len;
            call("index out of bounds", @returnAddress());
        }
        pub fn startGreaterThanEnd(start: usize, end: usize) noreturn {
            @branchHint(.cold);
            _ = start;
            _ = end;
            call("start index is larger than end index", @returnAddress());
        }
        pub fn inactiveUnionField(active: anytype, accessed: @TypeOf(active)) noreturn {
            @branchHint(.cold);
            _ = accessed;
            call("access of inactive union field", @returnAddress());
        }
        pub fn sliceCastLenRemainder(src_len: usize) noreturn {
            @branchHint(.cold);
            _ = src_len;
            call("slice length does not divide exactly into destination elements", @returnAddress());
        }
        pub fn reachedUnreachable() noreturn {
            @branchHint(.cold);
            call("reached unreachable code", @returnAddress());
        }
        pub fn unwrapNull() noreturn {
            @branchHint(.cold);
            call("attempt to use null value", @returnAddress());
        }
        pub fn castToNull() noreturn {
            @branchHint(.cold);
            call("cast causes pointer to be null", @returnAddress());
        }
        pub fn incorrectAlignment() noreturn {
            @branchHint(.cold);
            call("incorrect alignment", @returnAddress());
        }
        pub fn invalidErrorCode() noreturn {
            @branchHint(.cold);
            call("invalid error code", @returnAddress());
        }
        pub fn unexpectedErrorCode(err: anyerror) noreturn {
            @branchHint(.cold);
            _ = &err;
            call("unexpected error code", @returnAddress());
        }
        pub fn integerOutOfBounds() noreturn {
            @branchHint(.cold);
            call("integer does not fit in destination type", @returnAddress());
        }
        pub fn integerOverflow() noreturn {
            @branchHint(.cold);
            call("integer overflow", @returnAddress());
        }
        pub fn shlOverflow() noreturn {
            @branchHint(.cold);
            call("left shift overflowed bits", @returnAddress());
        }
        pub fn shrOverflow() noreturn {
            @branchHint(.cold);
            call("right shift overflowed bits", @returnAddress());
        }
        pub fn divideByZero() noreturn {
            @branchHint(.cold);
            call("division by zero", @returnAddress());
        }
        pub fn exactDivisionRemainder() noreturn {
            @branchHint(.cold);
            call("exact division produced remainder", @returnAddress());
        }
        pub fn integerPartOutOfBounds() noreturn {
            @branchHint(.cold);
            call("integer part of floating point value out of bounds", @returnAddress());
        }
        pub fn corruptSwitch() noreturn {
            @branchHint(.cold);
            call("switch on corrupt value", @returnAddress());
        }
        pub fn shiftRhsTooBig() noreturn {
            @branchHint(.cold);
            call("shift amount is greater than the type size", @returnAddress());
        }
        pub fn invalidEnumValue() noreturn {
            @branchHint(.cold);
            call("invalid enum value", @returnAddress());
        }
        pub fn forLenMismatch() noreturn {
            @branchHint(.cold);
            call("for loop over objects with non-equal lengths", @returnAddress());
        }
        pub fn copyLenMismatch() noreturn {
            @branchHint(.cold);
            call("source and destination arguments have non-equal lengths", @returnAddress());
        }
        pub fn memcpyAlias() noreturn {
            @branchHint(.cold);
            call("@memcpy arguments alias", @returnAddress());
        }
        pub fn noreturnReturned() noreturn {
            @branchHint(.cold);
            call("'noreturn' function returned", @returnAddress());
        }
        pub fn loadUninstantiableType() noreturn {
            @branchHint(.cold);
            call("attempt to load uninstantiable type", @returnAddress());
        }
    };
}

/// Zig's segfault handler calls this through `root.debug.handleSegfault`, which
/// `main.zig` sets to this function. It shares `handling` with `handle`, so the
/// first crash of either kind saves its record, and a later one skips the save.
/// Then it calls Zig's default handler, which prints the signal's name and its
/// address, then a stack trace only in builds with debug info, and aborts.
pub fn handleSegfault(addr: ?usize, name: []const u8, opt_ctx: ?std.debug.CpuContextPtr) noreturn {
    const pc = contextPc(opt_ctx);
    saveOnceWithPcOffset("signal", segfaultMessageForPc(&segfault_msg_buf, addr, name, pc), pcOffsetFromBase(pc, imageRange()));
    std.debug.defaultHandleSegfault(addr, name, opt_ctx);
}

fn segfaultMessageForPc(buf: []u8, addr: ?usize, name: []const u8, pc: ?usize) []const u8 {
    return formatSegfault(buf, addr, name, pc) catch name;
}

/// Zig's `CpuContextPtr` is `noreturn` where it has no CPU context, so the
/// program counter is read only where that type exists.
const has_cpu_context = std.debug.CpuContextPtr != noreturn;

fn contextPc(opt_ctx: ?std.debug.CpuContextPtr) ?usize {
    if (comptime !has_cpu_context) return null;
    const ctx = opt_ctx orelse return null;
    return ctx.getPc();
}

/// Formats a segfault message into `buf`. `addr` and `pc` may each be null.
fn formatSegfault(buf: []u8, addr: ?usize, name: []const u8, pc: ?usize) ![]const u8 {
    // A signal that `kill` sent has no fault address. Zig reads `si_addr` for
    // every `si_code` and does not pass `si_code`, so for such a signal the
    // address printed here is not a fault address: the sender's pid and uid on
    // Linux, and zero on macOS.
    const base = @intFromPtr(&handleSegfault);
    if (pc) |p| {
        const forward = p >= base;
        const distance = if (forward) p - base else base - p;
        const sign: []const u8 = if (forward) "+" else "-";
        if (addr) |a| return std.mem.print(buf, "{s} at address 0x{x} (pc 0x{x}, handleSegfault{s}0x{x})", .{ name, a, p, sign, distance });
        return std.mem.print(buf, "{s} (no address available, pc 0x{x}, handleSegfault{s}0x{x})", .{ name, p, sign, distance });
    }
    if (addr) |a| return std.mem.print(buf, "{s} at address 0x{x}", .{ name, a });
    return std.mem.print(buf, "{s} (no address available)", .{name});
}

/// Holds a segfault message. Its longest name is "General protection exception".
const segfault_msg_bytes = 128;
var segfault_msg_buf: [segfault_msg_bytes]u8 = undefined;

fn saveRecordWithPcOffset(error_name: []const u8, msg: []const u8, pc_offset: ?usize) void {
    if (path_len == 0) return;
    // Creates the tx folder, then the diagnostics folder, both private to the user,
    // when they are missing. The results are not checked: "already exists" is
    // expected, and any other failure shows up in the open below. Each folder is
    // then opened without following a link, and the rest of the save goes through
    // those descriptors, so a link in the way is refused, never written through.
    _ = std.c.mkdir(&tx_dir_buf, 0o700);
    const tx_fd = std.c.open(&tx_dir_buf, folder_open_flags);
    if (tx_fd < 0) return noteRefused(std.mem.sliceTo(&tx_dir_buf, 0));
    defer _ = std.c.close(tx_fd);
    _ = std.c.mkdirat(tx_fd, profile_paths.diagnostics_dir_name, 0o700);
    const dir_fd = std.c.openat(tx_fd, profile_paths.diagnostics_dir_name, folder_open_flags);
    if (dir_fd < 0) return noteRefused(std.mem.sliceTo(&dir_buf, 0));
    defer _ = std.c.close(dir_fd);
    const record = formatRecordWithPcOffset(
        &record_buf,
        build_options.app_version,
        build_options.git_commit,
        io_mod.milliTimestamp(),
        error_name,
        msg,
        pc_offset,
    );
    if (record.len == 0) return noteNotSaved();
    // The record goes to the temporary file first. The rename replaces the crash
    // file in one step, and only after every byte is written, so a failed write
    // leaves the last saved record in place. Any file already at the temporary path
    // is removed first, so a planted FIFO or an old file of any mode is never reused.
    // The unlink result is not checked: when nothing is there, it fails, as expected.
    // The open must then create a new file, private to the user. A symbolic link, or
    // anything else still in the way, makes the open fail, and the save is skipped
    // without blocking.
    const tmp_name: [*:0]const u8 = tmp_path_buf[tmp_name_offset..].ptr;
    _ = std.c.unlinkat(dir_fd, tmp_name, 0);
    const fd = std.c.openat(dir_fd, tmp_name, .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true, .NOFOLLOW = true, .NONBLOCK = true }, @as(c_uint, 0o600));
    if (fd < 0) return noteNotSaved();
    const written = writeAll(fd, record);
    // The record reaches the disk before the rename makes it the crash file. The
    // result is ignored, as with the other calls here. A failed sync still renames,
    // so the newest record replaces the old one, but it may not survive a power loss.
    if (written) _ = std.c.fsync(fd);
    _ = std.c.close(fd);
    if (!written or std.c.renameat(dir_fd, tmp_name, dir_fd, profile_paths.last_crash_report_file_name) != 0) {
        _ = std.c.unlinkat(dir_fd, tmp_name, 0);
        return noteNotSaved();
    }
    writeNotice("tx: crash report saved to ", std.mem.sliceTo(&path_buf, 0), "\n");
}

/// The flags that open a folder without following a link at its end.
const folder_open_flags: std.c.O = .{ .DIRECTORY = true, .NOFOLLOW = true };

fn noteRefused(path: []const u8) void {
    writeNotice("tx: crash report not saved: ", path, " could not be opened as a folder.\n");
}

/// Says on stderr that a save failed after its folders were opened: the temporary
/// file could not be opened, written, or renamed, or the record did not format. A
/// save skipped on purpose never reaches here. A constant, so it needs no buffer.
fn noteNotSaved() void {
    _ = writeAll(2, "tx: crash report not saved\n");
}

/// The longest notice: a prefix, a path up to `path_max_bytes`, and a suffix.
const notice_bytes = path_max_bytes + 96;
/// Holds one notice. A static buffer, so the handler needs no stack space for it.
var notice_buf: [notice_bytes]u8 = undefined;

/// Joins a notice into `buf`. Null when it does not fit, so a path is never cut short.
fn noticeText(buf: []u8, prefix: []const u8, path: []const u8, suffix: []const u8) ?[]const u8 {
    const len = prefix.len + path.len + suffix.len;
    if (len > buf.len) return null;
    @memcpy(buf[0..prefix.len], prefix);
    @memcpy(buf[prefix.len..][0..path.len], path);
    @memcpy(buf[prefix.len + path.len ..][0..suffix.len], suffix);
    return buf[0..len];
}

/// Writes one notice to stderr. It allocates nothing, and a failed write is
/// ignored: the panic that follows still prints and aborts.
fn writeNotice(prefix: []const u8, path: []const u8, suffix: []const u8) void {
    const line = noticeText(&notice_buf, prefix, path, suffix) orelse return;
    _ = writeAll(2, line);
}

/// Writes all of `bytes` to `fd`. Returns false when a write fails.
fn writeAll(fd: c_int, bytes: []const u8) bool {
    var written: usize = 0;
    while (written < bytes.len) {
        const n = std.c.write(fd, bytes[written..].ptr, bytes.len - written);
        if (n <= 0) return false;
        written += @intCast(n);
    }
    return true;
}

/// Like `formatRecord`, and also writes `"pc_offset":"0x..."` on the
/// `fatal_error` line when `pc_offset` is known.
pub fn formatRecordWithPcOffset(buf: []u8, tx_version: []const u8, git_commit: []const u8, now_ms: i64, error_name: []const u8, msg: []const u8, pc_offset: ?usize) []const u8 {
    var writer: std.Io.Writer = .fixed(buf);
    writeLines(&writer, tx_version, git_commit, now_ms, error_name, msg, pc_offset) catch return buf[0..0];
    return writer.buffered();
}

fn writeLines(w: *std.Io.Writer, tx_version: []const u8, git_commit: []const u8, now_ms: i64, error_name: []const u8, msg: []const u8, pc_offset: ?usize) !void {
    // Like `trace_report.zig`, leave out a time that is unknown or outside the
    // years 1970 to 9999.
    var utc_buf: [40]u8 = undefined;
    const utc: ?[]const u8 = if (now_ms > 0 and now_ms <= local_time.max_timestamp_ms)
        try trace_report.formatUtc(&utc_buf, now_ms)
    else
        null;

    try w.writeAll("{\"type\":\"tx_trace\",\"format_version\":");
    try w.print("{d}", .{trace_report.format_version});
    try w.writeAll(",\"tx_version\":");
    try text_utils.writeJsonString(w, tx_version);
    try w.writeAll(",\"git_commit\":");
    try text_utils.writeJsonString(w, git_commit);
    try w.writeAll(",\"update_channel\":");
    try text_utils.writeJsonString(w, build_options.update_channel);
    if (utc) |text| try writeTime(w, "written_at", text, now_ms);
    try w.writeAll(",\"notice\":");
    try text_utils.writeJsonString(w, trace_report.notice_text);
    try w.writeAll("}\n");

    try w.writeAll("{\"type\":\"fatal_error\",\"error\":");
    try text_utils.writeJsonString(w, error_name);
    try w.writeAll(",\"message\":");
    var masked_buf: [masked_buf_bytes]u8 = undefined;
    try text_utils.writeJsonString(w, keptMessage(text_utils.maskSecretsInto(&masked_buf, msg)));
    if (pc_offset) |offset| try w.print(",\"pc_offset\":\"0x{x}\"", .{offset});
    if (utc) |text| try writeTime(w, "at", text, now_ms);
    try w.writeAll("}\n");
}

/// Writes the `"<name>":<utc>,"<name>_ms":<now_ms>` pair that the record uses for
/// each time. `utc` is the UTC text of `now_ms`.
fn writeTime(w: *std.Io.Writer, name: []const u8, utc: []const u8, now_ms: i64) !void {
    try w.print(",\"{s}\":", .{name});
    try text_utils.writeJsonString(w, utc);
    try w.print(",\"{s}_ms\":{d}", .{ name, now_ms });
}

/// The masked message cut to `max_message_bytes` at a UTF-8 boundary, which
/// `text_utils.utf8PrefixByBytes` does without allocating. When the kept bytes
/// are not valid UTF-8, the record holds a fixed note instead.
fn keptMessage(masked: []const u8) []const u8 {
    const kept = text_utils.utf8PrefixByBytes(masked, max_message_bytes);
    if (!std.unicode.utf8ValidateSlice(kept)) return not_utf8_note;
    return kept;
}
