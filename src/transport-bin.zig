const std = @import("std");

const c = @import("c");

const auth = @import("auth.zig");
const errors = @import("errors.zig");
const file = @import("file.zig");
const logging = @import("logging.zig");
const transport_waiter = @import("transport-waiter.zig");

extern fn setsid() callconv(.c) i32;

// no explicit path, let the shell find it for us -- obv users can just override this anyway if they
// have some unique requirement.
const default_ssh_bin: []const u8 = "ssh";
const default_term_height: u16 = 254;
const default_term_width: u16 = 80;
const default_eagain_delay_ns: u64 = 100_000;

const PtyHandle = struct {
    fd: c_int,
    pid: std.c.pid_t,
};

/// Holds bin transport options.
pub const Options = struct {
    bin: []const u8 = default_ssh_bin,
    // extra means append to "standard" args, override overides everything except for the bin,
    // if you want to override the bin you can do that, just set .bin field. both of these options
    // should be space delimited values like you would pass on the cli -- i.e.
    // "-o ProxyCommand='foo' -P 1234" etc.
    extra_open_args: ?[]const u8 = null,
    override_open_args: ?[]const u8 = null,
    ssh_config_path: ?[]const u8 = null,
    known_hosts_path: ?[]const u8 = null,
    enable_strict_key: bool = false,
    term_height: u16 = default_term_height,
    term_width: u16 = default_term_width,
    netconf: bool = false,

    fn init(allocator: std.mem.Allocator, opts: Options) !Options {
        var o = opts;

        // reset the owned pointer fields so the owned copy only ever holds pointers this init
        // actually duped -- that way a failure partway through only frees memory we own, never
        // the caller's
        o.bin = default_ssh_bin;
        o.extra_open_args = null;
        o.override_open_args = null;
        o.ssh_config_path = null;
        o.known_hosts_path = null;

        errdefer o.deinit(allocator);

        if (opts.bin.ptr != default_ssh_bin.ptr) {
            o.bin = try allocator.dupe(u8, opts.bin);
        }

        if (opts.extra_open_args) |extra_open_args| {
            o.extra_open_args = try allocator.dupe(u8, extra_open_args);
        }

        if (opts.override_open_args) |override_open_args| {
            o.override_open_args = try allocator.dupe(u8, override_open_args);
        }

        if (opts.ssh_config_path) |ssh_config_path| {
            o.ssh_config_path = try allocator.dupe(u8, ssh_config_path);
        }

        if (opts.known_hosts_path) |known_hosts_path| {
            o.known_hosts_path = try allocator.dupe(u8, known_hosts_path);
        }

        return o;
    }

    fn deinit(self: Options, allocator: std.mem.Allocator) void {
        if (self.bin.ptr != default_ssh_bin.ptr) {
            allocator.free(self.bin);
        }

        if (self.extra_open_args) |extra_open_args| {
            allocator.free(extra_open_args);
        }

        if (self.override_open_args) |override_open_args| {
            allocator.free(override_open_args);
        }

        if (self.ssh_config_path) |ssh_config_path| {
            allocator.free(ssh_config_path);
        }

        if (self.known_hosts_path) |known_hosts_path| {
            allocator.free(known_hosts_path);
        }
    }
};

