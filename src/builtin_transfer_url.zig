//! The two actions that move a file across the network: fetching one from a
//! URL, and sending one to a URL.
//!
//! They live apart from the rest of the transfer tool because they are the
//! only ones that talk to something outside this machine, and because they
//! need the HTTP client that the rest of the app already uses.
const std = @import("std");
const Io = std.Io;
const json = @import("json_util.zig");
const api = @import("builtin_api.zig");
const web = @import("http_client.zig");

/// The most bytes a download may bring in.
const max_download_bytes: usize = 209715200;
/// The most bytes an upload may carry.
const max_upload_bytes: u64 = 104857600;
/// How much of an answer an upload reports back.
const max_response_chars: usize = 2000;
/// How much of a failed answer is quoted back.
const max_error_chars: usize = 300;
/// The time a request may take when the caller named none.
const default_timeout_ms: i64 = 30000;

/// A file fetched from a URL and written to this machine.
pub fn download(ctx: api.Context, args: json.Value) api.Outcome {
    const raw_url = json.getString(args, "url") orelse {
        return api.fail(ctx, "url is required for download_url.", .{});
    };
    const uri = std.Uri.parse(raw_url) catch {
        return api.fail(ctx, "URL \"{s}\" cannot be read.", .{raw_url});
    };
    if (!isHttpScheme(uri.scheme)) {
        return api.fail(ctx, "Unsupported URL protocol \"{s}\". Only http and https are allowed.", .{uri.scheme});
    }
    const named = json.getString(args, "path") orelse "";
    const path = api.resolvePath(ctx, named, false) catch |err| {
        return api.fail(ctx, "{s}", .{api.describeError(ctx.a, err)});
    };
    const overwrite = json.getBool(args, "overwrite") orelse false;
    if (!overwrite and api.statPathOrNull(ctx, path) != null) {
        return api.fail(ctx, "Destination \"{s}\" already exists. Set overwrite: true to replace it.", .{path});
    }
    api.ensureParent(ctx, path) catch |err| {
        return api.fail(ctx, "{s}", .{api.describeError(ctx.a, err)});
    };

    // The bytes land beside the destination rather than on it, and are only
    // moved into place once they are known to be what was asked for: a
    // download that turns out to be wrong, or too large, must neither leave
    // half a file where the caller looks for it nor take away the file that
    // was there before.
    const temp = tempPath(ctx, path) catch {
        return api.fail(ctx, "the tool failed", .{});
    };
    var placed = false;
    defer if (!placed) Io.Dir.cwd().deleteFile(ctx.io, temp) catch {};

    var client = web.Client.init(ctx.a, ctx.io);
    defer client.deinit();
    client.timeout = .fromMilliseconds(timeoutMs(args));
    // The body may stall as well as the head, so it is bounded too.
    client.body_timeout = client.timeout;
    // A download is not an event stream, so the client is told what it is
    // asking for rather than left to name the stream's media type.
    const headers = requestHeaders(ctx, args, "Accept", "*/*", false);
    const stream = client.stream(.GET, raw_url, headers, null) catch |err| {
        return api.fail(ctx, "Download failed: {s}", .{@errorName(err)});
    };
    defer stream.close();
    // The stream lets go of what it read when it is closed, and the answer
    // outlives the stream, so the media type is copied out of it here.
    const content_type = ctx.a.dupe(u8, stream.content_type orelse "") catch "";
    if (!stream.ok()) {
        return api.fail(ctx, "Download failed with HTTP {d}", .{stream.status});
    }

    const written = writeBody(ctx, stream, temp) catch |err| switch (err) {
        error.TooLarge => return api.fail(ctx, "Download exceeded maximum allowed size ({d} bytes).", .{max_download_bytes}),
        error.WriteFailed => return api.fail(ctx, "The downloaded bytes could not be written to \"{s}\".", .{temp}),
        else => return api.fail(ctx, "Download failed: {s}", .{@errorName(err)}),
    };
    if (written == 0) return api.fail(ctx, "Response body is empty.", .{});

    const hash = api.sha256File(ctx, temp) catch |err| {
        return api.fail(ctx, "{s}", .{api.describeError(ctx.a, err)});
    };
    if (json.getString(args, "expectedFileSha256")) |expected| {
        if (!std.ascii.eqlIgnoreCase(expected, hash)) {
            return api.fail(ctx, "Downloaded file SHA-256 mismatch: expected {s}, got {s}.", .{ expected, hash });
        }
    }
    Io.Dir.renameAbsolute(temp, path, ctx.io) catch |err| {
        return api.fail(ctx, "{s}", .{api.describeError(ctx.a, err)});
    };
    placed = true;

    var payload: json.J = .object(ctx.a);
    payload.put("ok", .boolean(ctx.a, true));
    payload.put("action", .str(ctx.a, "download_url"));
    payload.put("url", .str(ctx.a, raw_url));
    payload.put("path", .str(ctx.a, path));
    payload.put("status", .int(ctx.a, stream.status));
    payload.put("contentType", .str(ctx.a, content_type));
    payload.put("bytesWritten", .int(ctx.a, @intCast(written)));
    payload.put("sha256", .str(ctx.a, hash));
    return api.okPretty(ctx, payload.v);
}

