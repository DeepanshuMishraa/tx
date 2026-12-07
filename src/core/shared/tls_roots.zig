//! Trusted roots for fx's TLS connections. The system store loads first.
//! SSL_CERT_FILE adds its certificates to it, or stands in for it when the
//! system store cannot load, such as a sandbox that blocks the macOS keychain.
//! Every client that verifies a server takes its roots from here, so model
//! requests, MCP, web_fetch, sign-in, and upgrades follow one rule.
const std = @import("std");
const io_mod = @import("io.zig");

const Bundle = std.crypto.Certificate.Bundle;
const base64_decode = @import("base64_decode.zig");
const cert_der_check = @import("cert_der_check.zig");

/// Names a PEM file of extra trusted certificates.
pub const cert_file_env = "SSL_CERT_FILE";

/// What `load` returns: a system-store error, or the file error.
pub const LoadError = Bundle.RescanError || error{SslCertFileUnusable};

/// What `prepareClient` returns, matching std's own TLS preamble errors.
pub const PrepareError = error{ Canceled, CertificateBundleLoadFailure, SslCertFileUnusable };

/// The words every surface shows for `error.SslCertFileUnusable`.
pub const unusable_file_text = "SSL_CERT_FILE is set but could not be read or has no certificate";

/// The words every surface shows for `error.CertificateBundleLoadFailure`.
pub const load_failed_text = "couldn't load trusted certificates";

/// The system-store scan that `load` runs. `Bundle.rescan` in production.
pub const Scan = *const fn (*Bundle, std.mem.Allocator, std.Io, std.Io.Timestamp) Bundle.RescanError!void;

/// Fills `bundle`, which the caller owns and frees, with the roots for one
/// connection.
pub fn load(gpa: std.mem.Allocator, io: std.Io, now: std.Io.Timestamp, bundle: *Bundle) LoadError!void {
    return loadFrom(gpa, io, now, bundle, io_mod.getenv(cert_file_env), Bundle.rescan);
}

/// `load` with its environment value and system scan passed in, so tests can
/// pick each case.
pub fn loadFrom(
    gpa: std.mem.Allocator,
    io: std.Io,
    now: std.Io.Timestamp,
    bundle: *Bundle,
    cert_file: ?[]const u8,
    scan: Scan,
) LoadError!void {
    const path = nonEmpty(cert_file) orelse return scan(bundle, gpa, io, now);
    // Read the file once, before the system store, so an unusable file fails
    // closed even when the system store loads.
    var file_roots: Bundle = .empty;
    defer file_roots.deinit(gpa);
    try addFile(gpa, io, now, &file_roots, path);
    if (file_roots.bytes.items.len == 0) return error.SslCertFileUnusable;
    scan(bundle, gpa, io, now) catch |err| switch (err) {
        error.Canceled, error.OutOfMemory => return err,
        else => {
            // The system store did not load, so the file's roots stand alone.
            bundle.deinit(gpa);
            bundle.* = .empty;
            std.mem.swap(Bundle, bundle, &file_roots);
            return;
        },
    };
    try addRoots(gpa, bundle, &file_roots, now.toSeconds());
}

/// Adds the certificates `from` holds to `into` without reading their file
/// again. As in `Bundle.addCertsFromFile`, one whose subject `into` already
/// has, or that has expired, is left out.
fn addRoots(gpa: std.mem.Allocator, into: *Bundle, from: *const Bundle, now_sec: i64) LoadError!void {
    var starts = from.map.valueIterator();
    while (starts.next()) |start| {
        const cert = std.crypto.Certificate.der.Element.parse(from.bytes.items, start.*) catch
            return error.SslCertFileUnusable;
        if (cert.slice.end > from.bytes.items.len) return error.SslCertFileUnusable;
        const decoded_start = std.math.cast(u32, into.bytes.items.len) orelse return error.SslCertFileUnusable;
        try into.bytes.appendSlice(gpa, from.bytes.items[start.*..cert.slice.end]);
        // Defense in depth: addPemCertificates checks each certificate first, and
        // std's parser panics on a short copy, so this copy is checked too.
        if (!cert_der_check.certificateFits(into.bytes.items[decoded_start..])) {
            into.bytes.items.len = decoded_start;
            return error.SslCertFileUnusable;
        }
        into.parseCert(gpa, decoded_start, now_sec) catch |err| return fileError(err);
    }
}

