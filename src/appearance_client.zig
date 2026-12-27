//! Minimal read-only appearance client for Pearl's settings socket.
//!
//! Transport is newline-delimited JSON over the Aqueous IPC socket (to learn
//! the session token) and then `$XDG_RUNTIME_DIR/pearl/<session>/settings.sock`.
//! The handshake is a short blocking exchange; after that the socket is
//! non-blocking and pumped from a GLib timeout. Missing sockets fall back
//! silently and retry periodically.
const std = @import("std");
const glib = @import("glib2");
const gio = @import("gio2");

const log = std.log.scoped(.snapper_appearance);
const a = std.heap.c_allocator;

pub const Changed = *const fn (context: *anyopaque, appearance: std.json.Value) void;

/// Extracts the session token from an Aqueous IPC hello response. Accepts both
/// the flat `result.session` shape and Pearl's `result.hello.session` shape.
pub fn sessionFromAqueousHello(allocator: std.mem.Allocator, line: []const u8) ![32]u8 {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const parsed = std.json.parseFromSlice(std.json.Value, arena.allocator(), line, .{}) catch return error.InvalidResponse;
    const root = parsed.value;
    if (root != .object) return error.InvalidResponse;
    const ok = root.object.get("ok") orelse return error.InvalidResponse;
    if (ok != .bool or !ok.bool) return error.Rejected;
    const result = root.object.get("result") orelse return error.InvalidResponse;
    if (result != .object) return error.InvalidResponse;
    var value = result.object.get("session");
    if (value == null) {
        if (result.object.get("hello")) |hello| {
            if (hello == .object) value = hello.object.get("session");
        }
    }
    const session_value = value orelse return error.InvalidResponse;
    if (session_value != .string or session_value.string.len != 32) return error.InvalidSession;
    var token: [32]u8 = undefined;
    @memcpy(&token, session_value.string);
    for (token) |ch| {
        if (!std.ascii.isDigit(ch) and !(ch >= 'a' and ch <= 'f')) return error.InvalidSession;
    }
    return token;
}

/// Frames newline-delimited JSON. Kept separate from socket ownership so the
/// framing contract is unit tested headlessly.
pub const Framer = struct {
    buffer: std.ArrayList(u8) = .empty,
    current: std.ArrayList(u8) = .empty,
    limit: usize = 4 * 1024 * 1024,

    pub fn deinit(self: *Framer, allocator: std.mem.Allocator) void {
        self.buffer.deinit(allocator);
        self.current.deinit(allocator);
    }

    pub fn push(self: *Framer, allocator: std.mem.Allocator, bytes: []const u8) !void {
        if (self.buffer.items.len + bytes.len > self.limit) return error.FrameTooLarge;
        try self.buffer.appendSlice(allocator, bytes);
    }

    /// Returns the next complete line (without the newline), copied into an
    /// internal buffer so it stays valid until the following call.
    pub fn next(self: *Framer, allocator: std.mem.Allocator) !?[]const u8 {
        const idx = std.mem.indexOfScalar(u8, self.buffer.items, '\n') orelse return null;
        self.current.clearRetainingCapacity();
        try self.current.appendSlice(allocator, self.buffer.items[0..idx]);
        const rest_len = self.buffer.items.len - idx - 1;
        std.mem.copyForwards(u8, self.buffer.items[0..rest_len], self.buffer.items[idx + 1 ..]);
        self.buffer.shrinkRetainingCapacity(rest_len);
        return self.current.items;
    }

    pub fn peek(self: *const Framer) []const u8 {
        return self.buffer.items;
    }
};

fn env(name: [*:0]const u8) ?[]const u8 {
    const raw = glib.getenv(name) orelse return null;
    const value = std.mem.span(raw);
    return if (value.len == 0) null else value;
}

fn displayPath(allocator: std.mem.Allocator, runtime: []const u8, display: []const u8) ![:0]u8 {
    if (display.len == 0 or std.mem.indexOfScalar(u8, display, 0) != null or std.mem.indexOfScalar(u8, display, '"') != null) return error.InvalidDisplay;
    if (display[0] == '/') return allocator.dupeSentinel(u8, display, 0);
    return std.fmt.allocPrintSentinel(allocator, "{s}/{s}", .{ runtime, display }, 0);
}

fn isErr(err: ?*glib.Error, code: gio.IOErrorEnum) bool {
    return if (err) |e| e.matches(gio.ioErrorQuark(), @backingInt(code)) != 0 else false;
}