/// The "bin" (binary invoker/wrapper) transport object.
pub const Transport = struct {
    allocator: std.mem.Allocator,
    io: std.Io,

    log: logging.Logger,

    options: Options,
    waiter: transport_waiter.Waiter,
    closing: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),

    fd: ?std.posix.fd_t = null,
    pid: ?std.c.pid_t = null,

    last_error: errors.LastError = .{},

    /// Initializes the transport.
    pub fn init(
        allocator: std.mem.Allocator,
        io: std.Io,
        log: logging.Logger,
        options: Options,
    ) !Transport {
        logging.traceWithSrc(log, @src(), "bin.Transport initializing", .{});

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
        };
    }

    /// Deinitializes the transport.
    pub fn deinit(self: *Transport) void {
        logging.traceWithSrc(self.log, @src(), "bin.Transport deinitializing", .{});

        self.options.deinit(self.allocator);
        self.waiter.deinit();
    }

    /// Returns the last error message recorded by this transport (empty if none).
    pub fn getLastError(self: *Transport) []const u8 {
        return self.last_error.get();
    }

    fn buildArgs(
        self: *Transport,
        allocator: std.mem.Allocator,
        open_args: *std.ArrayList([]const u8),
        host: []const u8,
        port: u16,
        auth_options: auth.Options,
        operation_timeout_ns: u64,
    ) !void {
        if (self.options.override_open_args) |override_open_args| {
            var override_args_iterator = std.mem.splitSequence(
                u8,
                override_open_args,
                " ",
            );

            while (override_args_iterator.next()) |arg| {
                try open_args.append(
                    allocator,
                    arg,
                );
            }

            return;
        }

        try open_args.append(
            allocator,
            self.options.bin,
        );

        try open_args.append(
            allocator,
            host,
        );

        try open_args.append(
            allocator,
            "-p",
        );

        try open_args.append(
            allocator,
            try allocator.print(
                "{d}",
                .{port},
            ),
        );

        if (operation_timeout_ns != 0) {
            try open_args.append(
                allocator,
                "-o",
            );

            try open_args.append(
                allocator,
                try allocator.print(
                    "ConnectTimeout={d}",
                    .{operation_timeout_ns / std.time.ns_per_s},
                ),
            );

            try open_args.append(
                allocator,
                "-o",
            );

            try open_args.append(
                allocator,
                try allocator.print(
                    "ServerAliveInterval={d}",
                    .{operation_timeout_ns / std.time.ns_per_s},
                ),
            );
        }

        if (auth_options.username) |username| {
            try open_args.append(
                allocator,
                "-l",
            );

            try open_args.append(
                allocator,
                username,
            );
        }

        if (auth_options.private_key_path) |private_key_path| {
            try open_args.append(
                allocator,
                "-o",
            );

            const option = argFileOption(
                allocator,
                .identity_file,
                private_key_path,
            ) catch |err| {
                switch (err) {
                    error.OutOfMemory => {
                        self.last_error.set(
                            "bin.Transport buildArgs: private_key_path failed allocation",
                        );
                    },
                    else => {
                        self.last_error.set(
                            "bin.Transport buildArgs: private_key_path contains a line break" ++
                                " and can't be passed to ssh",
                        );
                    },
                }

                return err;
            };

            try open_args.append(
                allocator,
                option,
            );
        }

        if (auth_options.certificate_path) |certificate_path| {
            try open_args.append(
                allocator,
                "-o",
            );

            const option = argFileOption(
                allocator,
                .certificate_file,
                certificate_path,
            ) catch |err| {
                switch (err) {
                    error.OutOfMemory => {
                        self.last_error.set(
                            "bin.Transport buildArgs: certificate_path failed allocation",
                        );
                    },
                    else => {
                        self.last_error.set(
                            "bin.Transport buildArgs: certificate_path contains a line break" ++
                                " and can't be passed to ssh",
                        );
                    },
                }

                return err;
            };

            try open_args.append(
                allocator,
                option,
            );
        }

        if (self.options.ssh_config_path) |ssh_config_path| {
            try open_args.append(
                allocator,
                "-F",
            );

            try open_args.append(
                allocator,
                ssh_config_path,
            );
        }

        try open_args.append(
            allocator,
            "-o",
        );

        if (self.options.enable_strict_key) {
            try open_args.append(
                allocator,
                "StrictHostKeyChecking=yes",
            );
        } else {
            try open_args.append(
                allocator,
                "StrictHostKeyChecking=no",
            );

            // if not strict checking, just /dev/null em too
            try open_args.append(
                allocator,
                "-o",
            );

            try open_args.append(
                allocator,
                "UserKnownHostsFile=/dev/null",
            );
        }

        if (self.options.known_hosts_path) |known_hosts_path| {
            try open_args.append(
                allocator,
                "-o",
            );

            try open_args.append(
                allocator,
                try allocator.print(
                    "UserKnownHostsFile={s}",
                    .{known_hosts_path},
                ),
            );
        }

        if (self.options.extra_open_args) |extra_open_args| {
            if (extra_open_args.len > 0) {
                var extra_args_iterator = std.mem.splitSequence(
                    u8,
                    extra_open_args,
                    " ",
                );

                while (extra_args_iterator.next()) |arg| {
                    try open_args.append(
                        allocator,
                        arg,
                    );
                }
            }
        }

        if (self.options.netconf) {
            try open_args.append(
                allocator,
                "-s",
            );

            try open_args.append(
                allocator,
                "netconf",
            );
        }
    }

    /// Opens the transport object.
    pub fn open(
        self: *Transport,
        operation_timeout_ns: u64,
        host: []const u8,
        port: u16,
        auth_options: auth.Options,
    ) !void {
        self.log.info("bin.Transport open requested", .{});
        self.log.debug("bin.Transport open: host '{s}', port '{d}'", .{ host, port });

        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();

        var open_args: std.ArrayList([]const u8) = .empty;

        try self.buildArgs(
            arena.allocator(),
            &open_args,
            host,
            port,
            auth_options,
            operation_timeout_ns,
        );

        const joined_open_args = try std.mem.join(self.allocator, " ", open_args.items);
        defer self.allocator.free(joined_open_args);

        self.log.debug("bin.Transport open: using args '{s}'", .{joined_open_args});

        const pty = openPty(
            self.allocator,
            open_args.items,
            self.options.term_width,
            self.options.term_height,
            self.options.netconf,
        ) catch |err| {
            const last_error = "bin.Transport open: failed inizializing master_fd";

            self.last_error.set(last_error);

            return errors.wrapCriticalError(
                err,
                @src(),
                self.log,
                last_error,
                .{},
            );
        };

        self.fd = pty.fd;
        self.pid = pty.pid;
    }

    /// Closes the transport.
    pub fn close(self: *Transport) void {
        self.log.info("bin.Transport close requested", .{});

        if (self.fd) |fd| {
            _ = std.posix.system.close(fd);
        }

        self.fd = null;

        if (self.pid) |pid| {
            // kill the child too
            _ = std.c.kill(pid, std.posix.SIG.TERM);

            var status: c_int = 0;
            var attempts: usize = 0;

            var reaped = false;

            while (attempts < 50) : (attempts += 1) {
                if (std.c.waitpid(pid, &status, std.posix.W.NOHANG) != 0) {
                    // > 0 means we reaped it, < 0 means error (e.g. echild because something
                    // else already reaped it) -- either way there is nothing left to wait on
                    reaped = true;

                    break;
                }

                // best effort backoff
                self.io.sleep(
                    .{
                        .nanoseconds = 10 * std.time.ns_per_ms,
                    },
                    .awake,
                ) catch {}; // zlint-disable-line suppressed-errors
            }

            if (!reaped) {
                // still running after ~500ms of being asked nicely
                _ = std.c.kill(pid, std.posix.SIG.KILL);
                _ = std.c.waitpid(pid, &status, 0);
            }

            self.pid = null;
        }
    }

    /// Writes content to the transport session.
    pub fn write(self: *Transport, buf: []const u8) !void {
        self.log.debug("bin.Transport write requested", .{});

        if (self.fd == null) {
            const last_error = "bin.Transport write: write attempted, but transport not opened";

            self.last_error.set(last_error);

            return errors.wrapCriticalError(
                errors.ScrapliError.Transport,
                @src(),
                self.log,
                last_error,
                .{},
            );
        }

        var written: usize = 0;
        while (written < buf.len) {
            const rc = std.posix.system.write(
                self.fd.?,
                buf[written..].ptr,
                buf[written..].len,
            );
            switch (std.posix.errno(rc)) {
                .SUCCESS => written += @intCast(rc),
                std.posix.E.AGAIN => {
                    // best effort backoff
                    self.io.sleep(
                        .{
                            .nanoseconds = default_eagain_delay_ns,
                        },
                        .awake,
                    ) catch {}; // zlint-disable-line suppressed-errors
                },
                else => |err| {
                    const last_error = "bin.Transport write: writing to fd failed";

                    self.last_error.set(last_error);

                    return errors.wrapCriticalError(
                        std.posix.unexpectedErrno(err),
                        @src(),
                        self.log,
                        last_error,
                        .{},
                    );
                },
            }
        }
    }

    /// Reads content from the transport session.
    pub fn read(self: *Transport, buf: []u8) !usize {
        self.log.trace("bin.Transport read requested", .{});

        if (self.fd == null) {
            const last_error = "bin.Transport read: read attempted, but transport not opened";

            self.last_error.set(last_error);

            return errors.wrapCriticalError(
                errors.ScrapliError.Transport,
                @src(),
                self.log,
                last_error,
                .{},
            );
        }

        try self.waiter.wait(self.fd.?);

        if (self.closing.load(std.lang.AtomicOrder.acquire)) {
            return 0;
        }

        const n = std.posix.read(self.fd.?, buf) catch |err| {
            switch (err) {
                // linux pty read after the child exits returns EIO, which is just eof
                // same as the comment below basically just the linux side of it instead.
                error.InputOutput => return errors.ScrapliError.EOF,
                else => return errors.wrapWarnError(
                    err,
                    @src(),
                    self.log,
                    "bin.Transport read: failed reading from fd",
                    .{},
                ),
            }
        };

        if (n == 0) {
            // the waiter woke us up for a read but then we got nothing. i think this only happens
            // on darwin because i geuss reading from a closed pty child on linux returns EIO but
            // on darwin we just can read and get 0s back. in any case, reading 0 after the waiter
            // says we are readable means eof, so... return an eof.
            return errors.ScrapliError.EOF;
        }

        return n;
    }

    /// Unblocks any in progress reads and sets the prepare close flag, this prevents us from
    /// making a final read the fd that we are about to nuke.
    pub fn prepareClose(self: *Transport) !void {
        self.closing.store(true, std.lang.AtomicOrder.release);
        try self.waiter.unblock();
    }
};

