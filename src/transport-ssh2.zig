const std = @import("std");

const c = @import("c");
const ssh2 = @import("ssh2");

const auth = @import("auth.zig");
const cancellation = @import("cancellation.zig");
const errors = @import("errors.zig");
const file = @import("file.zig");
const logging = @import("logging.zig");
const once = @import("once.zig");
const transport_socket = @import("transport-socket.zig");
const transport_waiter = @import("transport-waiter.zig");

const default_eagain_delay_ns: u64 = 100_000;

// max timeout for writing on the proxy jump case; this means *fully stalled* so just a slow server
// that responds slowly but consistently w/in the timeout isnt going to trip this. think this
// case really only happened w/ srl in a test (`test "driver-netconf proxy-jump large rpc"`).
const proxied_write_stall_timeout_ns: u64 = 30_000_000_000;

fn libssh2Initialize() c_int {
    return ssh2.libssh2_init(0);
}

var libssh2_init_once: once.Once(libssh2Initialize) = .{};

fn libssh2ChannelOpenSession(session: ?*ssh2.LIBSSH2_SESSION) ?*ssh2.LIBSSH2_CHANNEL {
    const channel_type = "session";

    return ssh2.libssh2_channel_open_ex(
        session,
        channel_type.ptr,
        channel_type.len,
        ssh2.LIBSSH2_CHANNEL_WINDOW_DEFAULT,
        ssh2.LIBSSH2_CHANNEL_PACKET_DEFAULT,
        null,
        0,
    );
}

fn libssh2ChannelOpenProxySession(
    session: ?*ssh2.LIBSSH2_SESSION,
    host: [:0]u8,
    port: c_int,
) ?*ssh2.LIBSSH2_CHANNEL {
    return ssh2.libssh2_channel_direct_tcpip_ex(
        session,
        host,
        port,
        "127.0.0.1",
        0,
    );
}

fn libssh2ChannelRequestPty(channel: ?*ssh2.LIBSSH2_CHANNEL) c_int {
    const term_type = "xterm";
    const term_modes = [_]u8{
        53,
        0,
        0,
        0,
        1,
        0,
    };

    return ssh2.libssh2_channel_request_pty_ex(
        channel,
        term_type.ptr,
        term_type.len,
        &term_modes[0],
        term_modes.len,
        ssh2.LIBSSH2_TERM_WIDTH,
        ssh2.LIBSSH2_TERM_HEIGHT,
        ssh2.LIBSSH2_TERM_WIDTH_PX,
        ssh2.LIBSSH2_TERM_HEIGHT_PX,
    );
}

fn libssh2ChannelProcessStartup(channel: ?*ssh2.LIBSSH2_CHANNEL, netconf: bool) c_int {
    var request: []const u8 = "shell";
    var message: [*c]const u8 = null;
    var message_len: usize = 0;

    if (netconf) {
        request = "subsystem";
        message = "netconf";
        message_len = 7;
    }

    return ssh2.libssh2_channel_process_startup(
        channel,
        request.ptr,
        @intCast(request.len),
        message,
        @intCast(message_len),
    );
}

fn libssh2DisconnectSession(
    io: std.Io,
    session: ?*ssh2.LIBSSH2_SESSION,
    log: logging.Logger,
) void {
    var counter: usize = 0;

    while (true) {
        const rc = ssh2.libssh2_session_disconnect(session, "closing");

        if (rc == 0) {
            break;
        } else if (rc == ssh2.LIBSSH2_ERROR_EAGAIN) {
            counter += 1;

            if (counter > 25) {
                // to prevent blocking here
                log.debug("eagain too many times freeing ssh2 session", .{});

                break;
            }

            // zlint-disable suppressed-errors - only for backoff, not ideal but ok...
            io.sleep(
                .{
                    .nanoseconds = default_eagain_delay_ns,
                },
                .awake,
            ) catch {};

            continue;
        } else {
            log.critical("failed freeing ssh2 session", .{});

            break;
        }
    }
}

fn libssh2FreeSession(
    io: std.Io,
    session: ?*ssh2.LIBSSH2_SESSION,
    log: logging.Logger,
) void {
    var counter: usize = 0;

    while (true) {
        const rc = ssh2.libssh2_session_free(session);

        if (rc == 0) {
            break;
        } else if (rc == ssh2.LIBSSH2_ERROR_EAGAIN) {
            counter += 1;

            if (counter > 25) {
                // to prevent blocking here
                log.debug("eagain too many times freeing ssh2 session", .{});

                break;
            }

            // zlint-disable suppressed-errors - only for backoff, not ideal but ok...
            io.sleep(
                .{
                    .nanoseconds = default_eagain_delay_ns,
                },
                .awake,
            ) catch {};

            continue;
        } else {
            log.critical("failed freeing ssh2 session", .{});

            break;
        }
    }
}

fn libssh2CloseChannel(
    io: std.Io,
    chan: ?*ssh2.LIBSSH2_CHANNEL,
    log: logging.Logger,
) void {
    var counter: usize = 0;

    while (true) {
        const rc = ssh2.libssh2_channel_close(chan);

        if (rc == 0) {
            break;
        } else if (rc == ssh2.LIBSSH2_ERROR_EAGAIN) {
            counter += 1;

            if (counter > 250) {
                // to prevent blocking here
                log.debug("eagain too many times closing ssh2 channel", .{});

                break;
            }

            // zlint-disable suppressed-errors - only for backoff, not ideal but ok...
            io.sleep(
                .{
                    .nanoseconds = default_eagain_delay_ns,
                },
                .awake,
            ) catch {};

            continue;
        } else {
            log.warn("failed closing ssh2 channel", .{});

            break;
        }
    }
}

fn libssh2FreeChannel(
    io: std.Io,
    chan: ?*ssh2.LIBSSH2_CHANNEL,
    log: logging.Logger,
) void {
    var counter: usize = 0;

    while (true) {
        const rc = ssh2.libssh2_channel_free(chan);

        if (rc == 0) {
            break;
        } else if (rc == ssh2.LIBSSH2_ERROR_EAGAIN) {
            counter += 1;

            if (counter > 250) {
                // to prevent blocking here
                log.debug("eagain too many times freeing ssh2 channel", .{});

                break;
            }

            // zlint-disable suppressed-errors - only for backoff, not ideal but ok...
            io.sleep(
                .{
                    .nanoseconds = default_eagain_delay_ns,
                },
                .awake,
            ) catch {};

            continue;
        } else {
            log.critical("failed freeing ssh2 channel", .{});

            break;
        }
    }
}

const AuthCallbackData = extern struct {
    password: [*c]u8 = null,
    password_len: usize = 0,
};

const ProxyWrapper = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    log: logging.Logger,
    channel: ?*ssh2.LIBSSH2_CHANNEL = null,
    remote_fd: c_int = -1,
    local_fd: c_int = -1,
    stop_flag: std.atomic.Value(bool),
    pump_thread: ?std.Thread = null,
    // bytes already taken from one side but not yet accepted by the other; kept so that a
    // would-block on the destination never drops data
    to_channel_buf: [4096]u8 = undefined,
    to_channel_start: usize = 0,
    to_channel_end: usize = 0,
    to_pipe_buf: [4096]u8 = undefined,
    to_pipe_start: usize = 0,
    to_pipe_end: usize = 0,

    /// Initializes the ssh2 transport proxy wrapper.
    pub fn init(
        allocator: std.mem.Allocator,
        io: std.Io,
        log: logging.Logger,
    ) !*ProxyWrapper {
        const pl = try allocator.create(ProxyWrapper);

        pl.* = ProxyWrapper{
            .allocator = allocator,
            .io = io,
            .log = log,
            .stop_flag = std.atomic.Value(bool).init(false),
        };

        return pl;
    }

    /// Deinitializes the ssh2 transport proxy wrapper.
    pub fn deinit(self: *ProxyWrapper) void {
        self.stop();

        if (self.remote_fd >= 0) {
            _ = std.c.close(self.remote_fd);
        }

        if (self.local_fd >= 0) {
            _ = std.c.close(self.local_fd);
        }

        self.allocator.destroy(self);
    }

    /// Runs the proxy wrapper -- this is responsible for piping the data between the parent
    /// session and the proxied one.
    pub fn run(
        self: *ProxyWrapper,
        channel: *ssh2.LIBSSH2_CHANNEL,
        remote_fd: c_int,
    ) !void {
        self.channel = channel;
        self.remote_fd = remote_fd;

        self.stop_flag.store(false, std.lang.AtomicOrder.unordered);

        // a single thread for both directions: libssh2 sessions are not thread safe, so the
        // jump host channel must not be read and written concurrently
        self.pump_thread = try std.Thread.spawn(
            .{},
            ProxyWrapper.pump,
            .{
                self,
            },
        );
    }

    /// Stops piping data between the parent session and the proxied one.
    pub fn stop(self: *ProxyWrapper) void {
        self.stop_flag.store(true, std.lang.AtomicOrder.unordered);

        if (self.pump_thread) |t| t.join();

        self.pump_thread = null;
    }

    /// Forwards one chunk the proxied session wrote into the socketpair to the jump host channel.
    /// Returns error.WouldBlock if nothing could be forwarded; bytes the channel did not accept
    /// yet are kept (see hasPendingToChannel) and sent first on the next call.
    fn pipeToChannel(
        self: *ProxyWrapper,
    ) !void {
        if (self.to_channel_start == self.to_channel_end) {
            const n = try std.posix.read(self.remote_fd, &self.to_channel_buf);

            if (n == 0) {
                return errors.ScrapliError.EOF;
            }

            self.to_channel_start = 0;
            self.to_channel_end = n;
        }

        const pending = self.to_channel_buf[self.to_channel_start..self.to_channel_end];

        const rc = ssh2.libssh2_channel_write_ex(self.channel, 0, pending.ptr, pending.len);

        if (rc == ssh2.LIBSSH2_ERROR_EAGAIN or rc == 0) {
            return error.WouldBlock;
        } else if (rc < 0) {
            return errors.wrapCriticalError(
                errors.ScrapliError.Transport,
                @src(),
                self.log,
                "write failed, return code: {d}",
                .{rc},
            );
        }

        self.to_channel_start += @intCast(rc);
    }

    fn hasPendingToChannel(self: *ProxyWrapper) bool {
        return self.to_channel_start != self.to_channel_end;
    }

    fn hasPendingToPipe(self: *ProxyWrapper) bool {
        return self.to_pipe_start != self.to_pipe_end;
    }

    /// Pumps both directions until stopped; only used while opening the proxied session, after
    /// that the transport read/write pump under the session lock.
    fn pump(self: *ProxyWrapper) !void {
        while (!self.stop_flag.load(std.lang.AtomicOrder.unordered)) {
            var progressed = false;

            if (self.channelToPipe()) {
                progressed = true;
            } else |err| switch (err) {
                error.WouldBlock => {},
                errors.ScrapliError.EOF => return,
                else => return err,
            }

            if (self.pipeToChannel()) {
                progressed = true;
            } else |err| switch (err) {
                error.WouldBlock => {},
                errors.ScrapliError.EOF => return,
                else => return err,
            }

            if (!progressed) {
                try self.io.sleep(
                    .{
                        .nanoseconds = default_eagain_delay_ns,
                    },
                    .awake,
                );
            }
        }
    }

    /// Forwards one chunk read from the jump host channel into the socketpair. Returns
    /// error.WouldBlock if the channel has no data or the socketpair is full; bytes the
    /// socketpair did not accept yet are kept (see hasPendingToPipe) and written first on the
    /// next call.
    fn channelToPipe(
        self: *ProxyWrapper,
    ) !void {
        if (self.to_pipe_start == self.to_pipe_end) {
            const n = ssh2.libssh2_channel_read(
                self.channel,
                self.to_pipe_buf[0..].ptr,
                self.to_pipe_buf.len,
            );
            if (n == 0) {
                return errors.ScrapliError.EOF;
            } else if (n == ssh2.LIBSSH2_ERROR_EAGAIN) {
                return error.WouldBlock;
            } else if (n < 0) {
                return errors.wrapCriticalError(
                    errors.ScrapliError.Transport,
                    @src(),
                    self.log,
                    "read failed, return code: {d}",
                    .{n},
                );
            }

            self.to_pipe_start = 0;
            self.to_pipe_end = @intCast(n);
        }

        while (self.to_pipe_start < self.to_pipe_end) {
            const rc = std.c.write(
                self.remote_fd,
                self.to_pipe_buf[self.to_pipe_start..self.to_pipe_end].ptr,
                self.to_pipe_end - self.to_pipe_start,
            );

            if (rc < 0) {
                const err = std.posix.errno(rc);
                if (err == .AGAIN) {
                    return error.WouldBlock;
                }
                return errors.wrapCriticalError(
                    std.posix.unexpectedErrno(err),
                    @src(),
                    self.log,
                    "channelToPipe: write to remote fd failed",
                    .{},
                );
            }

            const wrote_n: usize = @intCast(rc);
            if (wrote_n == 0) {
                return error.WouldBlock;
            }

            self.to_pipe_start += wrote_n;
        }
    }
};

