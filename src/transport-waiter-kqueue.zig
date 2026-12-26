const std = @import("std");

const errors = @import("errors.zig");

const unblock_ident = 1;

/// Is the kqueue (darwin) waiter for the transports.
pub const KqueueWaiter = struct {
    kq: std.posix.fd_t,
    fd: ?std.posix.fd_t = null,

    /// Initializes the kqueue waiter.
    pub fn init() !KqueueWaiter {
        const kq = try std.Io.Kqueue.createFileDescriptor();

        const user_event = std.posix.Kevent{
            .ident = unblock_ident,
            .filter = std.c.EVFILT.USER,
            .flags = std.c.EV.ADD | std.c.EV.CLEAR,
            .fflags = 0,
            .data = 0,
            .udata = 0,
        };

        const rc = std.c.kevent(
            kq,
            &[_]std.posix.Kevent{user_event},
            1,
            &[_]std.posix.Kevent{},
            0,
            null,
        );
        if (rc == -1) {
            return errors.ScrapliError.Transport;
        }

        return KqueueWaiter{
            .kq = kq,
        };
    }

    /// Deinitializes the kqueue waiter.
    pub fn deinit(self: KqueueWaiter) void {
        _ = std.c.close(self.kq);
    }

    fn registerFd(self: *KqueueWaiter, fd: std.posix.fd_t) !void {
        self.fd = fd;

        const ev = std.posix.Kevent{
            .ident = @intCast(fd),
            .filter = std.c.EVFILT.READ,
            // level triggered, so bascially as long as there is data on the fd, if we added
            // EV.CLEAR it becomes edge triggered so its only on *new* data -- that would break for
            // at a minimum the telnet control char handling where we read only a single byte while
            // figuring out what to do for the control sequences.
            .flags = std.c.EV.ADD,
            .fflags = 0,
            .data = 0,
            .udata = 0,
        };

        const rc = std.c.kevent(
            self.kq,
            &[_]std.posix.Kevent{ev},
            1,
            &[_]std.posix.Kevent{},
            0,
            null,
        );
        if (rc == -1) {
            return errors.ScrapliError.Transport;
        }
    }

    /// Waits until the given fd has something to read, or if the fd is unblocked.
    pub fn wait(self: *KqueueWaiter, fd: std.posix.fd_t) !void {
        return self.waitTimeout(fd, null);
    }

    /// Waits until the given fd has something to read, the fd is unblocked, or (when set)
    /// timeout_ms elapsed -- the latter lets callers do periodic work (like ssh keepalives) while
    /// nothing arrives.
    pub fn waitTimeout(self: *KqueueWaiter, fd: std.posix.fd_t, timeout_ms: ?u32) !void {
        if (self.fd == null) {
            try self.registerFd(fd);
        }

        // fairly sure we need this to be sized to 2 -- for each event type we care about receiving
        // -- that is the there is data available and our unblock messages
        var out: [2]std.posix.Kevent = .{
            std.mem.zeroes(std.posix.Kevent),
            std.mem.zeroes(std.posix.Kevent),
        };

        const o_out = &out;
        const changelist = &[_]std.posix.Kevent{};

        var timeout: std.posix.timespec = undefined;
        if (timeout_ms) |ms| {
            timeout = .{
                .sec = @intCast(ms / std.time.ms_per_s),
                .nsec = @intCast((ms % std.time.ms_per_s) * std.time.ns_per_ms),
            };
        }

        while (true) {
            const rc = std.posix.system.kevent(
                self.kq,
                changelist.ptr,
                std.math.cast(c_int, changelist.len) orelse return error.Overflow,
                o_out.ptr,
                std.math.cast(c_int, out.len) orelse return error.Overflow,
                if (timeout_ms != null) &timeout else null,
            );
            switch (std.posix.errno(rc)) {
                .SUCCESS => return,
                .ACCES => return error.AccessDenied,
                .FAULT => unreachable,
                // in std lib BADF is unreachable, but in our case we may have a process shot
                // out from under us (like on connection refused and fd gets freed right away)
                // because we are exec'ing /bin/ssh, so... we just return an EOF rather than
                // unreachable
                .BADF => return error.EOF,
                .INTR => continue,
                .INVAL => unreachable,
                .NOENT => return error.EventNotFound,
                .NOMEM => return error.SystemResources,
                .SRCH => return error.ProcessNotFound,
                else => unreachable,
            }
        }
    }

    /// Unblocks the waiter when it is waiting.
    pub fn unblock(self: *KqueueWaiter) !void {
        const event = std.posix.Kevent{
            .ident = unblock_ident,
            .filter = std.c.EVFILT.USER,
            .flags = 0,
            .fflags = std.c.NOTE.TRIGGER,
            .data = 0,
            .udata = 0,
        };

        const rc = std.c.kevent(
            self.kq,
            &[_]std.posix.Kevent{event},
            1,
            &[_]std.posix.Kevent{},
            0,
            null,
        );
        if (rc == -1) {
            return errors.ScrapliError.Transport;
        }
    }
};