pub const Client = struct {
    context: *anyopaque,
    changed: Changed,
    runtime: [:0]u8,
    display: [:0]u8,
    aqueous: [:0]u8,
    socket: ?*gio.Socket = null,
    poll_id: c_uint = 0,
    retry_id: c_uint = 0,
    framer: Framer = .{},
    out: std.ArrayList(u8) = .empty,
    out_offset: usize = 0,
    session: [32]u8 = undefined,
    epoch: ?[32]u8 = null,
    next_id: u64 = 2,
    stopped: bool = false,

    /// Returns null when the session has no shell socket environment (standalone
    /// or tests); connection failures keep the client alive with a retry timer.
    pub fn start(context: *anyopaque, changed: Changed) ?*Client {
        const runtime = env("XDG_RUNTIME_DIR") orelse return null;
        const display_env = env("WAYLAND_DISPLAY") orelse "wayland-0";
        const aq_env = env("AQUEOUS_SOCKET") orelse return null;
        const runtime_z = a.dupeSentinel(u8, runtime, 0) catch return null;
        errdefer a.free(runtime_z);
        const display_z = displayPath(a, runtime, display_env) catch return null;
        errdefer a.free(display_z);
        const aq_z = a.dupeSentinel(u8, aq_env, 0) catch return null;
        errdefer a.free(aq_z);
        const self = a.create(Client) catch return null;
        self.* = .{
            .context = context,
            .changed = changed,
            .runtime = runtime_z,
            .display = display_z,
            .aqueous = aq_z,
        };
        self.connect() catch |err| {
            log.debug("appearance socket unavailable ({s}); retrying", .{@errorName(err)});
            if (!self.stopped) self.scheduleRetry();
        };
        return self;
    }

    pub fn stop(self: *Client) void {
        self.stopped = true;
        if (self.poll_id != 0) _ = glib.Source.remove(self.poll_id);
        if (self.retry_id != 0) _ = glib.Source.remove(self.retry_id);
        self.poll_id = 0;
        self.retry_id = 0;
        self.closeSocket();
        self.framer.deinit(a);
        self.out.deinit(a);
        a.free(self.runtime);
        a.free(self.display);
        a.free(self.aqueous);
        a.destroy(self);
    }

    fn closeSocket(self: *Client) void {
        if (self.poll_id != 0) {
            _ = glib.Source.remove(self.poll_id);
            self.poll_id = 0;
        }
        if (self.socket) |s| {
            _ = s.close(null);
            s.unref();
        }
        self.socket = null;
        self.framer.buffer.clearRetainingCapacity();
        self.out.clearRetainingCapacity();
        self.out_offset = 0;
        self.epoch = null;
    }

    fn scheduleRetry(self: *Client) void {
        if (self.stopped or self.retry_id != 0) return;
        self.retry_id = glib.timeoutAdd(3000, retryTick, self);
    }

    fn retryTick(data: ?*anyopaque) callconv(.c) c_int {
        const self: *Client = @ptrCast(@alignCast(data.?));
        self.retry_id = 0;
        if (self.stopped) return 0;
        self.closeSocket();
        self.connect() catch |err| {
            log.debug("appearance reconnect failed: {s}", .{@errorName(err)});
            self.scheduleRetry();
        };
        return 0;
    }

    fn connectSocket(path: [:0]const u8) !*gio.Socket {
        var err: ?*glib.Error = null;
        defer if (err) |e| e.free();
        const s = gio.Socket.new(.unix, .stream, .default, &err) orelse return error.Socket;
        errdefer s.unref();
        s.setTimeout(500);
        const addr = gio.UnixSocketAddress.new(path.ptr);
        defer addr.unref();
        if (s.connect(addr.as(gio.SocketAddress), null, &err) == 0) return error.Connect;
        return s;
    }

    fn sendAll(socket: *gio.Socket, bytes: []const u8) !void {
        var offset: usize = 0;
        while (offset < bytes.len) {
            var err: ?*glib.Error = null;
            const n = socket.send(bytes.ptr + offset, bytes.len - offset, null, &err);
            if (err) |e| e.free();
            if (n <= 0) return error.Write;
            offset += @intCast(n);
        }
    }

    fn recvLine(self: *Client, socket: *gio.Socket) ![]u8 {
        while (true) {
            if (try self.framer.next(a)) |line| return a.dupe(u8, line);
            var buf: [4096]u8 = undefined;
            var err: ?*glib.Error = null;
            const n = socket.receive(&buf, buf.len, null, &err);
            if (n < 0) {
                if (isErr(err, .would_block)) {
                    if (err) |e| e.free();
                    continue;
                }
                if (err) |e| e.free();
                return error.Read;
            }
            if (err) |e| e.free();
            if (n == 0) return error.Eof;
            try self.framer.push(a, buf[0..@intCast(n)]);
        }
    }

    fn connect(self: *Client) !void {
        self.closeSocket();
        // 1. Aqueous IPC hello -> session token.
        const aq = try connectSocket(self.aqueous);
        defer {
            _ = aq.close(null);
            aq.unref();
        }
        try sendAll(aq, "{\"ipc\":1,\"id\":\"1\",\"op\":\"hello\",\"params\":{}}\n");
        const aq_line = try self.recvLine(aq);
        defer a.free(aq_line);
        self.session = try sessionFromAqueousHello(a, aq_line);

        // 2. Settings socket hello -> epoch, capabilities and initial appearance.
        const path = try std.fmt.allocPrintSentinel(a, "{s}/pearl/{s}/settings.sock", .{ self.runtime, self.session[0..] }, 0);
        defer a.free(path);
        const sock = try connectSocket(path);
        errdefer {
            _ = sock.close(null);
            sock.unref();
        }
        self.socket = sock;

        const hello = try std.fmt.allocPrint(a, "{{\"settings\":1,\"id\":\"1\",\"session\":\"{s}\",\"display\":\"{s}\",\"op\":\"hello\"}}\n", .{ self.session[0..], self.display[0..] });
        defer a.free(hello);
        try sendAll(sock, hello);
        const hello_line = try self.recvLine(sock);
        defer a.free(hello_line);

        var arena = std.heap.ArenaAllocator.init(a);
        defer arena.deinit();
        const parsed = std.json.parseFromSlice(std.json.Value, arena.allocator(), hello_line, .{}) catch return error.InvalidResponse;
        const root = parsed.value;
        if (root != .object) return error.InvalidResponse;
        if (root.object.get("ok")) |ok| {
            if (ok != .bool or !ok.bool) return error.Rejected;
        } else return error.InvalidResponse;
        const result = root.object.get("result") orelse return error.InvalidResponse;
        if (result != .object) return error.InvalidResponse;
        const epoch_value = result.object.get("epoch") orelse return error.InvalidResponse;
        if (epoch_value != .string or epoch_value.string.len != 32) return error.InvalidResponse;
        var epoch: [32]u8 = undefined;
        @memcpy(&epoch, epoch_value.string);
        self.epoch = epoch;
        if (result.object.get("appearance")) |appearance| {
            if (appearance == .object) self.changed(self.context, appearance);
        }

        // 3. Subscribe to appearance read-only page changes, then go async.
        const enter = try std.fmt.allocPrint(a, "{{\"settings\":1,\"id\":\"2\",\"session\":\"{s}\",\"display\":\"{s}\",\"epoch\":\"{s}\",\"op\":\"page.enter\",\"params\":{{\"page\":\"appearance\"}}}}\n", .{ self.session[0..], self.display[0..], epoch[0..] });
        defer a.free(enter);
        try sendAll(sock, enter);
        sock.setBlocking(0);
        self.next_id = 3;
        if (self.poll_id == 0) self.poll_id = glib.timeoutAdd(200, pollTick, self);
    }

    fn sendPing(self: *Client) void {
        const sock = self.socket orelse return;
        const epoch = self.epoch orelse return;
        const frame = std.fmt.allocPrint(a, "{{\"settings\":1,\"id\":\"{d}\",\"session\":\"{s}\",\"display\":\"{s}\",\"epoch\":\"{s}\",\"op\":\"ping\"}}\n", .{ self.next_id, self.session[0..], self.display[0..], epoch[0..] }) catch return;
        defer a.free(frame);
        self.next_id += 1;
        if (self.out_offset < self.out.items.len) {
            self.out.appendSlice(a, frame) catch return;
        } else {
            self.out.clearRetainingCapacity();
            self.out_offset = 0;
            self.out.appendSlice(a, frame) catch return;
        }
        self.flushOut(sock);
    }

    fn flushOut(self: *Client, sock: *gio.Socket) void {
        while (self.out_offset < self.out.items.len) {
            var err: ?*glib.Error = null;
            const n = sock.send(self.out.items.ptr + self.out_offset, self.out.items.len - self.out_offset, null, &err);
            if (n < 0) {
                const would_block = isErr(err, .would_block);
                if (err) |e| e.free();
                if (would_block) return;
                self.closeSocket();
                self.scheduleRetry();
                return;
            }
            if (err) |e| e.free();
            if (n == 0) return;
            self.out_offset += @intCast(n);
        }
        self.out.clearRetainingCapacity();
        self.out_offset = 0;
    }

    fn pollTick(data: ?*anyopaque) callconv(.c) c_int {
        const self: *Client = @ptrCast(@alignCast(data.?));
        if (self.stopped) return 0;
        self.pump() catch |err| {
            log.debug("appearance connection ended: {s}", .{@errorName(err)});
            self.closeSocket();
            self.scheduleRetry();
            return 0;
        };
        return 1;
    }

    fn pump(self: *Client) !void {
        const sock = self.socket orelse return error.Disconnected;
        if (self.out_offset < self.out.items.len) self.flushOut(sock);
        if (self.socket == null) return;
        while (true) {
            var buf: [8192]u8 = undefined;
            var err: ?*glib.Error = null;
            const n = sock.receive(&buf, buf.len, null, &err);
            if (n < 0) {
                const would_block = isErr(err, .would_block);
                if (err) |e| e.free();
                if (would_block) break;
                return error.Read;
            }
            if (err) |e| e.free();
            if (n == 0) return error.Eof;
            try self.framer.push(a, buf[0..@intCast(n)]);
            while (try self.framer.next(a)) |line| {
                self.processLine(line) catch |process_err| {
                    log.debug("appearance frame ignored: {s}", .{@errorName(process_err)});
                };
                // processLine may close the socket on failure; stop if so.
                if (self.socket == null) return;
            }
        }
    }

    fn processLine(self: *Client, line: []const u8) !void {
        var arena = std.heap.ArenaAllocator.init(a);
        defer arena.deinit();
        const parsed = std.json.parseFromSlice(std.json.Value, arena.allocator(), line, .{}) catch return error.InvalidResponse;
        const root = parsed.value;
        if (root != .object) return error.InvalidResponse;
        if (root.object.get("event")) |event| {
            if (event != .string) return error.InvalidResponse;
            // Lock changes do not alter appearance; everything else refreshes.
            if (!std.mem.eql(u8, event.string, "lock.changed")) self.sendPing();
            return;
        }
        if (root.object.get("ok")) |ok| {
            if (ok != .bool or !ok.bool) return error.Rejected;
        }
        const result = root.object.get("result") orelse return;
        if (result != .object) return;
        if (result.object.get("appearance")) |appearance| {
            if (appearance == .object) self.changed(self.context, appearance);
        }
    }
};