/// Holds options related to the proxy jump target host -- that is, the host that you jump to from
/// the primary session/host.
pub const ProxyJumpOptions = struct {
    host: []const u8,
    port: u16 = 22,
    username: ?[]const u8 = null,
    password: ?[]const u8 = null,
    private_key_path: ?[]const u8 = null,
    private_key_passphrase: ?[]const u8 = null,
    libssh2_trace: bool = false,

    fn init(opts: ProxyJumpOptions, allocator: std.mem.Allocator) !ProxyJumpOptions {
        var o = opts;

        // reset the owned pointer fields so the owned copy only ever holds pointers this init
        // actually duped -- that way a failure partway through only frees memory we own, never
        // the caller's
        o.host = "";
        o.username = null;
        o.password = null;
        o.private_key_path = null;
        o.private_key_passphrase = null;

        errdefer o.deinit(allocator);

        o.host = try allocator.dupe(u8, opts.host);

        if (opts.username) |username| {
            o.username = try allocator.dupe(u8, username);
        }

        if (opts.password) |password| {
            o.password = try allocator.dupe(u8, password);
        }

        if (opts.private_key_path) |private_key_path| {
            o.private_key_path = try allocator.dupe(u8, private_key_path);
        }

        if (opts.private_key_passphrase) |private_key_passphrase| {
            o.private_key_passphrase = try allocator.dupe(u8, private_key_passphrase);
        }

        return o;
    }

    fn deinit(self: ProxyJumpOptions, allocator: std.mem.Allocator) void {
        allocator.free(self.host);

        if (self.username) |username| {
            allocator.free(username);
        }

        if (self.password) |password| {
            allocator.free(password);
        }

        if (self.private_key_path) |private_key_path| {
            allocator.free(private_key_path);
        }

        if (self.private_key_passphrase) |private_key_passphrase| {
            allocator.free(private_key_passphrase);
        }
    }
};

/// Holds ssh2 transport options.
pub const Options = struct {
    known_hosts_path: ?[]const u8 = null,
    libssh2_trace: bool = false,
    /// Seconds between ssh keepalives (keepalive@libssh2.org global requests) on the session to the
    /// host we connect to -- with proxy jump that is the jump host, so the hop any middlebox (nat,
    /// firewall, proxy with an idle timeout) sees. 0 (default) disables keepalives. Keepalives are
    /// sent from the read loop while the connection is otherwise silent, so a long running quiet
    /// command or an idle session between operations does not get the connection dropped.
    keepalive_interval_s: u32 = 0,
    netconf: bool = false,
    proxy_jump_options: ?ProxyJumpOptions = null,

    fn init(allocator: std.mem.Allocator, opts: Options) !Options {
        var o = opts;

        // reset the owned pointer fields so the owned copy only ever holds pointers this init
        // actually duped -- that way a failure partway through only frees memory we own, never
        // the caller's
        o.known_hosts_path = null;
        o.proxy_jump_options = null;

        errdefer o.deinit(allocator);

        if (opts.known_hosts_path) |known_hosts_path| {
            o.known_hosts_path = try allocator.dupe(u8, known_hosts_path);
        }

        if (opts.proxy_jump_options) |pjo| {
            o.proxy_jump_options = try pjo.init(allocator);
        }

        return o;
    }

    fn deinit(self: Options, allocator: std.mem.Allocator) void {
        if (self.known_hosts_path) |known_hosts_path| {
            allocator.free(known_hosts_path);
        }

        if (self.proxy_jump_options) |o| {
            o.deinit(allocator);
        }
    }
};