/// A path beside the destination for the bytes to land in before they are
/// known to be what was asked for. It is in the same directory, so that
/// moving it into place is one step on the same file system.
fn tempPath(ctx: api.Context, path: []const u8) ![]const u8 {
    const now = Io.Timestamp.now(ctx.io, .awake).nanoseconds;
    return std.fmt.allocPrint(ctx.a, "{s}.{x}.part", .{ path, @as(u64, @intCast(now)) });
}

/// A body that is longer than a download may bring in.
const TooLarge = error{TooLarge};

/// Writes the body of an answer to a file, a piece at a time, so that a body
/// longer than the limit is refused while it arrives rather than after the
/// whole of it has been held in memory.
fn writeBody(ctx: api.Context, stream: *web.Stream, path: []const u8) !usize {
    var file = try Io.Dir.cwd().createFile(ctx.io, path, .{ .truncate = true });
    defer file.close(ctx.io);
    var buffer: [64 * 1024]u8 = undefined;
    var out = file.writer(ctx.io, &buffer);
    var total: usize = 0;
    while (true) {
        // One byte past the limit is asked for, so that a body of exactly
        // the limit is taken and one that is longer is not.
        const room = max_download_bytes + 1 - total;
        const n = stream.body.stream(&out.interface, .limited(room)) catch |err| switch (err) {
            error.EndOfStream => break,
            else => |e| return e,
        };
        if (n == 0) break;
        total += n;
        if (total > max_download_bytes) return error.TooLarge;
    }
    try out.interface.flush();
    return total;
}