test "aqueous hello session extraction accepts both response shapes" {
    const flat = "{\"ipc\":1,\"id\":\"1\",\"ok\":true,\"result\":{\"session\":\"0123456789abcdef0123456789abcdef\"}}";
    const token = try sessionFromAqueousHello(std.testing.allocator, flat);
    try std.testing.expectEqualStrings("0123456789abcdef0123456789abcdef", &token);
    const nested = "{\"ipc\":1,\"id\":\"1\",\"ok\":true,\"result\":{\"hello\":{\"session\":\"fedcba9876543210fedcba9876543210\"}}}";
    try std.testing.expectEqualStrings("fedcba9876543210fedcba9876543210", &(try sessionFromAqueousHello(std.testing.allocator, nested)));
    try std.testing.expectError(error.Rejected, sessionFromAqueousHello(std.testing.allocator, "{\"ok\":false,\"result\":{}}"));
    try std.testing.expectError(error.InvalidSession, sessionFromAqueousHello(std.testing.allocator, "{\"ok\":true,\"result\":{\"session\":\"short\"}}"));
}

test "framer splits newline-delimited frames and enforces the limit" {
    const allocator = std.testing.allocator;
    var framer: Framer = .{ .limit = 64 };
    defer framer.deinit(allocator);
    try framer.push(allocator, "{\"a\":1}\n{\"b\"");
    try std.testing.expectEqualStrings("{\"a\":1}", (try framer.next(allocator)).?);
    try std.testing.expect((try framer.next(allocator)) == null);
    try std.testing.expectEqualStrings("{\"b\"", framer.peek());
    try framer.push(allocator, ":2}\n");
    try std.testing.expectEqualStrings("{\"b\":2}", (try framer.next(allocator)).?);
    try std.testing.expect((try framer.next(allocator)) == null);
    var big: [65]u8 = undefined;
    @memset(&big, 'x');
    try std.testing.expectError(error.FrameTooLarge, framer.push(allocator, &big));
}