/// Is the ssh2 transport object.
pub const Transport = struct {
    allocator: std.mem.Allocator,
    io: std.Io,

    log: logging.Logger,

    options: Options,
    waiter: transport_waiter.Waiter,

    auth_callback_data: AuthCallbackData = .{},
    proxy_jump_auth_callback_data: AuthCallbackData = .{},

    session_lock: std.Io.Mutex,

    // may be to the actual host or to the jumphost
    stream: ?std.Io.net.Stream = null,
    socket: ?std.posix.socket_t = null,

    // the session/channel to the host in normal operation, or to the "initial" host in proxy jump
    // operations
    initial_session: ?*ssh2.LIBSSH2_SESSION = null,
    initial_channel: ?*ssh2.LIBSSH2_CHANNEL = null,

    proxy_session: ?*ssh2.LIBSSH2_SESSION = null,
    proxy_channel: ?*ssh2.LIBSSH2_CHANNEL = null,
    proxy_wrapper: ?*ProxyWrapper = null,

    last_error: errors.LastError = .{},

    /// Initializes the transport.
    pub fn init(
        allocator: std.mem.Allocator,
        io: std.Io,
        log: logging.Logger,
        options: Options,
    ) !Transport {
        logging.traceWithSrc(log, @src(), "ssh2.Transport initializing", .{});

        const rc = libssh2_init_once.call();
        if (rc != 0) {
            return errors.wrapCriticalError(
                errors.ScrapliError.Transport,
                @src(),
                log,
                "ssh2.Transport init: failed inizializing libssh2, return code: {d}",
                .{rc},
            );
        }

        var o = try Options.init(allocator, options);
        errdefer o.deinit(allocator);

        var w = try transport_waiter.Waiter.init();
        errdefer w.deinit();

        return Transport{
            .allocator = allocator,
            .io = io,
            .log = log,
            .options = o,
            .waiter = w,
            .session_lock = std.Io.Mutex.init,
        };
    }

    /// Deinitializes the transport.
    pub fn deinit(self: *Transport) void {
        logging.traceWithSrc(self.log, @src(), "ssh2.Transport deinitializing", .{});

        if (self.proxy_session) |proxy_session| {
            libssh2FreeSession(self.io, proxy_session, self.log);
        }

        if (self.initial_channel) |chan| {
            libssh2FreeChannel(self.io, chan, self.log);
        }

        if (self.initial_session) |sess| {
            libssh2FreeSession(self.io, sess, self.log);
        }

        if (self.proxy_wrapper) |pw| {
            pw.deinit();
        }

        self.options.deinit(self.allocator);

        self.waiter.deinit();
    }

    /// Returns the last error message recorded by this transport (empty if none).
    pub fn getLastError(self: *Transport) []const u8 {
        return self.last_error.get();
    }

    /// Opens the transport object.
    pub fn open(
        self: *Transport,
        cancel: ?*bool,
        start_time: std.Io.Timestamp,
        operation_timeout_ns: u64,
        host: []const u8,
        port: u16,
        auth_options: auth.Options,
    ) !void {
        self.log.info("ssh2.Transport open requested", .{});

        errdefer {
            if (self.proxy_wrapper) |pw| {
                pw.stop();
            }

            self.close();

            if (self.proxy_wrapper) |pw| {
                pw.deinit();
                self.proxy_wrapper = null;
            }
        }

        try self.connect(cancel, start_time, operation_timeout_ns, host, port, auth_options);

        var channel: ?*ssh2.LIBSSH2_CHANNEL = null;

        if (self.options.proxy_jump_options == null) {
            // no proxy jump, normal flow
            self.initial_channel = try self.openChannel(
                cancel,
                start_time,
                operation_timeout_ns,
                self.initial_session.?,
            );

            channel = self.initial_channel;
        } else {
            self.proxy_channel = try self.openChannel(
                cancel,
                start_time,
                operation_timeout_ns,
                self.proxy_session.?,
            );

            channel = self.proxy_channel;
        }

        if (!self.options.netconf) {
            // no pty for netconf, it causes inputs to be echoed (which we normally want, but
            // not in netconf), and disabling them via term mode only makes it echo once
            // not twice :p
            try self.requestPty(
                cancel,
                start_time,
                operation_timeout_ns,
                channel.?,
            );
        }

        try self.requestShell(
            cancel,
            start_time,
            operation_timeout_ns,
            channel.?,
        );

        // all the open things are sequential/single-threaded, any read/write operation past
        // this point must acquire the lock to operate against the session! we also check the
        // proxy session bits and stop the forever loops for copying between the pipe and the
        // channel (if in place obv)
        if (self.proxy_wrapper) |pw| {
            pw.stop();
        }
    }

    /// Connects and authenticates to the host -- with proxy jump also opens the direct-tcpip
    /// channel through the jump host and authenticates the proxied (device) session, leaving the
    /// proxy wrapper threads running. Opens no channel on the device session.
    fn connect(
        self: *Transport,
        cancel: ?*bool,
        start_time: std.Io.Timestamp,
        operation_timeout_ns: u64,
        host: []const u8,
        port: u16,
        auth_options: auth.Options,
    ) !void {
        try self.initSocket(cancel, start_time, operation_timeout_ns, host, port);
        try self.initSession(cancel, start_time, operation_timeout_ns);
        self.logHostKey();
        try self.initKnownHost(host, port);

        if (auth_options.username != null and auth_options.password != null) {
            const resolved_password = try auth_options.resolveAuthValue(auth_options.password.?);
            self.auth_callback_data.password = @ptrCast(
                @constCast(resolved_password),
            );
            self.auth_callback_data.password_len = resolved_password.len;
        }

        try self.authenticate(
            cancel,
            start_time,
            operation_timeout_ns,
            self.initial_session.?,
            auth_options,
        );

        self.log.info("ssh2.Transport open: authentication complete", .{});

        if (self.options.keepalive_interval_s > 0) {
            // want_reply so the server answers, keeping traffic flowing in both directions
            ssh2.libssh2_keepalive_config(
                self.initial_session.?,
                1,
                self.options.keepalive_interval_s,
            );
        }

        if (self.options.proxy_jump_options != null) {
            self.log.debug("ssh2.Transport connect: start proxy jump", .{});

            self.proxy_wrapper = try ProxyWrapper.init(self.allocator, self.io, self.log);

            try self.openProxyChannel(
                cancel,
                start_time,
                operation_timeout_ns,
                auth_options,
            );
        }
    }

    fn initSocket(
        self: *Transport,
        cancel: ?*bool,
        start_time: std.Io.Timestamp,
        operation_timeout_ns: u64,
        host: []const u8,
        port: u16,
    ) !void {
        self.log.debug("ssh2.Transport initSocket requested", .{});

        self.stream = transport_socket.getStream(
            self.io,
            self.log,
            cancel,
            start_time,
            operation_timeout_ns,
            host,
            port,
        ) catch |err| {
            switch (err) {
                errors.ScrapliError.Cancelled => {
                    self.last_error.set(
                        "ssh2.Transport initSocket: cancelled during getStream",
                    );

                    return errors.wrapCriticalError(
                        err,
                        @src(),
                        self.log,
                        "ssh2.Transport initSocket: cancelled during getStream",
                        .{},
                    );
                },
                errors.ScrapliError.TimeoutExceeded => {
                    self.last_error.set(
                        "ssh2.Transport initSocket: timed out during getStream",
                    );

                    return errors.wrapCriticalError(
                        err,
                        @src(),
                        self.log,
                        "ssh2.Transport initSocket: timed out during getStream",
                        .{},
                    );
                },
                else => {
                    self.last_error.set(
                        "ssh2.Transport initSocket: failed initializing socket, unable to " ++
                            "resolve host",
                    );

                    return errors.wrapCriticalError(
                        errors.ScrapliError.Transport,
                        @src(),
                        self.log,
                        "ssh2.Transport initSocket: failed initializing socket, " ++
                            "unable to resolve host '{s}'",
                        .{host},
                    );
                },
            }
        };

        if (self.stream) |stream| {
            self.socket = stream.socket.handle;
        }
    }

    fn initSession(
        self: *Transport,
        cancel: ?*bool,
        start_time: std.Io.Timestamp,
        operation_timeout_ns: u64,
    ) !void {
        self.log.debug("ssh2.Transport initSession requested", .{});

        self.initial_session = ssh2.libssh2_session_init_ex(
            null,
            null,
            null,
            &self.auth_callback_data,
        );
        if (self.initial_session == null) {
            const last_error = "ssh2.Transport initSession: failed creating libssh2 session";

            self.last_error.set(last_error);

            return errors.wrapCriticalError(
                errors.ScrapliError.Transport,
                @src(),
                self.log,
                last_error,
                .{},
            );
        }

        // set blocking status (0 non-block, 1 block)
        ssh2.libssh2_session_set_blocking(self.initial_session, 0);

        if (self.options.libssh2_trace) {
            // best effort, but probably wont fail anyway :p
            _ = ssh2.libssh2_trace(
                self.initial_session,
                ssh2.LIBSSH2_TRACE_PUBLICKEY |
                    ssh2.LIBSSH2_TRACE_CONN |
                    ssh2.LIBSSH2_TRACE_ERROR |
                    ssh2.LIBSSH2_TRACE_SOCKET |
                    ssh2.LIBSSH2_TRACE_TRANS |
                    ssh2.LIBSSH2_TRACE_KEX |
                    ssh2.LIBSSH2_TRACE_AUTH,
            );
        }

        while (true) {
            if (cancellation.cancelled(cancel)) {
                const last_error = "ssh2.Transport initSession: operation cancelled";

                self.last_error.set(last_error);

                return errors.wrapCriticalError(
                    errors.ScrapliError.Cancelled,
                    @src(),
                    self.log,
                    last_error,
                    .{},
                );
            }

            if (operation_timeout_ns != 0 and
                start_time.untilNow(self.io, .awake).nanoseconds > operation_timeout_ns)
            {
                const last_error = "ssh2.Transport initSession: operation timeout exceeded";

                self.last_error.set(last_error);

                return errors.wrapCriticalError(
                    errors.ScrapliError.TimeoutExceeded,
                    @src(),
                    self.log,
                    last_error,
                    .{},
                );
            }

            const rc = ssh2.libssh2_session_handshake(
                self.initial_session,
                self.socket.?,
            );

            if (rc == 0) {
                break;
            } else if (rc == ssh2.LIBSSH2_ERROR_EAGAIN) {
                try self.io.sleep(
                    .{
                        .nanoseconds = default_eagain_delay_ns,
                    },
                    .awake,
                );

                continue;
            }

            const last_error = "ssh2.Transport initSession: failed session handshake";

            self.last_error.set(last_error);

            return errors.wrapCriticalError(
                errors.ScrapliError.Transport,
                @src(),
                self.log,
                last_error,
                .{},
            );
        }
    }

    fn initKnownHost(
        self: *Transport,
        host: []const u8,
        port: u16,
    ) !void {
        self.log.debug("ssh2.Transport initKnownHost requested", .{});

        if (self.options.known_hosts_path == null) {
            return;
        }

        const _host = try self.allocator.dupeSentinel(u8, host, 0);
        defer self.allocator.free(_host);

        const _known_hosts_path = try self.allocator.dupeSentinel(
            u8,
            self.options.known_hosts_path.?,
            0,
        );
        defer self.allocator.free(_known_hosts_path);

        const nh = ssh2.libssh2_knownhost_init(self.initial_session.?);
        if (nh == null) {
            const last_error = "ssh2.Transport initKnownHost: failed libssh2 known hosts init";

            self.last_error.set(last_error);

            return errors.wrapCriticalError(
                errors.ScrapliError.Transport,
                @src(),
                self.log,
                last_error,
                .{},
            );
        }
        defer ssh2.libssh2_knownhost_free(nh);

        const read_rc = ssh2.libssh2_knownhost_readfile(
            nh,
            _known_hosts_path,
            ssh2.LIBSSH2_KNOWNHOST_FILE_OPENSSH,
        );
        if (read_rc < 0) {
            const last_error = "ssh2.Transport initKnownHost: failed to read known hosts file";

            self.last_error.set(last_error);

            return errors.wrapCriticalError(
                errors.ScrapliError.Transport,
                @src(),
                self.log,
                last_error,
                .{},
            );
        }

        var len: usize = 0;
        var key_type: c_int = 0;

        const host_fingerprint = ssh2.libssh2_session_hostkey(
            self.initial_session.?,
            &len,
            &key_type,
        );
        if (host_fingerprint == null) {
            const last_error = "ssh2.Transport initKnownHost: failed to fingerprint target host";

            self.last_error.set(last_error);

            return errors.wrapCriticalError(
                errors.ScrapliError.Transport,
                @src(),
                self.log,
                last_error,
                .{},
            );
        }

        var known_host: ?*ssh2.libssh2_knownhost = null;

        const check_rc = ssh2.libssh2_knownhost_checkp(
            nh,
            _host,
            port,
            host_fingerprint,
            len,
            ssh2.LIBSSH2_KNOWNHOST_TYPE_PLAIN | ssh2.LIBSSH2_KNOWNHOST_KEYENC_RAW,
            &known_host,
        );

        switch (check_rc) {
            ssh2.LIBSSH2_KNOWNHOST_CHECK_MATCH => {
                return;
            },
            ssh2.LIBSSH2_KNOWNHOST_CHECK_MISMATCH => {
                const last_error = "ssh2.Transport initKnownHost: known host check mismatch";

                self.last_error.set(last_error);

                return errors.wrapCriticalError(
                    errors.ScrapliError.Transport,
                    @src(),
                    self.log,
                    last_error,
                    .{},
                );
            },
            ssh2.LIBSSH2_KNOWNHOST_CHECK_NOTFOUND => {
                const last_error = "ssh2.Transport initKnownHost: known host check not found";

                self.last_error.set(last_error);

                return errors.wrapCriticalError(
                    errors.ScrapliError.Transport,
                    @src(),
                    self.log,
                    last_error,
                    .{},
                );
            },
            ssh2.LIBSSH2_KNOWNHOST_CHECK_FAILURE => {
                const last_error = "ssh2.Transport initKnownHost: known host check failure";

                self.last_error.set(last_error);

                return errors.wrapCriticalError(
                    errors.ScrapliError.Transport,
                    @src(),
                    self.log,
                    last_error,
                    .{},
                );
            },
            else => {
                const last_error = "ssh2.Transport initKnownHost: known host unknown error";

                self.last_error.set(last_error);

                return errors.wrapCriticalError(
                    errors.ScrapliError.Transport,
                    @src(),
                    self.log,
                    last_error,
                    .{},
                );
            },
        }
    }

    fn authenticate(
        self: *Transport,
        cancel: ?*bool,
        start_time: std.Io.Timestamp,
        operation_timeout_ns: u64,
        session: *ssh2.LIBSSH2_SESSION,
        auth_options: auth.Options,
    ) !void {
        self.log.debug("ssh2.Transport authenticate requested", .{});

        if (auth_options.private_key_content != null) {
            // zlint-disable suppressed-errors -- because we try w/ other methods after this
            self.handlePrivateKeyContentAuth(
                cancel,
                start_time,
                operation_timeout_ns,
                session,
                auth_options,
            ) catch {};

            if (try self.isAuthenticated(
                cancel,
                start_time,
                operation_timeout_ns,
                session,
            )) {
                return;
            }
        } else if (auth_options.private_key_path != null) {
            // zlint-disable suppressed-errors -- because we try w/ other methods after this
            self.handlePrivateKeyAuth(
                cancel,
                start_time,
                operation_timeout_ns,
                session,
                auth_options,
            ) catch {};

            if (try self.isAuthenticated(
                cancel,
                start_time,
                operation_timeout_ns,
                session,
            )) {
                return;
            }
        }

        if (auth_options.username != null and auth_options.password != null) {
            // zlint-disable suppressed-errors -- because we try w/ other methods after this
            self.handlePasswordAuth(
                cancel,
                start_time,
                operation_timeout_ns,
                session,
                auth_options,
            ) catch {
                // in the future we could/should check auth list before doing this
            };

            if (try self.isAuthenticated(
                cancel,
                start_time,
                operation_timeout_ns,
                session,
            )) {
                return;
            }

            try self.handleKeyboardInteractiveAuth(
                cancel,
                start_time,
                operation_timeout_ns,
                session,
                auth_options,
            );

            if (try self.isAuthenticated(
                cancel,
                start_time,
                operation_timeout_ns,
                session,
            )) {
                return;
            }
        }

        const last_error = "ssh2.Transport authenticate: all authentication methods have failed";

        self.last_error.set(last_error);

        return errors.wrapCriticalError(
            errors.ScrapliError.Transport,
            @src(),
            self.log,
            last_error,
            .{},
        );
    }

    fn isAuthenticated(
        self: *Transport,
        cancel: ?*bool,
        start_time: std.Io.Timestamp,
        operation_timeout_ns: u64,
        session: *ssh2.LIBSSH2_SESSION,
    ) !bool {
        while (true) {
            if (cancellation.cancelled(cancel)) {
                const last_error = "ssh2.Transport isAuthenticated: operation cancelled";

                self.last_error.set(last_error);

                return errors.wrapCriticalError(
                    errors.ScrapliError.Cancelled,
                    @src(),
                    self.log,
                    last_error,
                    .{},
                );
            }

            if (operation_timeout_ns != 0 and
                start_time.untilNow(
                    self.io,
                    .awake,
                ).nanoseconds > operation_timeout_ns)
            {
                const last_error = "ssh2.Transport isAuthenticated: operation timeout exceeded";

                self.last_error.set(last_error);

                return errors.wrapCriticalError(
                    errors.ScrapliError.TimeoutExceeded,
                    @src(),
                    self.log,
                    last_error,
                    .{},
                );
            }

            const rc = ssh2.libssh2_userauth_authenticated(session);

            // 1 for auth, 0 for not, including EAGAIN just in case, but unclear if needed
            if (rc == 1) {
                return true;
            } else if (rc == ssh2.LIBSSH2_ERROR_EAGAIN) {
                try self.io.sleep(
                    .{
                        .nanoseconds = default_eagain_delay_ns,
                    },
                    .awake,
                );

                continue;
            } else {
                return false;
            }
        }
    }

    fn handlePrivateKeyAuth(
        self: *Transport,
        cancel: ?*bool,
        start_time: std.Io.Timestamp,
        operation_timeout_ns: u64,
        session: *ssh2.LIBSSH2_SESSION,
        auth_options: auth.Options,
    ) !void {
        const private_key_path_c = try self.allocator.dupeSentinel(
            u8,
            auth_options.private_key_path.?,
            0,
        );
        defer self.allocator.free(private_key_path_c);

        const private_key_passphrase_c = try self.allocator.dupeSentinel(
            u8,
            try auth_options.resolveAuthValue(
                auth_options.private_key_passphrase orelse "",
            ),
            0,
        );
        defer self.allocator.free(private_key_passphrase_c);

        // an openssh user certificate, if given, goes where the public key would: libssh2 then
        // presents the certificate (the key type is read from it) and signs with the private key
        const certificate_path_c: ?[:0]u8 = if (auth_options.certificate_path) |certificate_path|
            try self.allocator.dupeSentinel(u8, certificate_path, 0)
        else
            null;
        defer if (certificate_path_c) |certificate_path| self.allocator.free(certificate_path);

        while (true) {
            if (cancellation.cancelled(cancel)) {
                const last_error = "ssh2.Transport handlePrivateKeyAuth: operation cancelled";

                self.last_error.set(last_error);

                return errors.wrapCriticalError(
                    errors.ScrapliError.Cancelled,
                    @src(),
                    self.log,
                    last_error,
                    .{},
                );
            }

            if (operation_timeout_ns != 0 and
                start_time.untilNow(
                    self.io,
                    .awake,
                ).nanoseconds > operation_timeout_ns)
            {
                const last_error = "ssh2.Transport handlePrivateKeyAuth: operation timeout exceeded";

                self.last_error.set(last_error);

                return errors.wrapCriticalError(
                    errors.ScrapliError.TimeoutExceeded,
                    @src(),
                    self.log,
                    last_error,
                    .{},
                );
            }

            // -16 rc == "file" (bad file path or perms or something)
            // -18 rc == "failed" (key auth not supported)
            // -19 rc == "unverified" (auth failed)
            const username = auth_options.username.?;

            const rc = ssh2.libssh2_userauth_publickey_fromfile_ex(
                session,
                // don't need to null terminate because we pass len
                @ptrCast(@constCast(username)),
                @intCast(username.len),
                // the certificate; otherwise the public key is derived by the openssl backend
                if (certificate_path_c) |certificate_path| certificate_path.ptr else null,
                private_key_path_c.ptr,
                private_key_passphrase_c.ptr,
            );

            if (rc == 0) {
                break;
            } else if (rc == ssh2.LIBSSH2_ERROR_EAGAIN) {
                try self.io.sleep(
                    .{
                        .nanoseconds = default_eagain_delay_ns,
                    },
                    .awake,
                );

                continue;
            }

            var errmsg: [*c]u8 = null;
            var errlen: c_int = 0;

            // 0 => do not clear the error
            const err: c_int = ssh2.libssh2_session_last_error(
                session,
                &errmsg,
                &errlen,
                0,
            );

            if (errmsg != null and errlen > 0) {
                const msg_slice = errmsg[0..@intCast(errlen)];
                self.log.debug("libssh2 error: {} {s}", .{ err, msg_slice });
            } else {
                self.log.debug("libssh2 error: {} (no message)", .{err});
            }

            self.last_error.set(
                "ssh2.Transport handlePrivateKeyAuth: failed private key authentication",
            );

            return errors.wrapCriticalError(
                errors.ScrapliError.Transport,
                @src(),
                self.log,
                "ssh2.Transport handlePrivateKeyAuth: failed private key authentication " ++
                    "error code {d}",
                .{rc},
            );
        }
    }

    fn handlePrivateKeyContentAuth(
        self: *Transport,
        cancel: ?*bool,
        start_time: std.Io.Timestamp,
        operation_timeout_ns: u64,
        session: *ssh2.LIBSSH2_SESSION,
        auth_options: auth.Options,
    ) !void {
        const private_key_passphrase_c = try self.allocator.dupeSentinel(
            u8,
            try auth_options.resolveAuthValue(
                auth_options.private_key_passphrase orelse "",
            ),
            0,
        );
        defer self.allocator.free(private_key_passphrase_c);

        const key_content = auth_options.private_key_content.?;
        // as for handlePrivateKeyAuth: a certificate, if given, is passed as the public key data;
        // libssh2 trims only trailing whitespace from it, and leading whitespace would be taken
        // as part of the key type, so it is trimmed here
        const certificate_content: ?[]const u8 = if (auth_options.certificate_content) |certificate|
            std.mem.trimStart(u8, certificate, " \t\r\n")
        else
            null;

        while (true) {
            if (cancellation.cancelled(cancel)) {
                const last_error = "ssh2.Transport handlePrivateKeyContentAuth: operation cancelled";

                self.last_error.set(last_error);

                return errors.wrapCriticalError(
                    errors.ScrapliError.Cancelled,
                    @src(),
                    self.log,
                    last_error,
                    .{},
                );
            }

            if (operation_timeout_ns != 0 and
                start_time.untilNow(
                    self.io,
                    .awake,
                ).nanoseconds > operation_timeout_ns)
            {
                const last_error = "ssh2.Transport handlePrivateKeyContentAuth: operation " ++
                    "timeout exceeded";

                self.last_error.set(last_error);

                return errors.wrapCriticalError(
                    errors.ScrapliError.TimeoutExceeded,
                    @src(),
                    self.log,
                    last_error,
                    .{},
                );
            }

            const username = auth_options.username.?;

            const rc = ssh2.libssh2_userauth_publickey_frommemory(
                session,
                @ptrCast(@constCast(username)),
                username.len,
                // the certificate; otherwise the public key is derived by the openssl backend
                if (certificate_content) |certificate|
                    (if (certificate.len > 0) @ptrCast(@constCast(certificate)) else null)
                else
                    null,
                if (certificate_content) |certificate| certificate.len else 0,
                @ptrCast(@constCast(key_content)),
                key_content.len,
                private_key_passphrase_c.ptr,
            );

            if (rc == 0) {
                break;
            } else if (rc == ssh2.LIBSSH2_ERROR_EAGAIN) {
                try self.io.sleep(
                    .{
                        .nanoseconds = default_eagain_delay_ns,
                    },
                    .awake,
                );

                continue;
            }

            var errmsg: [*c]u8 = null;
            var errlen: c_int = 0;

            // 0 => do not clear the error
            const err: c_int = ssh2.libssh2_session_last_error(
                session,
                &errmsg,
                &errlen,
                0,
            );

            if (errmsg != null and errlen > 0) {
                const msg_slice = errmsg[0..@intCast(errlen)];
                self.log.debug("libssh2 error: {} {s}", .{ err, msg_slice });
            } else {
                self.log.debug("libssh2 error: {} (no message)", .{err});
            }

            self.last_error.set(
                "ssh2.Transport handlePrivateKeyContentAuth: failed private key authentication",
            );

            return errors.wrapCriticalError(
                errors.ScrapliError.Transport,
                @src(),
                self.log,
                "ssh2.Transport handlePrivateKeyContentAuth: failed private key authentication " ++
                    "error code {d}",
                .{rc},
            );
        }
    }

    fn handleKeyboardInteractiveAuth(
        self: *Transport,
        cancel: ?*bool,
        start_time: std.Io.Timestamp,
        operation_timeout_ns: u64,
        session: *ssh2.LIBSSH2_SESSION,
        auth_options: auth.Options,
    ) !void {
        while (true) {
            if (cancellation.cancelled(cancel)) {
                const last_error = "ssh2.Transport handleKeyboardInteractiveAuth: " ++
                    "operation cancelled";

                self.last_error.set(last_error);

                return errors.wrapCriticalError(
                    errors.ScrapliError.Cancelled,
                    @src(),
                    self.log,
                    last_error,
                    .{},
                );
            }

            if (operation_timeout_ns != 0 and
                start_time.untilNow(
                    self.io,
                    .awake,
                ).nanoseconds > operation_timeout_ns)
            {
                const last_error = "ssh2.Transport handleKeyboardInteractiveAuth: operation " ++
                    "timeout exceeded";

                self.last_error.set(last_error);

                return errors.wrapCriticalError(
                    errors.ScrapliError.TimeoutExceeded,
                    @src(),
                    self.log,
                    last_error,
                    .{},
                );
            }

            const username = auth_options.username.?;

            const rc = ssh2.libssh2_userauth_keyboard_interactive_ex(
                session,
                @ptrCast(@constCast(username)),
                @intCast(username.len),
                kbdInteractiveCallback,
            );

            if (rc == 0) {
                break;
            } else if (rc == ssh2.LIBSSH2_ERROR_EAGAIN) {
                try self.io.sleep(
                    .{
                        .nanoseconds = default_eagain_delay_ns,
                    },
                    .awake,
                );

                continue;
            }

            self.log.info(
                "ssh2.Transport handleKeyboardInteractiveAuth: failed keyboard " ++
                    "interactive authentication, error code {d}",
                .{rc},
            );

            return errors.ScrapliError.Transport;
        }
    }

    fn handlePasswordAuth(
        self: *Transport,
        cancel: ?*bool,
        start_time: std.Io.Timestamp,
        operation_timeout_ns: u64,
        session: *ssh2.LIBSSH2_SESSION,
        auth_options: auth.Options,
    ) !void {
        // note: calling the converted c func instead of zig style due to typing issue similar
        // to -> https://github.com/ziglang/zig/issues/18824
        const username = auth_options.username.?;
        const password = auth_options.password.?;

        const resolved_password = try auth_options.resolveAuthValue(password);

        while (true) {
            if (cancellation.cancelled(cancel)) {
                const last_error = "ssh2.Transport handlePasswordAuth: operation cancelled";

                self.last_error.set(last_error);

                return errors.wrapCriticalError(
                    errors.ScrapliError.Cancelled,
                    @src(),
                    self.log,
                    last_error,
                    .{},
                );
            }

            if (operation_timeout_ns != 0 and
                start_time.untilNow(
                    self.io,
                    .awake,
                ).nanoseconds > operation_timeout_ns)
            {
                const last_error = "ssh2.Transport handlePasswordAuth: operation timeout exceeded";

                self.last_error.set(last_error);

                return errors.wrapCriticalError(
                    errors.ScrapliError.TimeoutExceeded,
                    @src(),
                    self.log,
                    last_error,
                    .{},
                );
            }

            const rc = ssh2.libssh2_userauth_password_ex(
                session,
                @ptrCast(@constCast(username)),
                @intCast(username.len),
                @ptrCast(@constCast(resolved_password)),
                @intCast(resolved_password.len),
                null,
            );

            if (rc == 0) {
                break;
            } else if (rc == ssh2.LIBSSH2_ERROR_EAGAIN) {
                try self.io.sleep(
                    .{
                        .nanoseconds = default_eagain_delay_ns,
                    },
                    .awake,
                );

                continue;
            }

            self.log.info(
                "ssh2.Transport handlePasswordAuth: failed password authentication, " ++
                    "error code {d}, will try keyboard interactive. ",
                .{rc},
            );

            return errors.ScrapliError.Transport;
        }
    }

    fn openChannel(
        self: *Transport,
        cancel: ?*bool,
        start_time: std.Io.Timestamp,
        operation_timeout_ns: u64,
        session: *ssh2.LIBSSH2_SESSION,
    ) !?*ssh2.LIBSSH2_CHANNEL {
        while (true) {
            if (cancellation.cancelled(cancel)) {
                const last_error = "ssh2.Transport openChannel: operation cancelled";

                self.last_error.set(last_error);

                return errors.wrapCriticalError(
                    errors.ScrapliError.Cancelled,
                    @src(),
                    self.log,
                    last_error,
                    .{},
                );
            }

            if (operation_timeout_ns != 0 and
                start_time.untilNow(
                    self.io,
                    .awake,
                ).nanoseconds > operation_timeout_ns)
            {
                const last_error = "ssh2.Transport openChannel: operation timeout exceeded";

                self.last_error.set(last_error);

                return errors.wrapCriticalError(
                    errors.ScrapliError.TimeoutExceeded,
                    @src(),
                    self.log,
                    last_error,
                    .{},
                );
            }

            const channel = libssh2ChannelOpenSession(session);

            if (channel != null) {
                return channel;
            }

            const rc = ssh2.libssh2_session_last_errno(session);

            if (rc == ssh2.LIBSSH2_ERROR_EAGAIN) {
                try self.io.sleep(
                    .{
                        .nanoseconds = default_eagain_delay_ns,
                    },
                    .awake,
                );

                continue;
            }

            const last_error = "ssh2.Transport openChannel: failed opening session channel";

            self.last_error.set(last_error);

            return errors.wrapCriticalError(
                errors.ScrapliError.Transport,
                @src(),
                self.log,
                last_error,
                .{},
            );
        }
    }

    fn openProxyChannel(
        self: *Transport,
        cancel: ?*bool,
        start_time: std.Io.Timestamp,
        operation_timeout_ns: u64,
        auth_options: auth.Options,
    ) !void {
        const proxy_jump_options = self.options.proxy_jump_options.?;

        const _host = try self.allocator.dupeSentinel(
            u8,
            proxy_jump_options.host,
            0,
        );
        defer self.allocator.free(_host);

        while (true) {
            if (cancellation.cancelled(cancel)) {
                const last_error = "ssh2.Transport openProxyChannel: operation cancelled";

                self.last_error.set(last_error);

                return errors.wrapCriticalError(
                    errors.ScrapliError.Cancelled,
                    @src(),
                    self.log,
                    last_error,
                    .{},
                );
            }

            if (operation_timeout_ns != 0 and
                start_time.untilNow(
                    self.io,
                    .awake,
                ).nanoseconds > operation_timeout_ns)
            {
                const last_error = "ssh2.Transport openProxyChannel: operation timeout exceeded";

                self.last_error.set(last_error);

                return errors.wrapCriticalError(
                    errors.ScrapliError.TimeoutExceeded,
                    @src(),
                    self.log,
                    last_error,
                    .{},
                );
            }

            self.initial_channel = libssh2ChannelOpenProxySession(
                self.initial_session,
                _host,
                proxy_jump_options.port,
            );

            if (self.initial_channel != null) {
                break;
            }

            const rc = ssh2.libssh2_session_last_errno(self.initial_session.?);

            if (rc == ssh2.LIBSSH2_ERROR_EAGAIN) {
                try self.io.sleep(
                    .{
                        .nanoseconds = default_eagain_delay_ns,
                    },
                    .awake,
                );

                continue;
            }

            self.last_error.set(
                "ssh2.Transport openProxyChannel: failed opening session " ++
                    "(initial direct tcpip) channel",
            );

            return errors.wrapCriticalError(
                errors.ScrapliError.Transport,
                @src(),
                self.log,
                "ssh2.Transport openProxyChannel: failed opening session " ++
                    "(initial direct tcpip) channel {d}",
                .{rc},
            );
        }

        self.proxy_session = ssh2.libssh2_session_init_ex(
            null,
            null,
            null,
            &self.proxy_jump_auth_callback_data,
        );
        if (self.proxy_session == null) {
            const last_error = "ssh2.Transport openProxyChannel: failed creating libssh2 session";

            self.last_error.set(last_error);

            return errors.wrapCriticalError(
                errors.ScrapliError.Transport,
                @src(),
                self.log,
                last_error,
                .{},
            );
        }

        if (proxy_jump_options.libssh2_trace) {
            _ = ssh2.libssh2_trace(
                self.proxy_session.?,
                ssh2.LIBSSH2_TRACE_PUBLICKEY |
                    ssh2.LIBSSH2_TRACE_CONN |
                    ssh2.LIBSSH2_TRACE_ERROR |
                    ssh2.LIBSSH2_TRACE_SOCKET |
                    ssh2.LIBSSH2_TRACE_TRANS |
                    ssh2.LIBSSH2_TRACE_KEX |
                    ssh2.LIBSSH2_TRACE_AUTH,
            );
        }

        // we have to create a socket pair/pipe so we can give libssh2 a real socket -- we then
        // run this little proxy loop around it to read/write to/from the pipe and then to the
        // final (proxy-jump-d) session.
        var fds: [2]c_int = .{ 0, 0 };
        const sockrc = c.socketpair(c.AF_UNIX, c.SOCK_STREAM, 0, &fds);
        if (sockrc != 0) {
            return error.ErrorCreatingSocketPair;
        }

        const local_fd = fds[0];
        const remote_fd = fds[1];

        self.proxy_wrapper.?.local_fd = local_fd;
        self.proxy_wrapper.?.remote_fd = remote_fd;

        // set both sides of pipe/pair to nonblock for our normal behavior and so that we can start
        // the proxy loop for initial session establishment while still being able to not be stuck
        // in a blocking read -- this way we can "stop" the proxy behavior (of reading forever) once
        // establishment is done, then move on to our "normal" flow of reading/writing
        try file.setNonBlocking(local_fd);
        try file.setNonBlocking(remote_fd);

        const proxy_wrapper = self.proxy_wrapper.?;
        const initial_channel = self.initial_channel.?;

        try proxy_wrapper.run(initial_channel, remote_fd);
        errdefer proxy_wrapper.stop();

        const handshake_rc = ssh2.libssh2_session_handshake(self.proxy_session, local_fd);
        if (handshake_rc != 0) {
            const last_error = "ssh2.Transport openProxyChannel: failed libssh2 session handshake";

            self.last_error.set(last_error);

            return errors.wrapCriticalError(
                errors.ScrapliError.Transport,
                @src(),
                self.log,
                last_error,
                .{},
            );
        }

        ssh2.libssh2_session_set_blocking(self.proxy_session, 0);

        const pa = try auth.Options.init(
            self.allocator,
            .{
                .username = proxy_jump_options.username,
                .password = proxy_jump_options.password,
                .private_key_path = proxy_jump_options.private_key_path,
                .private_key_passphrase = proxy_jump_options.private_key_passphrase,
                .lookups = auth_options.lookups,
            },
        );
        defer pa.deinit(self.allocator);

        if (pa.username != null and pa.password != null) {
            const resolved_password = try auth_options.resolveAuthValue(pa.password.?);
            self.proxy_jump_auth_callback_data.password = @ptrCast(
                @constCast(resolved_password),
            );
            self.proxy_jump_auth_callback_data.password_len = resolved_password.len;
        }

        try self.authenticate(
            cancel,
            start_time,
            operation_timeout_ns,
            self.proxy_session.?,
            pa,
        );
    }

    fn requestPty(
        self: *Transport,
        cancel: ?*bool,
        start_time: std.Io.Timestamp,
        operation_timeout_ns: u64,
        channel: *ssh2.LIBSSH2_CHANNEL,
    ) !void {
        while (true) {
            if (cancellation.cancelled(cancel)) {
                const last_error = "ssh2.Transport requestPty: operation cancelled";

                self.last_error.set(last_error);

                return errors.wrapCriticalError(
                    errors.ScrapliError.Cancelled,
                    @src(),
                    self.log,
                    last_error,
                    .{},
                );
            }

            if (operation_timeout_ns != 0 and
                start_time.untilNow(
                    self.io,
                    .awake,
                ).nanoseconds > operation_timeout_ns)
            {
                const last_error = "ssh2.Transport requestPty: operation timeout exceeded";

                self.last_error.set(last_error);

                return errors.wrapCriticalError(
                    errors.ScrapliError.TimeoutExceeded,
                    @src(),
                    self.log,
                    last_error,
                    .{},
                );
            }

            const rc = libssh2ChannelRequestPty(channel);

            if (rc == 0) {
                break;
            } else if (rc == ssh2.LIBSSH2_ERROR_EAGAIN) {
                try self.io.sleep(
                    .{
                        .nanoseconds = default_eagain_delay_ns,
                    },
                    .awake,
                );

                continue;
            }

            const last_error = "ssh2.Transport requestPty: failed requesting pty";

            self.last_error.set(last_error);

            return errors.wrapCriticalError(
                errors.ScrapliError.Transport,
                @src(),
                self.log,
                last_error,
                .{},
            );
        }
    }

    fn requestShell(
        self: *Transport,
        cancel: ?*bool,
        start_time: std.Io.Timestamp,
        operation_timeout_ns: u64,
        channel: *ssh2.LIBSSH2_CHANNEL,
    ) !void {
        while (true) {
            if (cancellation.cancelled(cancel)) {
                const last_error = "ssh2.Transport requestShell: operation cancelled";

                self.last_error.set(last_error);

                return errors.wrapCriticalError(
                    errors.ScrapliError.Cancelled,
                    @src(),
                    self.log,
                    last_error,
                    .{},
                );
            }

            if (operation_timeout_ns != 0 and
                start_time.untilNow(
                    self.io,
                    .awake,
                ).nanoseconds > operation_timeout_ns)
            {
                const last_error = "ssh2.Transport requestShell: operation timeout exceeded";

                self.last_error.set(last_error);

                return errors.wrapCriticalError(
                    errors.ScrapliError.TimeoutExceeded,
                    @src(),
                    self.log,
                    last_error,
                    .{},
                );
            }

            const rc = libssh2ChannelProcessStartup(
                channel,
                self.options.netconf,
            );

            if (rc == 0) {
                break;
            } else if (rc == ssh2.LIBSSH2_ERROR_EAGAIN) {
                try self.io.sleep(
                    .{
                        .nanoseconds = default_eagain_delay_ns,
                    },
                    .awake,
                );

                continue;
            }

            const last_error = "ssh2.Transport requestShell: failed requesting shell";

            self.last_error.set(last_error);

            return errors.wrapCriticalError(
                errors.ScrapliError.Transport,
                @src(),
                self.log,
                last_error,
                .{},
            );
        }
    }

    /// Closes the transport.
    pub fn close(self: *Transport) void {
        self.log.info("ssh2.Transport close requested", .{});

        // zlint-disable suppressed-errors -- standard lock should "never" fail
        self.session_lock.lock(self.io) catch {
            // going to just ignore it and let it rip since we are tearing this thing
            // down anyway and this seems like it should generally not error out...?
            // the only real possible error i think is if the io object is cancelling
            // tasks but for now for libscrapli that shouldnt be the case i think/hope
        };
        defer self.session_lock.unlock(self.io);

        if (self.proxy_channel) |chan| {
            libssh2CloseChannel(self.io, chan, self.log);
            libssh2FreeChannel(self.io, chan, self.log);
            self.proxy_channel = null;
        }

        if (self.initial_channel) |chan| {
            libssh2CloseChannel(self.io, chan, self.log);
            libssh2FreeChannel(self.io, chan, self.log);
            self.initial_channel = null;
        }

        if (self.proxy_session) |sess| {
            libssh2DisconnectSession(self.io, sess, self.log);
            libssh2FreeSession(self.io, sess, self.log);
            self.proxy_session = null;
        }

        if (self.initial_session) |sess| {
            libssh2DisconnectSession(self.io, sess, self.log);
            libssh2FreeSession(self.io, sess, self.log);
            self.initial_session = null;
        }

        if (self.stream) |stream| {
            stream.close(self.io);
            self.stream = null;
            self.socket = null;
        }
    }

    fn writeStandard(self: *Transport, buf: []const u8) !void {
        self.log.debug("ssh2.Transport writeStandard requested", .{});

        var written: usize = 0;

        // possible (but unlikely w/out massive input) to write partially, so this loop and
        // tracking n handles that; same for proxied flavor
        while (written < buf.len) {
            const remaining = buf[written..];

            try self.session_lock.lock(self.io);
            const n = ssh2.libssh2_channel_write_ex(
                self.initial_channel.?,
                0,
                remaining.ptr,
                remaining.len,
            );
            self.session_lock.unlock(self.io);

            if (n == ssh2.LIBSSH2_ERROR_EAGAIN or n == 0) {
                try self.io.sleep(
                    .{
                        .nanoseconds = default_eagain_delay_ns,
                    },
                    .awake,
                );

                continue;
            }

            if (n < 0) {
                self.last_error.set("ssh2.Transport writeStandard: write failed");

                return errors.wrapCriticalError(
                    errors.ScrapliError.Transport,
                    @src(),
                    self.log,
                    "ssh2.Transport writeStandard: write failed, return code: {d}",
                    .{n},
                );
            }

            written += @intCast(n);
        }
    }

    fn writeProxied(self: *Transport, buf: []const u8) !void {
        self.log.debug("ssh2.Transport writeProxied requested", .{});

        // nothing to write means libssh2 puts nothing into the socketpair either
        if (buf.len == 0) {
            return;
        }

        var written: usize = 0;
        var last_progress = std.Io.Timestamp.now(self.io, .awake);

        while (written < buf.len) {
            const remaining = buf[written..];

            try self.session_lock.lock(self.io);
            const n = ssh2.libssh2_channel_write_ex(
                self.proxy_channel.?,
                0,
                remaining.ptr,
                remaining.len,
            );
            self.session_lock.unlock(self.io);

            if (n == ssh2.LIBSSH2_ERROR_EAGAIN or n == 0) {
                // the socketpair may be full, drain it so libssh2 can make progress; if that
                // touched the jump channel libssh2 may have read (and buffered) stuff off the
                // socket the reader is waiting on, so wake it up
                if (try self.flushProxyPipe(&last_progress)) {
                    try self.waiter.unblock();
                }

                try self.checkProxiedWriteStall(last_progress);

                try self.io.sleep(
                    .{
                        .nanoseconds = default_eagain_delay_ns,
                    },
                    .awake,
                );

                continue;
            }

            if (n < 0) {
                self.last_error.set("ssh2.Transport writeProxied: write failed");

                return errors.wrapCriticalError(
                    errors.ScrapliError.Transport,
                    @src(),
                    self.log,
                    "ssh2.Transport writeProxied: write failed, return code: {d}",
                    .{n},
                );
            }

            written += @intCast(n);
            last_progress = std.Io.Timestamp.now(self.io, .awake);
        }

        // same deal as above
        if (try self.flushProxyPipe(&last_progress)) {
            try self.waiter.unblock();
        }
    }

    /// Forwards everything the proxied session has written into the socketpair to the jump host
    /// channel. Returns once the socketpair is empty -- regardless of whether this or the read
    /// thread (readProxied pumps too) forwarded it. Returns true if this call wrote (or tried to
    /// write) to the jump channel, since that also has libssh2 read from the socket.
    fn flushProxyPipe(self: *Transport, last_progress: *std.Io.Timestamp) !bool {
        const pw = self.proxy_wrapper.?;

        var touched_channel = false;

        while (true) {
            try self.session_lock.lock(self.io);

            pw.pipeToChannel() catch |err| {
                const pending = pw.hasPendingToChannel();

                self.session_lock.unlock(self.io);

                switch (err) {
                    error.WouldBlock => {
                        if (!pending) {
                            return touched_channel;
                        }

                        // pending means we got as far as the jump channel write
                        touched_channel = true;

                        try self.checkProxiedWriteStall(last_progress.*);

                        // jump host channel not accepting data right now, retry shortly
                        try self.io.sleep(
                            .{
                                .nanoseconds = default_eagain_delay_ns,
                            },
                            .awake,
                        );

                        continue;
                    },
                    else => return err,
                }
            };

            self.session_lock.unlock(self.io);

            touched_channel = true;
            last_progress.* = std.Io.Timestamp.now(self.io, .awake);
        }
    }

    fn checkProxiedWriteStall(self: *Transport, last_progress: std.Io.Timestamp) !void {
        if (last_progress.untilNow(self.io, .awake).nanoseconds < proxied_write_stall_timeout_ns) {
            return;
        }

        const last_error = "ssh2.Transport writeProxied: no write progress, giving up";

        self.last_error.set(last_error);

        return errors.wrapCriticalError(
            errors.ScrapliError.TimeoutExceeded,
            @src(),
            self.log,
            last_error,
            .{},
        );
    }

    /// Writes content to the transport session -- dispatches to the appropriate write method based
    /// on being a "normal" or a proxied connection.
    pub fn write(self: *Transport, buf: []const u8) !void {
        self.log.debug("ssh2.Transport write requested", .{});

        if (self.socket == null) {
            const last_error = "ssh2.Transport write: write attempted, but transport not opened";

            self.last_error.set(last_error);

            return errors.wrapCriticalError(
                errors.ScrapliError.Transport,
                @src(),
                self.log,
                last_error,
                .{},
            );
        }

        if (self.options.proxy_jump_options == null) {
            return self.writeStandard(buf);
        } else {
            return self.writeProxied(buf);
        }
    }

    /// Sends an ssh keepalive on the initial session if one is due; returns how long a read may
    /// wait for data before the next keepalive is due, or null (wait forever) if keepalives are
    /// disabled.
    fn sendKeepalive(self: *Transport) !?u32 {
        if (self.options.keepalive_interval_s == 0) {
            return null;
        }

        var seconds_to_next: c_int = 0;

        try self.session_lock.lock(self.io);
        const rc = ssh2.libssh2_keepalive_send(self.initial_session.?, &seconds_to_next);
        self.session_lock.unlock(self.io);

        if (rc < 0) {
            self.last_error.set("ssh2.Transport sendKeepalive: keepalive send failed");

            return errors.wrapCriticalError(
                errors.ScrapliError.Transport,
                @src(),
                self.log,
                "ssh2.Transport sendKeepalive: keepalive send failed, return code: {d}",
                .{rc},
            );
        }

        // libssh2 reports whole seconds, so 0 means "due now" -- wait at least a second so we
        // dont spin until the clock ticks over
        const wait_s: u32 = @intCast(@max(seconds_to_next, 1));

        return wait_s * std.time.ms_per_s;
    }

    fn readStandard(self: *Transport, buf: []u8) !usize {
        self.log.debug("ssh2.Transport readStandard requested", .{});

        try self.session_lock.lock(self.io);

        // because nonblock we will just eagain forever (really until the timeout catches us)
        // if we dont check explicitly for eof, so do that
        if (ssh2.libssh2_channel_eof(self.initial_channel.?) == 1) {
            self.session_lock.unlock(self.io);

            return errors.ScrapliError.EOF;
        }

        // only locked around the actual read (and eof check), not waiting on kqueue/epoll stuff
        const n = ssh2.libssh2_channel_read_ex(
            self.initial_channel.?,
            @as(c_int, 0),
            &buf[0],
            @intCast(buf.len),
        );

        self.session_lock.unlock(self.io);

        if (n == ssh2.LIBSSH2_ERROR_EAGAIN) {
            try self.waiter.waitTimeout(self.socket.?, try self.sendKeepalive());

            return 0;
        } else if (n < 0) {
            self.last_error.set("ssh2.Transport readStandard: transport read failed");

            return errors.wrapCriticalError(
                errors.ScrapliError.Transport,
                @src(),
                self.log,
                "ssh2.Transport readStandard: transport read failed, rc {d}",
                .{n},
            );
        }

        return @intCast(n);
    }

    fn readProxied(self: *Transport, buf: []u8) !usize {
        self.log.debug("ssh2.Transport readProxied requested", .{});

        const pw = self.proxy_wrapper.?;

        while (true) {
            // the lock also covers the proxy wrapper pumping: that drives the jump host session
            // and the socketpair, which the writer (flushProxyPipe) uses concurrently
            try self.session_lock.lock(self.io);

            if (ssh2.libssh2_channel_eof(self.proxy_channel.?) == 1) {
                self.session_lock.unlock(self.io);
                return errors.ScrapliError.EOF;
            }

            const n = ssh2.libssh2_channel_read_ex(
                self.proxy_channel.?,
                @as(c_int, 0),
                &buf[0],
                @intCast(buf.len),
            );

            // need to make sure we are flushing things the *other* way too -- as in back to
            // the server because if we dont do this our acks and such wont get there
            pw.pipeToChannel() catch |err| {
                switch (err) {
                    error.WouldBlock => {},
                    else => {
                        self.session_lock.unlock(self.io);
                        return err;
                    },
                }
            };

            if (n == ssh2.LIBSSH2_ERROR_EAGAIN) {
                pw.channelToPipe() catch |err| {
                    const pending = pw.hasPendingToPipe();

                    self.session_lock.unlock(self.io);

                    switch (err) {
                        error.WouldBlock => {
                            // socketpair full: the proxied session read drains it, so dont
                            // wait on the socket (that may stay quiet) with data still pending
                            if (pending) {
                                continue;
                            }

                            try self.waiter.waitTimeout(self.socket.?, try self.sendKeepalive());

                            return 0;
                        },
                        else => return err,
                    }
                };

                self.session_lock.unlock(self.io);

                continue;
            }

            self.session_lock.unlock(self.io);

            if (n < 0) {
                self.last_error.set("ssh2.Transport readProxied: transport read failed");

                return errors.wrapCriticalError(
                    errors.ScrapliError.Transport,
                    @src(),
                    self.log,
                    "ssh2.Transport readProxied: transport read failed, rc {d}",
                    .{n},
                );
            }

            return @intCast(n);
        }
    }

    fn logHostKey(self: *Transport) void {
        var hostkey_len: usize = 0;
        var hostkey_type: c_int = 0;

        const hostkey_ptr = ssh2.libssh2_session_hostkey(
            self.initial_session,
            &hostkey_len,
            &hostkey_type,
        );

        if (hostkey_ptr == null or hostkey_len == 0) {
            return;
        }

        const key_bytes = @as([*]const u8, @ptrCast(hostkey_ptr))[0..hostkey_len];

        const digest_size = std.crypto.hash.sha2.Sha256.digest_length;
        const b64_buf_size = comptime std.base64.standard_no_pad.Encoder.calcSize(digest_size);

        var sha256_digest: [digest_size]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(key_bytes, &sha256_digest, .{});

        var b64_buf: [b64_buf_size]u8 = undefined;
        const fingerprint = std.base64.standard_no_pad.Encoder.encode(
            &b64_buf,
            &sha256_digest,
        );

        const key_type_str = switch (hostkey_type) {
            ssh2.LIBSSH2_HOSTKEY_TYPE_RSA => "ssh-rsa",
            ssh2.LIBSSH2_HOSTKEY_TYPE_DSS => "ssh-dss",
            ssh2.LIBSSH2_HOSTKEY_TYPE_ECDSA_256 => "ecdsa-sha2-nistp256",
            ssh2.LIBSSH2_HOSTKEY_TYPE_ECDSA_384 => "ecdsa-sha2-nistp384",
            ssh2.LIBSSH2_HOSTKEY_TYPE_ECDSA_521 => "ecdsa-sha2-nistp521",
            ssh2.LIBSSH2_HOSTKEY_TYPE_ED25519 => "ssh-ed25519",
            else => "unknown",
        };

        self.log.debug(
            "ssh2.Transport: server host key: {s} SHA256:{s}",
            .{
                key_type_str,
                fingerprint,
            },
        );
    }

    /// Reads content from the transport session -- dispatches to the appropriate write method based
    /// on being a "normal" or a proxied connection.
    pub fn read(self: *Transport, buf: []u8) !usize {
        self.log.trace("ssh2.Transport read requested", .{});

        if (self.socket == null) {
            const last_error = "ssh2.Transport read: read attempted, but transport not opened";

            self.last_error.set(last_error);

            return errors.wrapCriticalError(
                errors.ScrapliError.Transport,
                @src(),
                self.log,
                last_error,
                .{},
            );
        }

        if (self.options.proxy_jump_options == null) {
            return self.readStandard(buf);
        } else {
            return self.readProxied(buf);
        }
    }

    /// Sends `data` as a file to `destination` on the device with scp (the legacy rcp style
    /// protocol, `scp -t`, which is what ios/ios-xe and friends speak). The transfer runs over its
    /// own, short lived ssh connection built from this transport's options (so incl. proxy jump
    /// and keepalives) and the given host/port/auth: ios-xe refuses a second session channel on
    /// a connection, so the scp exec can not share the connection of the open shell. The shell
    /// session (and its read loop) is never touched.
    pub fn sendFile(
        self: *Transport,
        cancel: ?*bool,
        start_time: std.Io.Timestamp,
        operation_timeout_ns: u64,
        host: []const u8,
        port: u16,
        auth_options: auth.Options,
        destination: []const u8,
        data: []const u8,
        mode: u32,
    ) !void {
        self.log.info("ssh2.Transport sendFile requested", .{});

        var t = try Transport.init(self.allocator, self.io, self.log, self.options);
        defer t.deinit();

        t.scpConnectAndSend(
            cancel,
            start_time,
            operation_timeout_ns,
            host,
            port,
            auth_options,
            destination,
            data,
            mode,
        ) catch |err| {
            self.last_error.set(t.last_error.get());

            return err;
        };
    }

    fn scpConnectAndSend(
        self: *Transport,
        cancel: ?*bool,
        start_time: std.Io.Timestamp,
        operation_timeout_ns: u64,
        host: []const u8,
        port: u16,
        auth_options: auth.Options,
        destination: []const u8,
        data: []const u8,
        mode: u32,
    ) !void {
        // validate before connecting, no point in a connection for a header we can not send
        var command_buf: [scp_max_destination_len + 16]u8 = undefined;
        const command = scpCommand(&command_buf, destination) catch {
            self.last_error.set(
                "ssh2.Transport sendFile: invalid destination, must be non-empty, at most " ++
                    "1024 bytes, without control characters and naming a file",
            );

            return errors.ScrapliError.Operation;
        };

        var header_buf: [scp_max_destination_len + 64]u8 = undefined;
        const header = scpFileHeader(&header_buf, mode, data.len, destination) catch {
            self.last_error.set("ssh2.Transport sendFile: invalid destination file name");

            return errors.ScrapliError.Operation;
        };

        defer self.close();

        {
            errdefer {
                if (self.proxy_wrapper) |pw| {
                    pw.stop();
                }
            }

            try self.connect(cancel, start_time, operation_timeout_ns, host, port, auth_options);
        }

        // from here on the bytes between jump host channel and proxied session are pumped from
        // this thread in scpWait -- the wrapper threads would use the jump host session
        // concurrently with us
        if (self.proxy_wrapper) |pw| {
            pw.stop();
        }

        const channel = try self.scpOpenChannel(cancel, start_time, operation_timeout_ns);
        defer {
            self.scpCloseChannel(cancel, start_time, operation_timeout_ns, channel);

            self.session_lock.lock(self.io) catch {};
            defer self.session_lock.unlock(self.io);

            libssh2FreeChannel(self.io, channel, self.log);
        }

        try self.scpExec(cancel, start_time, operation_timeout_ns, channel, command);
        try self.scpReadResponse(cancel, start_time, operation_timeout_ns, channel, "exec");

        try self.scpWriteAll(cancel, start_time, operation_timeout_ns, channel, header);
        try self.scpReadResponse(cancel, start_time, operation_timeout_ns, channel, "header");

        try self.scpWriteAll(cancel, start_time, operation_timeout_ns, channel, data);
        try self.scpWriteAll(cancel, start_time, operation_timeout_ns, channel, &[_]u8{0});
        try self.scpReadResponse(cancel, start_time, operation_timeout_ns, channel, "data");

        self.log.info(
            "ssh2.Transport sendFile: sent {d} bytes to '{s}'",
            .{ data.len, destination },
        );
    }

    fn scpDeviceSession(self: *Transport) *ssh2.LIBSSH2_SESSION {
        return self.proxy_session orelse self.initial_session.?;
    }

    fn scpCheckDeadline(
        self: *Transport,
        cancel: ?*bool,
        start_time: std.Io.Timestamp,
        operation_timeout_ns: u64,
    ) !void {
        if (cancellation.cancelled(cancel)) {
            self.last_error.set("ssh2.Transport sendFile: operation cancelled");

            return errors.ScrapliError.Cancelled;
        }

        if (operation_timeout_ns != 0 and
            start_time.untilNow(self.io, .awake).nanoseconds > operation_timeout_ns)
        {
            self.last_error.set("ssh2.Transport sendFile: operation timeout exceeded");

            return errors.ScrapliError.TimeoutExceeded;
        }
    }

    /// Moves pending bytes between the jump host channel and the proxied session's socket pair,
    /// returning true if anything moved.
    fn scpPumpProxy(self: *Transport, pw: *ProxyWrapper) !bool {
        // the pumps drive the jump host session, which the session lock guards
        try self.session_lock.lock(self.io);
        defer self.session_lock.unlock(self.io);

        var progressed = false;

        // bounded so a fast stream can not starve the deadline/cancel checks of our caller
        for (0..64) |_| {
            var moved = true;

            pw.pipeToChannel() catch |err| switch (err) {
                error.WouldBlock => moved = false,
                else => {
                    self.last_error.set("ssh2.Transport sendFile: proxy jump connection failed");

                    return err;
                },
            };

            const to_channel_moved = moved;
            moved = true;

            pw.channelToPipe() catch |err| switch (err) {
                error.WouldBlock => moved = false,
                else => {
                    self.last_error.set("ssh2.Transport sendFile: proxy jump connection closed");

                    return err;
                },
            };

            if (!to_channel_moved and !moved) {
                break;
            }

            progressed = true;
        }

        return progressed;
    }

    /// Is the "eagain" step of every scp loop: checks deadline/cancel, pumps proxy jump bytes,
    /// sends a due keepalive and, if nothing moved, waits a little for the socket.
    fn scpWait(
        self: *Transport,
        cancel: ?*bool,
        start_time: std.Io.Timestamp,
        operation_timeout_ns: u64,
    ) !void {
        try self.scpCheckDeadline(cancel, start_time, operation_timeout_ns);

        var progressed = false;

        if (self.proxy_wrapper) |pw| {
            progressed = try self.scpPumpProxy(pw);
        }

        _ = try self.sendKeepalive();

        if (!progressed) {
            // short wait: an eagain on write (window/socket full) is not signalled by readability
            try self.waiter.waitTimeout(self.socket.?, scp_wait_ms);
        }
    }

    fn scpOpenChannel(
        self: *Transport,
        cancel: ?*bool,
        start_time: std.Io.Timestamp,
        operation_timeout_ns: u64,
    ) !*ssh2.LIBSSH2_CHANNEL {
        const session = self.scpDeviceSession();

        while (true) {
            try self.session_lock.lock(self.io);
            const channel = libssh2ChannelOpenSession(session);
            const rc = ssh2.libssh2_session_last_errno(session);
            self.session_lock.unlock(self.io);

            if (channel) |chan| {
                return chan;
            }

            if (rc == ssh2.LIBSSH2_ERROR_EAGAIN) {
                try self.scpWait(cancel, start_time, operation_timeout_ns);

                continue;
            }

            self.last_error.setFmt(
                "ssh2.Transport sendFile: device refused opening a session channel, rc {d}",
                .{rc},
                "ssh2.Transport sendFile: device refused opening a session channel",
            );

            return errors.ScrapliError.Transport;
        }
    }

    fn scpExec(
        self: *Transport,
        cancel: ?*bool,
        start_time: std.Io.Timestamp,
        operation_timeout_ns: u64,
        channel: *ssh2.LIBSSH2_CHANNEL,
        command: []const u8,
    ) !void {
        const request = "exec";

        while (true) {
            try self.session_lock.lock(self.io);
            const rc = ssh2.libssh2_channel_process_startup(
                channel,
                request.ptr,
                request.len,
                command.ptr,
                @intCast(command.len),
            );
            self.session_lock.unlock(self.io);

            if (rc == 0) {
                return;
            } else if (rc == ssh2.LIBSSH2_ERROR_EAGAIN) {
                try self.scpWait(cancel, start_time, operation_timeout_ns);

                continue;
            }

            self.last_error.setFmt(
                "ssh2.Transport sendFile: device refused the scp exec request (is the scp " ++
                    "server enabled?), rc {d}",
                .{rc},
                "ssh2.Transport sendFile: device refused the scp exec request",
            );

            return errors.ScrapliError.Operation;
        }
    }

    fn scpWriteAll(
        self: *Transport,
        cancel: ?*bool,
        start_time: std.Io.Timestamp,
        operation_timeout_ns: u64,
        channel: *ssh2.LIBSSH2_CHANNEL,
        buf: []const u8,
    ) !void {
        var written: usize = 0;

        while (written < buf.len) {
            // deadline/cancel are also checked while data flows, not only on eagain
            try self.scpCheckDeadline(cancel, start_time, operation_timeout_ns);

            const remaining = buf[written..];
            const chunk = remaining[0..@min(remaining.len, scp_write_chunk_size)];

            try self.session_lock.lock(self.io);
            const n = ssh2.libssh2_channel_write_ex(channel, 0, chunk.ptr, chunk.len);
            self.session_lock.unlock(self.io);

            if (n == ssh2.LIBSSH2_ERROR_EAGAIN or n == 0) {
                try self.scpWait(cancel, start_time, operation_timeout_ns);

                continue;
            }

            if (n < 0) {
                self.last_error.setFmt(
                    "ssh2.Transport sendFile: write failed after {d} of {d} bytes, rc {d}",
                    .{ written, buf.len, n },
                    "ssh2.Transport sendFile: write failed",
                );

                return errors.ScrapliError.Transport;
            }

            written += @intCast(n);

            if (self.proxy_wrapper) |pw| {
                _ = try self.scpPumpProxy(pw);
            }
        }
    }

    /// Reads one scp protocol response; errors w/ the device's message if it is not an "ok".
    fn scpReadResponse(
        self: *Transport,
        cancel: ?*bool,
        start_time: std.Io.Timestamp,
        operation_timeout_ns: u64,
        channel: *ssh2.LIBSSH2_CHANNEL,
        step: []const u8,
    ) !void {
        var buf: [512]u8 = undefined;
        var len: usize = 0;

        while (true) {
            switch (parseScpResponse(buf[0..len])) {
                .ok => return,
                .err => |message| {
                    self.last_error.setFmt(
                        "ssh2.Transport sendFile: device scp error after {s}: {s}",
                        .{ step, std.mem.trim(u8, message, " \t\r\n") },
                        "ssh2.Transport sendFile: device scp error",
                    );

                    return errors.ScrapliError.Operation;
                },
                .incomplete => {},
            }

            if (len == buf.len) {
                self.last_error.setFmt(
                    "ssh2.Transport sendFile: unexpected scp response after {s}: {s}",
                    .{ step, buf[0..@min(len, 256)] },
                    "ssh2.Transport sendFile: unexpected scp response",
                );

                return errors.ScrapliError.Operation;
            }

            try self.session_lock.lock(self.io);
            const n = ssh2.libssh2_channel_read_ex(channel, 0, &buf[len], buf.len - len);
            const eof = ssh2.libssh2_channel_eof(channel) == 1;
            self.session_lock.unlock(self.io);

            if (n > 0) {
                len += @intCast(n);

                continue;
            }

            if (n < 0 and n != ssh2.LIBSSH2_ERROR_EAGAIN) {
                self.last_error.setFmt(
                    "ssh2.Transport sendFile: read failed after {s}, rc {d}",
                    .{ step, n },
                    "ssh2.Transport sendFile: read failed",
                );

                return errors.ScrapliError.Transport;
            }

            if (eof) {
                var stderr_buf: [256]u8 = undefined;
                const stderr = self.scpReadStderr(channel, &stderr_buf);

                self.last_error.setFmt(
                    "ssh2.Transport sendFile: device closed the scp channel after {s}: {s}{s}",
                    .{
                        step,
                        std.mem.trim(u8, buf[0..len], " \t\r\n\x00\x01\x02"),
                        std.mem.trim(u8, stderr, " \t\r\n"),
                    },
                    "ssh2.Transport sendFile: device closed the scp channel",
                );

                return errors.ScrapliError.Operation;
            }

            try self.scpWait(cancel, start_time, operation_timeout_ns);
        }
    }

    fn scpReadStderr(self: *Transport, channel: *ssh2.LIBSSH2_CHANNEL, buf: []u8) []const u8 {
        self.session_lock.lock(self.io) catch return "";
        defer self.session_lock.unlock(self.io);

        const n = ssh2.libssh2_channel_read_ex(
            channel,
            ssh2.SSH_EXTENDED_DATA_STDERR,
            buf.ptr,
            buf.len,
        );

        if (n <= 0) {
            return "";
        }

        return buf[0..@intCast(n)];
    }

    /// Best effort: sends eof, waits (briefly) for the device to finish and closes the channel.
    /// The connection is torn down right after anyway, so failures here are only logged.
    fn scpCloseChannel(
        self: *Transport,
        cancel: ?*bool,
        start_time: std.Io.Timestamp,
        operation_timeout_ns: u64,
        channel: *ssh2.LIBSSH2_CHANNEL,
    ) void {
        const close_start = std.Io.Timestamp.now(self.io, .awake);

        var sent_eof = false;

        while (close_start.untilNow(self.io, .awake).nanoseconds < scp_close_timeout_ns) {
            self.session_lock.lock(self.io) catch return;
            const rc = if (!sent_eof)
                ssh2.libssh2_channel_send_eof(channel)
            else
                ssh2.libssh2_channel_close(channel);
            self.session_lock.unlock(self.io);

            if (rc == 0) {
                if (sent_eof) {
                    return;
                }

                sent_eof = true;

                continue;
            }

            if (rc != ssh2.LIBSSH2_ERROR_EAGAIN) {
                self.log.debug("ssh2.Transport sendFile: closing scp channel, rc {d}", .{rc});

                return;
            }

            // zlint-disable suppressed-errors -- best effort, see above
            self.scpWait(cancel, start_time, operation_timeout_ns) catch return;
        }

        self.log.debug("ssh2.Transport sendFile: timed out closing scp channel", .{});
    }

    /// Unblocks any in progress reads and sets the prepare close flag, this prevents us from
    /// making a final read the fd that we are about to nuke.
    pub fn prepareClose(self: *Transport) !void {
        try self.waiter.unblock();
    }
};