/// A file from this machine sent to a URL.
pub fn upload(ctx: api.Context, args: json.Value) api.Outcome {
    const raw_url = json.getString(args, "url") orelse {
        return api.fail(ctx, "url is required for upload_url.", .{});
    };
    const uri = std.Uri.parse(raw_url) catch {
        return api.fail(ctx, "URL \"{s}\" cannot be read.", .{raw_url});
    };
    if (!isHttpScheme(uri.scheme)) {
        return api.fail(ctx, "Unsupported URL protocol \"{s}\". Only http and https are allowed.", .{uri.scheme});
    }
    const named = json.getString(args, "path") orelse "";
    const source = api.resolvePath(ctx, named, true) catch |err| {
        return api.fail(ctx, "{s}", .{api.describeError(ctx.a, err)});
    };
    const stat = api.statPathOrNull(ctx, source) orelse {
        return api.fail(ctx, "{s}", .{api.describeError(ctx.a, error.FileNotFound)});
    };
    if (stat.kind != .file) {
        return api.fail(ctx, "Source \"{s}\" is not a regular file.", .{source});
    }
    if (stat.size > max_upload_bytes) {
        return api.fail(ctx, "File size ({d} bytes) exceeds upload_url limit ({d} bytes).", .{ stat.size, max_upload_bytes });
    }
    const bytes = api.readWholeFile(ctx, source, @intCast(max_upload_bytes + 1)) catch |err| {
        return api.fail(ctx, "{s}", .{api.describeError(ctx.a, err)});
    };
    const hash = api.sha256Hex(ctx.a, bytes);
    // The hash is checked before anything is sent, so a file that is not the
    // one the caller meant to send never leaves this machine.
    if (json.getString(args, "expectedFileSha256")) |expected| {
        if (!std.ascii.eqlIgnoreCase(expected, hash)) {
            return api.fail(ctx, "File SHA-256 mismatch: expected {s}, got {s}.", .{ expected, hash });
        }
    }
    const content_type = json.getString(args, "contentType") orelse "application/octet-stream";
    const field = json.getString(args, "multipartField");
    // A form is posted; the file itself replaces what is at the URL.
    const method_name = json.getString(args, "method") orelse (if (field != null) "POST" else "PUT");
    const method: std.http.Method = if (std.mem.eql(u8, method_name, "POST")) .POST else .PUT;

    var body: []const u8 = bytes;
    var headers: []const web.Header = undefined;
    if (field) |field_name| {
        const boundary = boundaryFor(ctx) catch "nanomcp-boundary";
        body = buildMultipart(ctx, boundary, field_name, source, content_type, bytes) catch |err| {
            return api.fail(ctx, "{s}", .{api.describeError(ctx.a, err)});
        };
        // The body is a form now, so it says so whatever the caller asked for.
        headers = requestHeaders(ctx, args, "Content-Type", multipartType(ctx.a, boundary), true);
    } else {
        headers = requestHeaders(ctx, args, "Content-Type", content_type, false);
    }

    var client = web.Client.init(ctx.a, ctx.io);
    defer client.deinit();
    client.timeout = .fromMilliseconds(timeoutMs(args));
    const answer = client.send(method, raw_url, headers, body) catch |err| {
        return api.fail(ctx, "Upload failed: {s}", .{@errorName(err)});
    };
    // The answer's memory belongs to the request's arena, which is freed
    // when the request ends, so it is not freed here: the payload carries
    // part of it.
    if (!answer.ok()) {
        return api.fail(ctx, "Upload failed with HTTP {d}: {s}", .{ answer.status, firstChars(answer.body) });
    }

    var payload: json.J = .object(ctx.a);
    payload.put("ok", .boolean(ctx.a, true));
    payload.put("action", .str(ctx.a, "upload_url"));
    payload.put("url", .str(ctx.a, raw_url));
    payload.put("method", .str(ctx.a, if (method == .POST) "POST" else "PUT"));
    payload.put("path", .str(ctx.a, source));
    payload.put("status", .int(ctx.a, answer.status));
    payload.put("bytesSent", .int(ctx.a, @intCast(bytes.len)));
    payload.put("sha256", .str(ctx.a, hash));
    payload.put("responseText", .str(ctx.a, cutResponse(ctx.a, answer.body)));
    return api.okPretty(ctx, payload.v);
}

/// Whether a URL is one this tool may talk to.
fn isHttpScheme(scheme: []const u8) bool {
    return std.ascii.eqlIgnoreCase(scheme, "http") or std.ascii.eqlIgnoreCase(scheme, "https");
}

/// How long a request may take, whatever the caller asked for.
fn timeoutMs(args: json.Value) i64 {
    return std.math.clamp(json.getInt(args, "timeoutMs") orelse default_timeout_ms, 1000, 120000);
}

/// The headers the caller asked for, with one of the action's own added.
///
/// The action's own header wins when it has to: a multipart body has to say
/// that it is one. Otherwise the caller's header is left alone, so a caller
/// that set a content type of its own keeps it.
fn requestHeaders(
    ctx: api.Context,
    args: json.Value,
    name: ?[]const u8,
    value: []const u8,
    replace: bool,
) []const web.Header {
    var list: std.ArrayList(web.Header) = .empty;
    if (json.getObject(args, "headers")) |given| {
        var it = given.iterator();
        while (it.next()) |field| {
            const text = switch (field.value_ptr.*) {
                .string => |s| s,
                else => continue,
            };
            if (name != null and replace and std.ascii.eqlIgnoreCase(field.key_ptr.*, name.?)) continue;
            list.append(ctx.a, .{ .name = field.key_ptr.*, .value = text }) catch break;
        }
    }
    if (name) |header_name| {
        if (replace or !hasHeader(list.items, header_name)) {
            list.append(ctx.a, .{ .name = header_name, .value = value }) catch {};
        }
    }
    return list.items;
}

/// Whether a header of that name is among them.
fn hasHeader(headers: []const web.Header, name: []const u8) bool {
    for (headers) |header| {
        if (std.ascii.eqlIgnoreCase(header.name, name)) return true;
    }
    return false;
}