fn openPty(
    allocator: std.mem.Allocator,
    open_args: [][]const u8,
    term_width: u16,
    term_height: u16,
    netconf: bool,
) !PtyHandle {
    const master_handle = std.posix.system.open(
        "/dev/ptmx",
        .{
            .ACCMODE = .RDWR,
            .NOCTTY = true,
        },
    );
    if (master_handle == -1) {
        return error.PtyError;
    }

    errdefer _ = std.c.close(master_handle);

    if (c.grantpt(master_handle) < 0) {
        return error.PtyError;
    }
    if (c.unlockpt(master_handle) < 0) {
        return error.PtyError;
    }

    const s_name = c.ptsname(master_handle);

    const slave_handle = std.posix.system.open(
        std.mem.span(s_name),
        .{
            .ACCMODE = .RDWR,
            .NOCTTY = true,
        },
    );
    if (slave_handle == -1) {
        return error.PtyError;
    }

    defer _ = std.c.close(slave_handle);

    // ensure the pty is non blocking
    try file.setNonBlocking(master_handle);

    const args = try allocator.alloc([*c]u8, open_args.len + 1);

    {
        errdefer allocator.free(args);

        var duped: usize = 0;
        errdefer {
            for (open_args[0..duped], 0..) |arg, i| {
                allocator.free(args[i][0 .. arg.len + 1]);
            }
        }

        for (open_args, 0..) |arg, i| {
            args[i] = try allocator.dupeSentinel(u8, arg, 0);
            duped = i + 1;
        }

        args[open_args.len] = null;
    }

    defer {
        for (open_args, 0..) |arg, i| {
            allocator.free(args[i][0 .. arg.len + 1]);
        }

        allocator.free(args);
    }

    const pid = c.fork();

    if (pid < 0) {
        return error.PtyError;
    } else if (pid == 0) {
        // if things fail it will be a little annoying but we'll just have to read the stdout/stderr
        // to see what happened
        openPtyChild(
            master_handle,
            slave_handle,
            @ptrCast(args.ptr),
            term_width,
            term_height,
            netconf,
        ) catch {
            c._exit(1);
        };

        unreachable;
    }

    // disable onlcr to make outputs nicer
    try setonlcr(master_handle);

    return PtyHandle{
        .fd = master_handle,
        .pid = pid,
    };
}