/// Longest scp destination we accept -- also bounds the stack buffers for command and header.
const scp_max_destination_len: usize = 1024;
/// Most bytes handed to a single channel write during an scp transfer.
const scp_write_chunk_size: usize = 32_768;
/// Longest wait for socket activity before an scp loop checks deadline/cancel/keepalive again.
const scp_wait_ms: u32 = 5;
/// Longest (best effort) wait for the device to close the scp channel after a transfer.
const scp_close_timeout_ns: u64 = 5 * std.time.ns_per_s;

/// Is a parsed response of a remote `scp -t` (sink) to the source.
pub const ScpResponse = union(enum) {
    /// not enough bytes yet
    incomplete,
    /// a single 0x00 -- go ahead/success
    ok,
    /// 0x01 (warning) or 0x02 (fatal) plus message, or a newline terminated line not speaking the
    /// protocol at all (devices print cli style errors like "% Invalid input" there)
    err: []const u8,
};

/// Parses the response of an scp sink from the start of buf.
pub fn parseScpResponse(buf: []const u8) ScpResponse {
    if (buf.len == 0) {
        return .incomplete;
    }

    if (buf[0] == 0) {
        return .ok;
    }

    const newline = std.mem.findScalar(u8, buf, '\n') orelse return .incomplete;

    if (buf[0] == 1 or buf[0] == 2) {
        return .{ .err = buf[1..newline] };
    }

    return .{ .err = buf[0..newline] };
}