/// A multipart body that carries the file as one part.
fn buildMultipart(
    ctx: api.Context,
    boundary: []const u8,
    field: []const u8,
    source: []const u8,
    content_type: []const u8,
    bytes: []const u8,
) ![]u8 {
    var body: std.Io.Writer.Allocating = .init(ctx.a);
    const writer = &body.writer;
    try writer.print("--{s}\r\n", .{boundary});
    try writer.print("Content-Disposition: form-data; name=\"{s}\"; filename=\"{s}\"\r\n", .{ field, std.fs.path.basename(source) });
    try writer.print("Content-Type: {s}\r\n\r\n", .{content_type});
    try writer.writeAll(bytes);
    try writer.print("\r\n--{s}--\r\n", .{boundary});
    return body.toOwnedSlice();
}

/// The boundary a multipart body is marked with.
fn multipartType(a: std.mem.Allocator, boundary: []const u8) []const u8 {
    return std.fmt.allocPrint(a, "multipart/form-data; boundary={s}", .{boundary}) catch "multipart/form-data";
}

/// A boundary that the file's own bytes are very unlikely to hold.
fn boundaryFor(ctx: api.Context) ![]const u8 {
    const now = Io.Timestamp.now(ctx.io, .awake).nanoseconds;
    return std.fmt.allocPrint(ctx.a, "nanomcp-{x}", .{@as(u64, @intCast(now))});
}

/// The start of an answer, for a message about a failure.
fn firstChars(body: []const u8) []const u8 {
    if (body.len <= max_error_chars) return body;
    return body[0..max_error_chars];
}

/// An answer as it is reported back, cut when it is too long to read.
fn cutResponse(a: std.mem.Allocator, body: []const u8) []const u8 {
    if (body.len <= max_response_chars) return body;
    return std.fmt.allocPrint(a, "{s}... [truncated]", .{body[0..max_response_chars]}) catch body[0..max_response_chars];
}

/// A server that answers one request, so a URL action has something real to
/// talk to.
const OneShot = struct {
    server: Io.net.Server,
    thread: std.Thread,
    /// What the request looked like when it arrived.
    seen: std.ArrayList(u8) = .empty,

    /// Starts a server that will answer one request with \"reply\".
    fn start(a: std.mem.Allocator, io: Io, reply: []const u8) !*OneShot {
        const self = try a.create(OneShot);
        self.* = .{ .server = undefined, .thread = undefined };
        const address: Io.net.IpAddress = .{ .ip4 = Io.net.Ip4Address.loopback(0) };
        self.server = try address.listen(io, .{});
        self.thread = std.Thread.spawn(.{}, serveOnce, .{ io, &self.server, reply, &self.seen }) catch |err| {
            self.server.deinit(io);
            return err;
        };
        return self;
    }

    /// The address the server is listening on.
    fn url(self: *OneShot, a: std.mem.Allocator) ![]const u8 {
        return std.fmt.allocPrint(a, "http://127.0.0.1:{d}/", .{self.server.socket.address.ip4.port});
    }

    /// Waits for the answer to be sent, and lets go of the server.
    fn finish(self: *OneShot, io: Io) void {
        self.thread.join();
        self.server.deinit(io);
    }
};

/// Answers one request and hangs up.
fn serveOnce(io: Io, server: *Io.net.Server, reply: []const u8, request: *std.ArrayList(u8)) void {
    var stream = server.accept(io) catch return;
    defer stream.close(io);
    var buffer: [4096]u8 = undefined;
    var reader = stream.reader(io, &buffer);
    // The head, up to the blank line that ends it.
    while (true) {
        const byte = reader.interface.takeByte() catch break;
        request.append(std.testing.allocator, byte) catch break;
        if (request.items.len >= 4 and std.mem.endsWith(u8, request.items, "\r\n\r\n")) break;
    }
    // The body, when the head says how much of it there is.
    if (contentLength(request.items)) |length| {
        var body: [64 * 1024]u8 = undefined;
        var read: usize = 0;
        while (read < body.len and read < length) {
            const got = reader.interface.readSliceShort(body[read..@min(body.len, length)]) catch break;
            if (got == 0) break;
            read += got;
        }
        request.appendSlice(std.testing.allocator, body[0..read]) catch {};
    }
    var out: [4096]u8 = undefined;
    var writer = stream.writer(io, &out);
    writer.interface.writeAll(reply) catch return;
    writer.interface.flush() catch return;
}