/// Gives `client` its roots before a request to `uri`. std loads the system
/// store by itself on a TLS request when none is loaded, so every client that
/// may reach a TLS server calls this first. A plain-HTTP URI needs no roots.
pub fn prepareClient(client: *std.http.Client, uri: std.Uri) PrepareError!void {
    if (std.http.Client.Protocol.fromUri(uri) != .tls) return;
    const io = client.io;
    {
        try client.ca_bundle_lock.lockShared(io);
        defer client.ca_bundle_lock.unlockShared(io);
        if (client.now != null) return;
    }
    var bundle: Bundle = .empty;
    defer bundle.deinit(client.allocator);
    const now = std.Io.Clock.real.now(io);
    load(client.allocator, io, now, &bundle) catch |err| return switch (err) {
        error.Canceled => error.Canceled,
        error.SslCertFileUnusable => error.SslCertFileUnusable,
        else => error.CertificateBundleLoadFailure,
    };
    try client.ca_bundle_lock.lock(io);
    defer client.ca_bundle_lock.unlock(io);
    if (client.now != null) return; // a concurrent request loaded it first
    client.now = now;
    std.mem.swap(Bundle, &client.ca_bundle, &bundle);
}

/// `prepareClient` as a function pointer, for a host that gives the MCP
/// engine its hook without importing core.
pub fn prepareAnyClient(client: *std.http.Client, uri: std.Uri) anyerror!void {
    return prepareClient(client, uri);
}

fn addFile(gpa: std.mem.Allocator, io: std.Io, now: std.Io.Timestamp, bundle: *Bundle, path: []const u8) LoadError!void {
    var file = std.Io.Dir.cwd().openFile(io, path, .{}) catch |err| return fileError(err);
    defer file.close(io);
    var file_reader = file.reader(io, &.{});
    addPemCertificates(gpa, bundle, &file_reader, now.toSeconds()) catch |err| return fileError(err);
}

/// std's `Bundle.addCertsFromFile`, read once the same way. Std's parser can
/// panic on a short certificate, so each certificate is checked first, and
/// one that does not fit refuses the whole file.
fn addPemCertificates(gpa: std.mem.Allocator, bundle: *Bundle, file_reader: *std.Io.File.Reader, now_sec: i64) !void {
    const size = try file_reader.getSize();

    // The base64 text is read into the spare capacity, after room for the
    // decoded bytes, as std does. The read stops at `size`: the capacity can be
    // larger, and a file that grew after `getSize` would otherwise give more
    // text than the room reserved for its decoded bytes.
    const size_u32 = std.math.cast(u32, size) orelse
        return error.CertificateAuthorityBundleTooBig;
    const decoded_size_upper_bound: u64 = base64_decode.calcSizeUpperBoundIgnoringWs(size_u32);
    const needed_capacity = std.math.cast(u32, decoded_size_upper_bound + size) orelse
        return error.CertificateAuthorityBundleTooBig;
    try bundle.bytes.ensureUnusedCapacity(gpa, needed_capacity);
    const end_reserved: u32 = @intCast(bundle.bytes.items.len + decoded_size_upper_bound);
    const buffer = bundle.bytes.allocatedSlice()[end_reserved..][0..@intCast(size)];
    const end_index = file_reader.interface.readSliceShort(buffer) catch |err| switch (err) {
        error.ReadFailed => return file_reader.err.?,
    };
    const encoded_bytes = buffer[0..end_index];

    const begin_marker = "-----BEGIN CERTIFICATE-----";
    const end_marker = "-----END CERTIFICATE-----";

    var start_index: usize = 0;
    while (std.mem.findPos(u8, encoded_bytes, start_index, begin_marker)) |begin_marker_start| {
        const cert_start = begin_marker_start + begin_marker.len;
        const cert_end = std.mem.findPos(u8, encoded_bytes, cert_start, end_marker) orelse
            return error.MissingEndCertificateMarker;
        start_index = cert_end + end_marker.len;
        const encoded_cert = std.mem.trim(u8, encoded_bytes[cert_start..cert_end], " \t\r\n");
        const decoded_start: u32 = @intCast(bundle.bytes.items.len);
        const dest_buf = bundle.bytes.allocatedSlice()[decoded_start..];
        bundle.bytes.items.len += try base64_decode.decodeIgnoringWs(dest_buf, encoded_cert);
        if (!cert_der_check.certificateFits(bundle.bytes.items[decoded_start..])) return error.SslCertFileUnusable;
        try bundle.parseCert(gpa, decoded_start, now_sec);
    }
}

/// A cancel and a lack of memory stay what they are, so a cancelled request
/// is not taken for a bad file. Any other failure means SSL_CERT_FILE cannot
/// give fx its roots.
fn fileError(err: anyerror) LoadError {
    return switch (err) {
        error.Canceled => error.Canceled,
        error.OutOfMemory => error.OutOfMemory,
        else => error.SslCertFileUnusable,
    };
}

fn nonEmpty(value: ?[]const u8) ?[]const u8 {
    const text = value orelse return null;
    return if (text.len == 0) null else text;
}