fn scpDestinationValid(destination: []const u8) bool {
    if (destination.len == 0 or destination.len > scp_max_destination_len) {
        return false;
    }

    for (destination) |char| {
        if (char < 0x20 or char == 0x7f) {
            return false;
        }
    }

    return true;
}

/// Writes the remote command for an scp upload ("scp -t <destination>") into buf. The destination
/// is passed as is -- network os scp servers do not run a shell, they parse the path themselves.
pub fn scpCommand(buf: []u8, destination: []const u8) ![]const u8 {
    if (!scpDestinationValid(destination)) {
        return errors.ScrapliError.Operation;
    }

    return std.fmt.bufPrint(buf, "scp -t {s}", .{destination});
}

/// Returns the file name part of an scp destination: whatever follows the last '/' or ':' (so
/// "flash:a.cfg", "harddisk:/a.cfg" and "/tmp/a.cfg" all give "a.cfg").
pub fn scpFileName(destination: []const u8) []const u8 {
    const idx = std.mem.findLastAny(u8, destination, "/:") orelse return destination;

    return destination[idx + 1 ..];
}

/// Writes the scp file header ("C<mode> <size> <name>\n") into buf.
pub fn scpFileHeader(buf: []u8, mode: u32, size: usize, destination: []const u8) ![]const u8 {
    if (!scpDestinationValid(destination)) {
        return errors.ScrapliError.Operation;
    }

    const name = scpFileName(destination);
    if (name.len == 0) {
        return errors.ScrapliError.Operation;
    }

    return std.fmt.bufPrint(buf, "C{o:0>4} {d} {s}\n", .{ mode & 0o7777, size, name });
}