/// How long the body of a request says it is.
fn contentLength(head: []const u8) ?usize {
    var lines = std.mem.splitScalar(u8, head, '\n');
    while (lines.next()) |line| {
        if (std.ascii.findIgnoreCase(line, "content-length:") == null) continue;
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        const text = std.mem.trim(u8, line[colon + 1 ..], " \t\r");
        return std.fmt.parseInt(usize, text, 10) catch null;
    }
    return null;
}

/// Whether the text holds the words, whatever their case.
fn holds(text: []const u8, words: []const u8) bool {
    return std.ascii.findIgnoreCase(text, words) != null;
}

test "a file is fetched from a URL and put where it was asked for" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fs.path.join(a, &.{ ".zig-cache", "tmp", &tmp.sub_path });
    try Io.Dir.cwd().createDirPath(std.testing.io, dir);

    const one = try OneShot.start(a, std.testing.io, "HTTP/1.1 200 OK\r\nContent-Length: 11\r\nContent-Type: text/plain\r\n\r\nhello world");
    const ctx: api.Context = .{ .a = a, .io = std.testing.io };
    const outcome = download(ctx, try json.parse(a, try std.fmt.allocPrint(a, "{{\"action\":\"download_url\",\"url\":\"{s}file.txt\",\"path\":\"{s}/got.txt\"}}", .{ try one.url(a), dir })));
    one.finish(std.testing.io);
    defer one.seen.deinit(std.testing.allocator);

    try std.testing.expect(!outcome.is_error);
    const payload = outcome.structured.?;
    try std.testing.expectEqual(@as(i64, 200), json.getInt(payload, "status").?);
    try std.testing.expectEqual(@as(i64, 11), json.getInt(payload, "bytesWritten").?);
    try std.testing.expectEqualStrings("text/plain", json.getString(payload, "contentType").?);
    try std.testing.expectEqualStrings(api.sha256Hex(a, "hello world"), json.getString(payload, "sha256").?);
    // The file is on the machine, with what the server sent.
    const bytes = try api.readWholeFile(ctx, try std.fs.path.join(a, &.{ dir, "got.txt" }), 100);
    try std.testing.expectEqualStrings("hello world", bytes);
    // The server saw a GET for it.
    try std.testing.expect(std.mem.indexOf(u8, one.seen.items, "GET /file.txt") != null);
}

/// Whether the directory holds a file a download left behind.
fn holdsPartFile(io: Io, dir_path: []const u8) !bool {
    var dir = try Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true });
    defer dir.close(io);
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (std.mem.endsWith(u8, entry.name, ".part")) return true;
    }
    return false;
}

test "a download that is not what was asked for leaves what was there alone" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fs.path.join(a, &.{ ".zig-cache", "tmp", &tmp.sub_path });
    try Io.Dir.cwd().createDirPath(std.testing.io, dir);

    const ctx: api.Context = .{ .a = a, .io = std.testing.io };
    const kept = try std.fs.path.join(a, &.{ dir, "kept.txt" });
    try api.writeWholeFile(ctx, kept, "what was here", .overwrite);

    const one = try OneShot.start(a, std.testing.io, "HTTP/1.1 200 OK\r\nContent-Length: 11\r\nContent-Type: text/plain\r\n\r\nhello world");
    // The caller said the file that is there could be replaced, and the
    // bytes that arrive turn out not to be the ones that were asked for.
    const outcome = download(ctx, try json.parse(a, try std.fmt.allocPrint(a, "{{\"action\":\"download_url\",\"url\":\"{s}file.txt\",\"path\":\"{s}\",\"overwrite\":true,\"expectedFileSha256\":\"0000\"}}", .{ try one.url(a), kept })));
    one.finish(std.testing.io);
    defer one.seen.deinit(std.testing.allocator);

    try std.testing.expect(outcome.is_error);
    try std.testing.expect(std.mem.indexOf(u8, outcome.text, "SHA-256 mismatch") != null);
    // The file that was there is still what it was, and nothing half-written
    // is left beside it.
    try std.testing.expectEqualStrings("what was here", try api.readWholeFile(ctx, kept, 100));
    try std.testing.expect(!try holdsPartFile(std.testing.io, dir));
}