fn openPtyChild(
    master_handle: c_int,
    slave_handle: c_int,
    args: [*c]const [*c]u8,
    term_width: u16,
    term_height: u16,
    netconf: bool,
) !void {
    _ = std.c.close(master_handle);

    // calling setsid and ioctl to set ctty in zig os.linux functions does *not* work for...
    // reasons? but... the C bits work juuuuust fine
    if (setsid() == -1) {
        return error.PtyError;
    }

    if (std.posix.system.ioctl(
        slave_handle,
        c.TIOCSCTTY,
    ) != 0) {
        return error.PtyError;
    }

    try setonlcr(slave_handle);

    if (!netconf) {
        var ws = c.winsize{
            .ws_row = term_height,
            .ws_col = term_width,
            .ws_ypixel = 0,
            .ws_xpixel = 0,
        };

        const set_win_size_rc = std.posix.system.ioctl(
            slave_handle,
            @bitCast(@as(u32, c.TIOCSWINSZ)),
            @intFromPtr(&ws),
        );

        if (set_win_size_rc != 0) {
            return error.PtyError;
        }
    } else {
        // handled in parent
        setnoecho(slave_handle) catch {}; // zlint-disable-line suppressed-errors
    }

    // we'll know if things fail when we cant read anythinig from the child process
    _ = c.dup2(slave_handle, 0); // stdin
    _ = c.dup2(slave_handle, 1); // stdout
    _ = c.dup2(slave_handle, 2); // stderr

    _ = std.c.close(slave_handle);

    const rc = c.execvp(args[0], args);
    if (rc != 0) {
        c._exit(1);
    }
}