fn kbdInteractiveCallback(
    name: [*c]const u8,
    name_len: c_int,
    instruction: [*c]const u8,
    instruction_len: c_int,
    num_prompts: c_int,
    prompts: [*c]const ssh2.LIBSSH2_USERAUTH_KBDINT_PROMPT,
    responses: [*c]ssh2.LIBSSH2_USERAUTH_KBDINT_RESPONSE,
    abstract: [*c]?*anyopaque,
) callconv(.c) void {
    _ = name;
    _ = name_len;
    _ = instruction;
    _ = instruction_len;
    _ = prompts;

    if (num_prompts == 1) {
        if (abstract) |abstract_ptr| {
            const auth_callback_data_ptr: *AuthCallbackData = @ptrCast(@alignCast(abstract_ptr.*));

            const password_copy: [*c]u8 = @ptrCast(
                c.malloc(auth_callback_data_ptr.password_len + 1),
            );

            @memcpy(
                password_copy[0..auth_callback_data_ptr.password_len],
                auth_callback_data_ptr.password[0..auth_callback_data_ptr.password_len],
            );
            password_copy[auth_callback_data_ptr.password_len] = 0;

            responses[0].text = password_copy;
            responses[0].length = @intCast(auth_callback_data_ptr.password_len);
        }
    }
}