test "a file that is not the one to send is refused before anything is sent" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fs.path.join(a, &.{ ".zig-cache", "tmp", &tmp.sub_path });
    try Io.Dir.cwd().createDirPath(std.testing.io, dir);
    var file = try Io.Dir.cwd().createFile(std.testing.io, try std.fs.path.join(a, &.{ dir, "up.txt" }), .{ .truncate = true });
    try file.writeStreamingAll(std.testing.io, "payload bytes");
    file.close(std.testing.io);

    const ctx: api.Context = .{ .a = a, .io = std.testing.io };
    // Nothing is listening on that port, so a call that got as far as the
    // network would fail in other words than these.
    const outcome = upload(ctx, try json.parse(a, try std.fmt.allocPrint(a, "{{\"action\":\"upload_url\",\"url\":\"http://127.0.0.1:1/put\",\"path\":\"{s}/up.txt\",\"expectedFileSha256\":\"0000\"}}", .{dir})));
    try std.testing.expect(outcome.is_error);
    try std.testing.expect(std.mem.indexOf(u8, outcome.text, "File SHA-256 mismatch") != null);
}

test "a file is sent to a URL" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fs.path.join(a, &.{ ".zig-cache", "tmp", &tmp.sub_path });
    try Io.Dir.cwd().createDirPath(std.testing.io, dir);
    var file = try Io.Dir.cwd().createFile(std.testing.io, try std.fs.path.join(a, &.{ dir, "up.txt" }), .{ .truncate = true });
    try file.writeStreamingAll(std.testing.io, "payload bytes");
    file.close(std.testing.io);

    const one = try OneShot.start(a, std.testing.io, "HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok");
    const ctx: api.Context = .{ .a = a, .io = std.testing.io };
    const outcome = upload(ctx, try json.parse(a, try std.fmt.allocPrint(a, "{{\"action\":\"upload_url\",\"url\":\"{s}put\",\"path\":\"{s}/up.txt\"}}", .{ try one.url(a), dir })));
    one.finish(std.testing.io);
    defer one.seen.deinit(std.testing.allocator);

    try std.testing.expect(!outcome.is_error);
    const payload = outcome.structured.?;
    try std.testing.expectEqual(@as(i64, 200), json.getInt(payload, "status").?);
    try std.testing.expectEqual(@as(i64, 13), json.getInt(payload, "bytesSent").?);
    try std.testing.expectEqualStrings("ok", json.getString(payload, "responseText").?);
    try std.testing.expectEqualStrings(api.sha256Hex(a, "payload bytes"), json.getString(payload, "sha256").?);
    // The server saw the file, and the whole of it.
    try std.testing.expect(std.mem.indexOf(u8, one.seen.items, "PUT /put ") != null);
    try std.testing.expect(holds(one.seen.items, "content-length: 13"));
    try std.testing.expect(std.mem.indexOf(u8, one.seen.items, "payload bytes") != null);
}

test "a file is sent as a form when a field is named" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fs.path.join(a, &.{ ".zig-cache", "tmp", &tmp.sub_path });
    try Io.Dir.cwd().createDirPath(std.testing.io, dir);
    var file = try Io.Dir.cwd().createFile(std.testing.io, try std.fs.path.join(a, &.{ dir, "up.txt" }), .{ .truncate = true });
    try file.writeStreamingAll(std.testing.io, "payload bytes");
    file.close(std.testing.io);

    const one = try OneShot.start(a, std.testing.io, "HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok");
    const ctx: api.Context = .{ .a = a, .io = std.testing.io };
    const outcome = upload(ctx, try json.parse(a, try std.fmt.allocPrint(a, "{{\"action\":\"upload_url\",\"url\":\"{s}form\",\"path\":\"{s}/up.txt\",\"multipartField\":\"file\"}}", .{ try one.url(a), dir })));
    one.finish(std.testing.io);
    defer one.seen.deinit(std.testing.allocator);

    try std.testing.expect(!outcome.is_error);
    // A form is posted, and the request says what it is.
    try std.testing.expectEqualStrings("POST", json.getString(outcome.structured.?, "method").?);
    try std.testing.expect(holds(one.seen.items, "multipart/form-data; boundary="));
    try std.testing.expect(holds(one.seen.items, "name=\"file\""));
    try std.testing.expect(holds(one.seen.items, "filename=\"up.txt\""));
    try std.testing.expect(std.mem.indexOf(u8, one.seen.items, "payload bytes") != null);
}