// note: term attrs are get/set via libc rather than std.posix -- current (at time of writing) zig
// 0.17.x dev had some change where the structs were diff sizes (between c and zig -- and zig called
// the syscall later) which caused illegal instruction things to happen.
// https://github.com/scrapli/libscrapli/actions/runs/31497796806/job/93799786834
fn setonlcr(fd: std.posix.fd_t) !void {
    // onlcr  (-onlcr)
    //     [Option Start] Map (do not map) NL to CR-NL on output.
    // SAFETY: c struct, filling it in the c way
    var term: c.struct_termios = undefined;

    if (c.tcgetattr(fd, &term) != 0) {
        return error.PtyError;
    }

    term.c_oflag &= ~@as(@TypeOf(term.c_oflag), c.ONLCR);

    if (c.tcsetattr(fd, c.TCSANOW, &term) != 0) {
        return error.PtyError;
    }
}

fn setnoecho(fd: std.posix.fd_t) !void {
    // SAFETY: c struct, filling it in the c way
    var term: c.struct_termios = undefined;

    if (c.tcgetattr(fd, &term) != 0) {
        return error.PtyError;
    }

    term.c_lflag &= ~@as(@TypeOf(term.c_lflag), c.ECHO);

    if (c.tcsetattr(fd, c.TCSANOW, &term) != 0) {
        return error.PtyError;
    }
}

const ArgFileType = enum {
    certificate_file,
    identity_file,
};

/// The `CertificateFile=...` or `IdentityFile=...` value of an `-o` option for `path`. ssh reads
/// an `-o` value as a config line -- split on whitespace unless double quoted, backslash escapes
/// inside quotes, and `%` tokens expanded -- so the path is double quoted, `"` and `\\` escaped
/// and `%` doubled. A path with a line break can't be passed this way and is an error.
fn argFileOption(
    allocator: std.mem.Allocator,
    fileType: ArgFileType,
    path: []const u8,
) ![]const u8 {
    if (std.mem.indexOfAny(u8, path, "\r\n") != null) {
        return errors.ScrapliError.Transport;
    }

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    switch (fileType) {
        .certificate_file => try out.appendSlice(allocator, "CertificateFile=\""),
        .identity_file => try out.appendSlice(allocator, "IdentityFile=\""),
    }

    for (path) |char| {
        switch (char) {
            '"', '\\' => {
                try out.append(allocator, '\\');
                try out.append(allocator, char);
            },
            '%' => try out.appendSlice(allocator, "%%"),
            else => try out.append(allocator, char),
        }
    }

    try out.append(allocator, '"');

    return out.toOwnedSlice(allocator);
}

test "argFileOption" {
    const cases = [_]struct {
        argFileType: ArgFileType = .certificate_file,
        path: []const u8,
        expected: []const u8,
    }{
        .{
            .path = "/home/user/.ssh/id_ed25519-cert.pub",
            .expected = "CertificateFile=\"/home/user/.ssh/id_ed25519-cert.pub\"",
        },
        .{
            .path = "/tmp/a b/key-cert.pub",
            .expected = "CertificateFile=\"/tmp/a b/key-cert.pub\"",
        },
        .{
            .path = "/tmp/q\"uote",
            .expected = "CertificateFile=\"/tmp/q\\\"uote\"",
        },
        .{
            .path = "/tmp/back\\slash",
            .expected = "CertificateFile=\"/tmp/back\\\\slash\"",
        },
        .{
            .path = "/tmp/50%cert",
            .expected = "CertificateFile=\"/tmp/50%%cert\"",
        },
        .{
            .argFileType = .identity_file,
            .path = "/tmp/50%cert",
            .expected = "IdentityFile=\"/tmp/50%%cert\"",
        },
    };

    for (cases) |case| {
        const actual = try argFileOption(std.testing.allocator, case.argFileType, case.path);
        defer std.testing.allocator.free(actual);

        try std.testing.expectEqualStrings(case.expected, actual);
    }

    try std.testing.expectError(
        errors.ScrapliError.Transport,
        argFileOption(std.testing.allocator, .certificate_file, "/tmp/new\nline"),
    );
}

test "argFileOptionAllocationFailures" {
    try std.testing.checkAllAllocationFailures(
        std.testing.allocator,
        argFileOptionForAllocFailures,
        .{},
    );
}

fn argFileOptionForAllocFailures(allocator: std.mem.Allocator) !void {
    const option = try argFileOption(allocator, .certificate_file, "/tmp/a \"b\" 50%");
    allocator.free(option);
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
            .bin = "/usr/local/bin/ssh",
            .extra_open_args = "-o SomeOption=yes",
            .override_open_args = "-o OtherOption=no",
            .ssh_config_path = "/some/ssh/config",
            .known_hosts_path = "/some/known_hosts",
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