test "transportInit" {
    var t = try Transport.init(
        std.testing.allocator,
        std.testing.io,
        logging.Logger{
            .allocator = std.testing.allocator,
        },
        .{},
    );

    t.deinit();
}

test "refAllDecls" {
    std.testing.refAllDecls(Transport);
}

test "parseScpResponse" {
    try std.testing.expectEqual(ScpResponse.incomplete, parseScpResponse(""));
    try std.testing.expectEqual(ScpResponse.ok, parseScpResponse("\x00"));
    try std.testing.expectEqual(ScpResponse.incomplete, parseScpResponse("\x01scp: no"));
    try std.testing.expectEqualStrings(
        "scp: nosuchfs:x: No such file",
        parseScpResponse("\x01scp: nosuchfs:x: No such file\n").err,
    );
    try std.testing.expectEqualStrings("fatal", parseScpResponse("\x02fatal\nmore").err);
    try std.testing.expectEqualStrings(
        "% Invalid input detected",
        parseScpResponse("% Invalid input detected\n").err,
    );
}

test "scpCommand" {
    var buf: [scp_max_destination_len + 16]u8 = undefined;

    try std.testing.expectEqualStrings(
        "scp -t flash:candidate.cfg",
        try scpCommand(&buf, "flash:candidate.cfg"),
    );
    try std.testing.expectError(errors.ScrapliError.Operation, scpCommand(&buf, ""));
    try std.testing.expectError(errors.ScrapliError.Operation, scpCommand(&buf, "a\nb"));
    const too_long: [scp_max_destination_len + 1]u8 = @splat('x');
    try std.testing.expectError(errors.ScrapliError.Operation, scpCommand(&buf, &too_long));
}

test "scpFileName" {
    try std.testing.expectEqualStrings("a.cfg", scpFileName("flash:a.cfg"));
    try std.testing.expectEqualStrings("a.cfg", scpFileName("harddisk:/a.cfg"));
    try std.testing.expectEqualStrings("a.cfg", scpFileName("bootflash:dir/a.cfg"));
    try std.testing.expectEqualStrings("a.cfg", scpFileName("a.cfg"));
    try std.testing.expectEqualStrings("", scpFileName("flash:"));
}

test "scpFileHeader" {
    var buf: [scp_max_destination_len + 64]u8 = undefined;

    try std.testing.expectEqualStrings(
        "C0644 2048 candidate.cfg\n",
        try scpFileHeader(&buf, 0o644, 2048, "flash:candidate.cfg"),
    );
    try std.testing.expectEqualStrings(
        "C0600 0 a\n",
        try scpFileHeader(&buf, 0o100600, 0, "harddisk:/a"),
    );
    try std.testing.expectError(
        errors.ScrapliError.Operation,
        scpFileHeader(&buf, 0o644, 1, "flash:"),
    );
}

fn transportInitForAllocFailures(allocator: std.mem.Allocator) !void {
    var t = try Transport.init(
        allocator,
        std.testing.io,
        logging.Logger{
            .allocator = allocator,
        },
        .{},
    );

    t.deinit();
}

test "transportInitAllocationFailures" {
    try std.testing.checkAllAllocationFailures(
        std.testing.allocator,
        transportInitForAllocFailures,
        .{},
    );
}

fn optionsInitForAllocFailures(allocator: std.mem.Allocator) !void {
    // options w/ all owned fields populated so allocation failures at any point during the
    // copy exercise the partial-failure cleanup path (and would catch any invalid free of
    // caller owned memory)
    const o = try Options.init(
        allocator,
        .{
            .known_hosts_path = "/some/known_hosts",
            .proxy_jump_options = .{
                .host = "jumphost",
                .username = "admin",
                .password = "password",
                .private_key_path = "/some/key",
                .private_key_passphrase = "passphrase",
            },
        },
    );

    o.deinit(allocator);
}

test "optionsInitAllocationFailures" {
    try std.testing.checkAllAllocationFailures(
        std.testing.allocator,
        optionsInitForAllocFailures,
        .{},
    );
}
