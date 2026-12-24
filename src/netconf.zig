const std = @import("std");

const xml = @import("xml");

const ascii = @import("ascii.zig");
const auth = @import("auth.zig");
const bytes = @import("bytes.zig");
const cancellation = @import("cancellation.zig");
const errors = @import("errors.zig");
const logging = @import("logging.zig");
const operation = @import("netconf-operation.zig");
const result = @import("netconf-result.zig");
const session = @import("session.zig");
const test_helper = @import("test-helper.zig");
const transport = @import("transport.zig");

/// Capability is a struct that holds information about an advertised capability from the netconf
/// server.
pub const Capability = struct {
    allocator: std.mem.Allocator,
    name: []const u8,
    revision: []const u8,
    raw: []const u8,

    fn deinit(self: *Capability) void {
        // raw is the main thing, then name/revision are views into that slice.
        self.allocator.free(self.raw);
    }
};

const capability_join_delimiter = "\n";

/// Defines possible callbacks for crafting client capabilities in response to the server's
/// hello message. This exists as a taggged union to more easily support native zig users with
/// nicer zig typing, as well as py/go/whatever other future ffi users w/ a callback with
/// a c compatible signature.
pub const ClientCapabilitiesCallback = union(enum) {
    z: *const fn (
        server_capabilities: std.ArrayList(Capability),
        negotiated_version: operation.Version,
    ) anyerror![]const u8,
    ffi: struct {
        user_data: usize,
        cb: *const fn (
            user_data: usize,
            cap_buf: *[]const u8,
        ) callconv(.c) *[]const u8,
    },
};

const default_netconf_port = 830;

pub const delimiter_version_1_0 = "]]>]]>";
pub const delimiter_version_1_1 = "##";

pub const version_1_0_capability_name = "urn:ietf:params:netconf:base:1.0";
pub const version_1_1_capability_name = "urn:ietf:params:netconf:base:1.1";

const base_capability_name = "urn:ietf:params:xml:ns:netconf:base:1.0";
// note: the xml namespace of the with-defaults element, *not* the with-defaults capability
// identifier (urn:ietf:params:netconf:capability:with-defaults:1.0) servers advertise in their
// hello - see scrapligo #269
const with_defaults_namespace = "urn:ietf:params:xml:ns:yang:ietf-netconf-with-defaults";
const get_schema_capability_name = "urn:ietf:params:xml:ns:yang:ietf-netconf-monitoring";

const message_id_attribute_prefix = "message-id=\"";
pub const subscription_id_attribute_prefix = "<subscription-id>";
pub const notification_prefix = "<notification";

const default_message_poll_interval_ns: u64 = 50_000_000;
const default_initial_operation_max_search_depth: u64 = 256;
const default_post_open_operation_max_search_depth: u64 = 32;

const ParseMessageVersion1_1Result = union(enum) {
    consumed: usize, // consumed a full message of this many bytes
    incomplete, // we accidentally matched too early(?) or just need more bytes to finish a msg
    trash, // trailing/non-chunk stuff, drop it in the trash
};

/// Options holds available options for the netconf driver.
pub const Options = struct {
    logger: ?logging.Logger = null,
    port: u16 = default_netconf_port,
    auth: auth.Options = .{},
    session: session.Options = .{},
    transport: transport.Options = .{
        .bin = .{},
    },
    error_tag: []const u8 = operation.default_rpc_error_tag,
    preferred_version: ?operation.Version = null,
    capabilities_callback: ?ClientCapabilitiesCallback = null,
    message_poll_interval_ns: u64 = default_message_poll_interval_ns,

    fn init(
        allocator: std.mem.Allocator,
        opts: Options,
    ) !Options {
        var o = opts;

        // reset the owned pointer field so a failed dupe below never frees the caller's memory
        o.error_tag = operation.default_rpc_error_tag;

        errdefer o.deinit(allocator);

        if (opts.error_tag.ptr != operation.default_rpc_error_tag.ptr) {
            o.error_tag = try allocator.dupe(u8, opts.error_tag);
        }

        return o;
    }

    /// Deinitializes the netconf options.
    pub fn deinit(
        self: Options,
        allocator: std.mem.Allocator,
    ) void {
        if (self.error_tag.ptr != operation.default_rpc_error_tag.ptr) {
            allocator.free(self.error_tag);
        }
    }

    fn validate(self: Options, log: logging.Logger) !void {
        switch (self.transport) {
            .bin => {
                if (self.auth.private_key_content != null) {
                    // its only a warning, for future things we may want to actually return errors
                    // here but in this particular case we'll just warn
                    log.warn("auth private_key_content set, but is ignored for bin transport", .{});
                }

                if (self.auth.certificateIgnored(true)) |why| {
                    log.warn("{s}", .{why});
                }
            },
            .ssh2 => {
                if (self.auth.certificateIgnored(false)) |why| {
                    log.warn("{s}", .{why});
                }
            },
            else => {},
        }
    }
};

/// Driver is the netconf "driver" struct.
pub const Driver = struct {
    allocator: std.mem.Allocator,
    io: std.Io,

    log: logging.Logger,

    host: []const u8,

    options: Options,

    session: session.Session,

    server_capabilities: std.ArrayList(Capability) = .empty,
    negotiated_version: operation.Version = .version_1_0,
    session_id: ?u64 = null,

    message_id: u64 = 101,

    messages: std.HashMap(
        u64,
        [2][]const u8,
        std.hash_map.AutoContext(u64),
        std.hash_map.default_max_load_percentage,
    ),
    messages_lock: std.Io.Mutex = .init,

    notifications: std.ArrayList([]const u8) = .empty,
    notifications_lock: std.Io.Mutex = .init,

    subscriptions: std.HashMap(
        u64,
        std.ArrayList([]const u8),
        std.hash_map.AutoContext(u64),
        std.hash_map.default_max_load_percentage,
    ),
    subscriptions_lock: std.Io.Mutex = .init,

    message_ready_lock: std.Io.Mutex = std.Io.Mutex.init,
    message_ready_condition: std.Io.Condition = std.Io.Condition.init,

    last_error: errors.LastError = .{},

    message_buf: std.ArrayList(u8) = .empty,

    // same concept as the session object -- a scratch buf (w/ same sizing caps/settings as
    // session) for message processing. holds the parsed (de-framed) message content plus the
    // journal of the framing we removed, so the raw message is reconstructable w/out ever
    // being stored (see bytes.zig)
    parsed_scratch: bytes.ProcessedBuf,

    /// Initialize a netconf object.
    pub fn init(
        allocator: std.mem.Allocator,
        io: std.Io,
        host: []const u8,
        options: Options,
    ) !*Driver {
        const log = options.logger orelse logging.Logger{
            .allocator = allocator,
        };

        logging.traceWithSrc(log, @src(), "netconf.Driver object initializing", .{});

        var o = try Options.init(allocator, options);
        errdefer o.deinit(allocator);

        switch (o.transport) {
            .bin => {
                o.transport.bin.netconf = true;
            },
            .ssh2 => {
                o.transport.ssh2.netconf = true;
            },
            .test_ => {
                // nothing to do for test transport, but its "allowed" so dont return an error
            },
            else => {
                return errors.wrapCriticalError(
                    errors.ScrapliError.Transport,
                    @src(),
                    log,
                    "netconf.Driver init: unsupported transport for netconf",
                    .{},
                );
            },
        }

        // netconf *never* normalizes -- force these settings
        o.session.normalize_line_feeds = false;
        o.session.normalize_trailing_whitespace = false;

        const d = init_driver: {
            var owned_session = try session.Session.init(
                allocator,
                io,
                log,
                delimiter_version_1_0,
                null,
                o.session,
                o.auth,
                o.transport,
            );
            errdefer owned_session.deinit();

            owned_session.options.operation_max_search_depth = default_initial_operation_max_search_depth;

            const d = try allocator.create(Driver);
            d.* = Driver{
                .allocator = allocator,
                .io = io,
                .log = log,
                .host = host,
                .options = o,
                .session = owned_session,
                .messages = std.HashMap(
                    u64,
                    [2][]const u8,
                    std.hash_map.AutoContext(u64),
                    std.hash_map.default_max_load_percentage,
                ).init(allocator),
                .subscriptions = std.HashMap(
                    u64,
                    std.ArrayList([]const u8),
                    std.hash_map.AutoContext(u64),
                    std.hash_map.default_max_load_percentage,
                ).init(allocator),
                .parsed_scratch = .init(),
            };

            break :init_driver d;
        };
        errdefer d.deinit();

        try d.message_buf.ensureTotalCapacity(
            allocator,
            @intCast(d.session.options.read_size),
        );

        try d.parsed_scratch.reserve(
            allocator,
            d.session.options.scratch_initial_size,
        );

        return d;
    }

    /// Deinitialize the netconf object -- nukes any stored messages (notifiations/subscriptions).
    pub fn deinit(self: *Driver) void {
        logging.traceWithSrc(self.log, @src(), "netconf.Driver object deinitializing", .{});

        self.session.deinit();

        for (self.server_capabilities.items) |*cap| {
            cap.deinit();
        }

        self.server_capabilities.deinit(self.allocator);

        // free any messages that were never fetched
        var messages_iterator = self.messages.valueIterator();
        while (messages_iterator.next()) |m| {
            self.allocator.free(m[0]);
            self.allocator.free(m[1]);
        }

        self.messages.deinit();

        // annnnd notifications
        for (self.notifications.items) |notif| {
            self.allocator.free(notif);
        }

        self.notifications.deinit(self.allocator);

        // and then subscriptions
        var subscriptions_iterator = self.subscriptions.valueIterator();
        while (subscriptions_iterator.next()) |sl| {
            for (sl.items) |s| {
                self.allocator.free(s);
            }

            sl.deinit(self.allocator);
        }

        self.subscriptions.deinit();

        self.options.deinit(self.allocator);

        self.message_buf.deinit(self.allocator);

        self.parsed_scratch.deinit(self.allocator);

        self.allocator.destroy(self);
    }

    /// Returns the last error for the driver, the session, or the transport. Slice only valid
    /// as long as the error does not change and the driver/session/transport are not deinit'd.
    pub fn getLastError(
        self: *Driver,
    ) []const u8 {
        if (self.last_error.len > 0) {
            return self.last_error.get();
        }

        if (self.session.last_error.len > 0) {
            return self.session.last_error.get();
        }

        return self.session.transport.getLastError();
    }

    fn newResult(
        self: *Driver,
        allocator: std.mem.Allocator,
        input: []const u8,
        operation_kind: operation.Kind,
    ) !*result.Result {
        self.log.debug(
            "netconf.Driver creating new Result object for operation {s}",
            .{@tagName(operation_kind)},
        );

        return result.Result.init(
            allocator,
            self.io,
            self.host,
            self.options.port,
            self.negotiated_version,
            self.options.error_tag,
            input,
            operation_kind,
        );
    }

    /// Open the netconf conection.
    pub fn open(
        self: *Driver,
        allocator: std.mem.Allocator,
        options: operation.OpenOptions,
    ) !*result.Result {
        self.log.info("netconf.Driver open requested", .{});

        const start_timestamp = std.Io.Timestamp.now(self.io, .awake);

        var res = try self.newResult(
            allocator,
            "",
            operation.Kind.open,
        );
        errdefer res.deinit();

        try res.record(
            try self.session.open(
                allocator,
                self.host,
                self.options.port,
                options.cancel,
            ),
        );

        switch (self.session.transport.implementation) {
            .bin, .test_ => {
                // bin test will already have the caps in the open result
            },
            else => {
                const received = try self.receiveServerCapabilities(
                    allocator,
                    options,
                    start_timestamp,
                );
                defer allocator.free(received);

                const combined_result = try allocator.print(
                    "{s}\n{s}",
                    .{
                        res.result,
                        received,
                    },
                );
                allocator.free(res.result);
                res.result = combined_result;
            },
        }

        // next we clean up the buf so we have a valid xml doc to send to process caps.
        // we have to get the qualified hello tag since some boxes can namespace that (i.e. junos
        // in rfc compliant mode).
        const qualified_hello_tag_info = Driver.findServerHelloQualifiedTag(
            res.result,
        ) orelse {
            const last_error = "netconf.Driver open: could not find qualified hello " ++
                "tag in server capabilities";

            self.last_error.set(last_error);

            return errors.wrapCriticalError(
                errors.ScrapliError.Driver,
                @src(),
                self.log,
                last_error,
                .{},
            );
        };

        var search_from: usize = 0;

        const cap_start_index = while (true) {
            const idx = std.mem.findPos(
                u8,
                res.result[0..qualified_hello_tag_info.end_index],
                search_from,
                qualified_hello_tag_info.qualified_tag,
            ) orelse {
                const last_error = "netconf.Driver open: could not find start of server " ++
                    "capabilities";

                self.last_error.set(last_error);

                return errors.wrapCriticalError(
                    errors.ScrapliError.Driver,
                    @src(),
                    self.log,
                    last_error,
                    .{},
                );
            };

            search_from = idx + 1;

            if (idx == 0 or res.result[idx - 1] != '<') {
                // previous char must be opening of tag, so if it isnt... we didnt find start.
                continue;
            }

            const after = idx + qualified_hello_tag_info.qualified_tag.len;

            if (after >= res.result.len) {
                continue;
            }

            switch (res.result[after]) {
                // if the char after is a whitespace or closing > or / we are good to go
                ' ', '\t', '\r', '\n', '>', '/' => break idx - 1,
                else => continue,
            }
        };

        const cap_buf = try allocator.dupe(
            u8,
            res.result[cap_start_index..qualified_hello_tag_info.end_index],
        );
        defer allocator.free(cap_buf);

        // netconf uses a super small search depth since we only need to find a 2 or 6 char delim,
        // but that can be problematic for the "open" (for in channel auth) as we can miss password
        // or passphrase prompts, so the "initial" depth is much deeper, then post in channel auth
        // we set it to a shallower search
        self.session.options.operation_max_search_depth = default_post_open_operation_max_search_depth;

        try self.processServerCapabilities(cap_buf);
        try self.determineVersion();
        try self.sendClientCapabilities(cap_buf);

        // on an open after a close shit could get weird, this ensures we are in a clean spot
        self.message_buf.clearRetainingCapacity();
        try self.session.installReadLoopCallback(
            .{
                .ctx = self,
                .f = Driver.processReadCallback,
            },
        );

        return res;
    }

    /// Close the netconf connection.
    pub fn close(
        self: *Driver,
        allocator: std.mem.Allocator,
        options: operation.CloseOptions,
    ) !*result.Result {
        self.log.info("netconf.Driver close requested", .{});
        self.log.debug(
            "netconf.Driver close: force '{any}'",
            .{options.force},
        );

        if (options.force or !self.session.isOpen()) {
            self.log.debug(
                "netconf.Driver close: skipping closeSession, " ++
                    "session never opened or force is true",
                .{},
            );

            try self.session.close();

            return self.newResult(allocator, "", operation.Kind.close);
        }

        const res = self.closeSession(
            allocator,
            .{
                .cancel = options.cancel,
            },
        ) catch |err| {
            switch (err) {
                // if we run into an EOF we basically failed successfully :)
                errors.ScrapliError.EOF => {
                    return self.newResult(allocator, "", operation.Kind.close);
                },
                else => {
                    return err;
                },
            }
        };
        errdefer res.deinit();

        try self.session.close();

        return res;
    }

    // junos rfc compliant (maybe others) namespaces hellos (really, everything) so we cant just
    // find index of hello. and we have additional complication of having possible ssh banner stuff
    // (because bin transport) etc, so we have a lil helper to look *backwards* (since thats easier
    // because we know for sure we already read up to the ]]>]]> delim) to find what the hello tag
    // should look like. with that info we can do all the cap parsing easily.
    fn findServerHelloQualifiedTag(
        buf: []const u8,
    ) ?struct {
        qualified_tag: []const u8,
        end_index: usize,
    } {
        const end_tag_idx = std.mem.findLast(u8, buf, "hello>") orelse return null;

        const last_tag_opening_idx = std.mem.findScalarLast(
            u8,
            buf[0..end_tag_idx],
            '<',
        ) orelse return null;

        if ((buf[last_tag_opening_idx + 1] != '/')) {
            return null;
        }

        return .{
            .qualified_tag = buf[last_tag_opening_idx + 2 .. end_tag_idx + "hello".len],
            .end_index = end_tag_idx + "hello>".len,
        };
    }

    fn receiveServerCapabilities(
        self: *Driver,
        allocator: std.mem.Allocator,
        options: operation.OpenOptions,
        start_timestamp: std.Io.Timestamp,
    ) ![]u8 {
        self.log.info("netconf.Driver receiveServerCapabilities requested", .{});

        var cap_buf: std.ArrayList(u8) = .empty;
        defer cap_buf.deinit(allocator);

        var read_cap_buf = try allocator.alloc(u8, 1_024);
        defer allocator.free(read_cap_buf);

        var cur_read_delay_ns: u64 = self.session.options.read_min_delay_ns;

        while (true) {
            try self.processCancelAndTimeout(start_timestamp, options.cancel);

            const n = try self.session.read(read_cap_buf);

            if (n == 0) {
                self.io.sleep(
                    .{
                        .nanoseconds = cur_read_delay_ns,
                    },
                    .awake,
                ) catch |err| {
                    self.log.warn(
                        "netconf.Driver receiveServerCapabilities: sleep error '{}', ignoring",
                        .{err},
                    );
                };

                cur_read_delay_ns = session.Session.getReadBackoff(
                    cur_read_delay_ns,
                    self.session.options.read_max_delay_ns,
                );

                continue;
            }

            try cap_buf.appendSlice(allocator, read_cap_buf[0..n]);

            // this is dark magic! "saturating subtraction"! til :D
            const tail = cap_buf.items[cap_buf.items.len -| (n + delimiter_version_1_0.len - 1)..];

            if (std.mem.find(
                u8,
                tail,
                delimiter_version_1_0,
            ) != null) {
                break;
            }
        }

        return try cap_buf.toOwnedSlice(allocator);
    }

    fn processServerCapabilities(
        self: *Driver,
        cap_buf: []const u8,
    ) !void {
        self.log.info("netconf.Driver processServerCapabilities requested", .{});

        var input_stream = std.Io.Reader.fixed(cap_buf);

        var streaming_reader: xml.Reader.Streaming = .init(
            self.allocator,
            &input_stream,
            .{},
        );
        defer streaming_reader.deinit();

        const xml_reader = &streaming_reader.interface;

        while (true) {
            const node = try xml_reader.read();

            switch (node) {
                .eof => break,
                .element_start => {
                    const element_name = xml_reader.elementNameNs();

                    if (std.mem.eql(u8, element_name.local, "session-id")) {
                        const inner_node = try xml_reader.read();
                        switch (inner_node) {
                            .text => {
                                const text_content = try xml_reader.text();
                                self.session_id = try std.fmt.parseInt(
                                    u64,
                                    text_content,
                                    10,
                                );
                            },
                            else => {},
                        }

                        continue;
                    } else if (!std.mem.eql(u8, element_name.local, "capability")) {
                        continue;
                    }

                    const raw = try self.allocator.dupe(
                        u8,
                        std.mem.trim(
                            u8,
                            try xml_reader.readElementText(),
                            " \t\r\n",
                        ),
                    );
                    errdefer self.allocator.free(raw);

                    var name: []const u8 = raw;

                    var revision: []const u8 = "";

                    if (std.mem.findScalar(u8, raw, '?')) |q| {
                        name = raw[0..q];

                        var params = std.mem.splitScalar(u8, raw[q + 1 ..], '&');

                        while (params.next()) |p| {
                            if (std.mem.startsWith(u8, p, "revision=")) {
                                revision = p["revision=".len..];
                            }
                        }
                    }

                    try self.server_capabilities.append(
                        self.allocator,
                        .{
                            .allocator = self.allocator,
                            .raw = raw,
                            .name = name,
                            .revision = revision,
                        },
                    );
                },
                else => {},
            }
        }
    }

    /// Check if the server has reported the given capability.
    pub fn hasCapability(
        self: *Driver,
        name: []const u8,
        revision: ?[]const u8,
    ) !bool {
        self.log.info("netconf.Driver hasCapability requested", .{});
        self.log.debug("netconf.Driver hasCapability: name '{s}'", .{name});

        for (self.server_capabilities.items) |cap| {
            if (!std.mem.eql(u8, name, cap.name)) {
                continue;
            }

            if (revision) |rev| {
                if (!std.mem.eql(u8, rev, cap.revision)) {
                    continue;
                }
            }

            return true;
        }

        return false;
    }

    /// returns the size of all capabilities joined on newlines. mostly/probably only for ffi
    /// callers.
    pub fn getCapabilitiesLen(
        self: *Driver,
    ) usize {
        var out_size: usize = 0;

        for (0.., self.server_capabilities.items) |idx, cap| {
            out_size += cap.raw.len;

            if (idx != self.server_capabilities.items.len - 1) {
                out_size += capability_join_delimiter.len;
            }
        }

        return out_size;
    }

    /// fills the given buf w/ the joined server capabilities. get buf size by calling
    /// `getCapabilitiesLen` first. like `getCapabilitiesLen` probably only for ffi callers.
    /// unsafe if you dont provide the correctly sized buf... again, probably should only ever
    /// be called py py/go ffi things that we know will do the right thing so its probably fine,
    /// but ya know... dont fuck it up!
    pub fn getCapabilitiesPreallocated(
        self: *Driver,
        out: []u8,
    ) void {
        var cur: usize = 0;

        for (0.., self.server_capabilities.items) |idx, cap| {
            @memcpy(out[cur..][0..cap.raw.len], cap.raw);
            cur += cap.raw.len;

            if (idx != self.server_capabilities.items.len - 1) {
                @memcpy(
                    out[cur..][0..capability_join_delimiter.len],
                    capability_join_delimiter,
                );

                cur += capability_join_delimiter.len;
            }
        }
    }

    fn determineVersion(
        self: *Driver,
    ) !void {
        self.log.info("netconf.Driver determineVersion requested", .{});

        const has_version_1_0 = try self.hasCapability(
            version_1_0_capability_name,
            null,
        );
        const has_version_1_1 = try self.hasCapability(
            version_1_1_capability_name,
            null,
        );

        if (has_version_1_1) {
            // we default to preferring 1.1
            self.negotiated_version = .version_1_1;
        } else if (has_version_1_0) {
            self.negotiated_version = .version_1_0;
        } else {
            // we literally did not get a capability for 1.0 or 1.1, something is
            // wrong, bail.
            const last_error = "netconf.Driver determineVersion: capabilities negotiation failed";

            self.last_error.set(last_error);

            return errors.wrapCriticalError(
                errors.ScrapliError.Driver,
                @src(),
                self.log,
                last_error,
                .{},
            );
        }

        const preferred_version = self.options.preferred_version orelse {
            // user doesnt care, use default
            return;
        };

        switch (preferred_version) {
            .version_1_0 => {
                if (has_version_1_0) {
                    self.negotiated_version = .version_1_0;

                    return;
                }
            },
            .version_1_1 => {
                if (has_version_1_1) {
                    self.negotiated_version = .version_1_1;

                    return;
                }
            },
        }

        const last_error = "netconf.Driver determineVersion: preferred capability unavailable";

        self.last_error.set(last_error);

        return errors.wrapCriticalError(
            errors.ScrapliError.Driver,
            @src(),
            self.log,
            last_error,
            .{},
        );
    }

    fn sendClientCapabilities(
        self: *Driver,
        cap_buf: []const u8,
    ) !void {
        self.log.info("netconf.Driver sendClientCapabilities requested", .{});

        var output: std.Io.Writer.Allocating = .init(self.allocator);
        defer output.deinit();

        var writer: xml.Writer = .init(
            self.allocator,
            &output.writer,
            .{
                .indent = "  ",
            },
        );
        defer writer.deinit();

        try writer.xmlDeclaration("UTF-8", null);
        try writer.elementStart("hello");
        try writer.bindNs("", base_capability_name);

        try writer.elementStart("capabilities");
        try writer.elementStart("capability");

        switch (self.negotiated_version) {
            .version_1_0 => {
                try writer.text(version_1_0_capability_name);
            },
            .version_1_1 => {
                try writer.text(version_1_1_capability_name);
            },
        }

        try writer.elementEnd();

        if (self.options.capabilities_callback) |cb_obj| {
            self.log.debug(
                "netconf.Driver sendClientCapabilities using user capabilities callback",
                .{},
            );

            switch (cb_obj) {
                .z => |cb| {
                    try writer.embed(
                        try cb(
                            self.server_capabilities,
                            self.negotiated_version,
                        ),
                    );
                },
                .ffi => |ffi_cb| {
                    var cap_buf_v = cap_buf;

                    const ffi_caps = ffi_cb.cb(ffi_cb.user_data, &cap_buf_v);

                    try writer.embed(ffi_caps.*);
                },
            }
        }

        try writer.elementEnd();
        try writer.elementEnd();
        try writer.eof();

        const caps = try self.allocator.print(
            "{s}{s}",
            .{
                output.written(),
                delimiter_version_1_0,
            },
        );
        defer self.allocator.free(caps);

        try self.session.writeAndReturn(caps, false);
    }

    fn processReadCallback(
        ctx: *anyopaque,
        buf: []const u8,
    ) !void {
        const self: *Driver = @ptrCast(@alignCast(ctx));

        const message_complete_delim = switch (self.negotiated_version) {
            .version_1_0 => delimiter_version_1_0,
            .version_1_1 => delimiter_version_1_1,
        };

        try self.message_buf.appendSlice(self.allocator, buf);

        const found = try Driver.processReadCallbackBufContainsCompleteDelim(
            buf.len,
            self.message_buf,
            message_complete_delim,
        );

        if (found) {
            self.log.info("netconf.Driver processReadCallback: found end of message", .{});

            switch (self.negotiated_version) {
                .version_1_0 => {
                    try self.processFoundMessageVersion1_0(self.message_buf.items);
                },
                .version_1_1 => {
                    const consumed = try self.processFoundMessageVersion1_1(self.message_buf.items);

                    if (consumed < self.message_buf.items.len) {
                        // a message is still arriving, drop what we stored and keep the rest for
                        //  the next read
                        self.message_buf.replaceRangeAssumeCapacity(0, consumed, &.{});

                        return;
                    }
                },
            }

            if (self.message_buf.capacity > self.session.options.scratch_retain_max) {
                self.message_buf.clearAndFree(self.allocator);

                try self.message_buf.ensureTotalCapacity(
                    self.allocator,
                    @intCast(self.session.options.scratch_retain_max),
                );
            } else {
                self.message_buf.clearRetainingCapacity();
            }
        }
    }

    fn processReadCallbackBufContainsCompleteDelim(
        read_n: usize,
        message_buf: std.ArrayList(u8),
        message_complete_delim: []const u8,
    ) !bool {
        var n = read_n;

        if (n < 10 and message_buf.items.len > 10) {
            // probably we are using the file/test transport, in which case we need to look back
            // further than our reads (which are always 1), either way this was a small read and
            // we want to ensure that when we look back for the prompt we are looking back far
            // enough to ensure we find it
            n = 10;
        }

        // here we will look through the last batch of the buffer backwards ignoring
        // whitespace (ascii.LF (line feed), ascii.CR (carriage return)) and checking if
        // the last chars of the buf are either nc1.0 or nc1.1 delimiter. we'll count each
        // non whitespace char we see, if/when we have seen as many chars as the delimiter
        // would be without seeing the delimiter itself we know this is not the end of a
        // message and we can break
        var seen_chars: usize = 0;
        var matched_chars: usize = 0;

        for (0..n) |forward_idx| {
            if (seen_chars > message_complete_delim.len) {
                break;
            }

            const reverse_idx = message_buf.items.len - forward_idx - 1;

            if (message_buf.items[reverse_idx] == ascii.control_chars.lf or
                message_buf.items[reverse_idx] == ascii.control_chars.cr)
            {
                continue;
            }

            seen_chars += 1;

            if (message_buf.items[reverse_idx] !=
                message_complete_delim[
                    message_complete_delim.len - matched_chars - 1
                ])
            {
                matched_chars = 0;

                continue;
            }

            matched_chars += 1;

            if (matched_chars == message_complete_delim.len) {
                return true;
            }
        }

        return false;
    }

    fn processFoundMessageIds(
        message_view: []const u8,
    ) !struct {
        found: bool = false,
        is_subscription_message: bool = false,
        is_notification_message: bool = false,
        found_id: usize = 0,
    } {
        const index_of_message_id = std.mem.find(
            u8,
            message_view,
            message_id_attribute_prefix,
        );

        const index_of_subscription_id = std.mem.find(
            u8,
            message_view,
            subscription_id_attribute_prefix,
        );

        const index_of_notification = std.mem.find(
            u8,
            message_view,
            notification_prefix,
        );

        if (index_of_message_id == null and
            index_of_subscription_id == null)
        {
            if (index_of_notification != null) {
                return .{
                    .found = true,
                    .is_notification_message = true,
                };
            }

            return .{};
        }

        var _start_index: usize = 0;
        if (index_of_message_id) |idx| {
            _start_index = idx + message_id_attribute_prefix.len;
        } else if (index_of_subscription_id) |idx| {
            _start_index = idx + subscription_id_attribute_prefix.len;
        }

        // max should be uint32, so 10 chars covers that
        var _idx: usize = 0;
        var _id_buf: [10]u8 = undefined;

        for (_start_index..@min(message_view.len, _start_index + 10)) |idx| {
            if (!std.ascii.isDigit(message_view[idx])) {
                break;
            }

            _id_buf[_idx] = message_view[idx];
            _idx += 1;
        }

        const _id = try std.fmt.parseInt(u64, _id_buf[0.._idx], 10);

        return .{
            .found = true,
            .is_subscription_message = index_of_subscription_id != null,
            .found_id = _id,
        };
    }

    fn storeMessageOrSubscription(
        self: *Driver,
        raw_buf: []const u8,
        processed_buf: []const u8,
    ) !void {
        errdefer self.allocator.free(raw_buf);
        errdefer self.allocator.free(processed_buf);

        const id_info = try Driver.processFoundMessageIds(processed_buf);

        if (!id_info.found) {
            self.log.warn(
                "netconf.Driver storeMessageOrSubscription: found message that had " ++
                    "neither message id or subscription id, ignoring",
                .{},
            );

            self.allocator.free(raw_buf);
            self.allocator.free(processed_buf);

            return;
        }

        if (id_info.is_subscription_message) {
            self.log.debug(
                "netconf.Driver storeMessageOrSubscription: storing subscription message " ++
                    "id {d}",
                .{id_info.found_id},
            );

            try self.subscriptions_lock.lock(self.io);
            defer self.subscriptions_lock.unlock(self.io);

            const ret = try self.subscriptions.getOrPut(id_info.found_id);
            if (!ret.found_existing) {
                ret.value_ptr.* = .empty;
            }

            try ret.value_ptr.*.append(self.allocator, processed_buf);

            // we ignore raw buf of subscriptions/notifications; freed only now, after the last
            // fallible operation, so the errdefer above cannot double free it
            self.allocator.free(raw_buf);
        } else if (id_info.is_notification_message) {
            self.log.debug(
                "netconf.Driver storeMessageOrSubscription: storing notification message",
                .{},
            );

            try self.notifications_lock.lock(self.io);
            defer self.notifications_lock.unlock(self.io);

            try self.notifications.append(self.allocator, processed_buf);

            // raw ignored for notifications; freed only now, after the last fallible operation,
            // so the errdefer above cannot double free it
            self.allocator.free(raw_buf);
        } else {
            self.log.debug(
                "netconf.Driver storeMessageOrSubscription: storing message, id {d}",
                .{id_info.found_id},
            );

            {
                try self.messages_lock.lock(self.io);
                defer self.messages_lock.unlock(self.io);

                // message id will be unique, clobber away
                try self.messages.put(id_info.found_id, [2][]const u8{ raw_buf, processed_buf });
            }

            self.message_ready_lock.lock(self.io) catch {
                // even if this somehow fails (it really shouldn't right?) the message is
                // stored and worst case we sleep the poll interval before we fetch it.
                return;
            };
            defer self.message_ready_lock.unlock(self.io);

            self.message_ready_condition.signal(self.io);
        }
    }

    fn processFoundMessageVersion1_0(
        self: *Driver,
        buf: []const u8,
    ) !void {
        var message_start_idx: usize = 0;

        while (std.mem.find(
            u8,
            buf[message_start_idx..],
            delimiter_version_1_0,
        )) |relative_delimiter_index| {
            const delimiter_index = message_start_idx + relative_delimiter_index;
            const delimiter_end_index = delimiter_index + delimiter_version_1_0.len;

            const message_view = buf[message_start_idx..delimiter_index];

            const owned_raw = try self.allocator.dupe(
                u8,
                buf[message_start_idx..delimiter_end_index],
            );

            const owned_parsed = self.allocator.dupe(u8, message_view) catch |err| {
                self.allocator.free(owned_raw);

                return err;
            };

            try self.storeMessageOrSubscription(owned_raw, owned_parsed);

            message_start_idx = @min(delimiter_end_index + 1, buf.len);
        }
    }

    /// returns how many bytes were consumed as complete message(s), remaining can keep being used.
    fn processFoundMessageVersion1_1(
        self: *Driver,
        buf: []const u8,
    ) !usize {
        try self.parsed_scratch.reset(
            self.allocator,
            self.session.options.scratch_retain_max,
        );

        var consumed_total: usize = 0;

        while (consumed_total < buf.len) {
            switch (try self.processSingleFoundMessageVersion1_1(buf[consumed_total..])) {
                .consumed => |n| consumed_total += n,
                .trash => return buf.len,
                .incomplete => {
                    // only whitespace left means we are done.
                    for (buf[consumed_total..]) |c| {
                        if (!std.ascii.isWhitespace(c)) {
                            return consumed_total;
                        }
                    }

                    return buf.len;
                },
            }
        }

        return consumed_total;
    }

    /// Parses a single chunked framing (rfc6242) message from the front of buf, storing it via
    /// storeMessageOrSubscription when its end of message marker (##) is reached. Returns the
    /// number of bytes consumed so the caller can continue with the rest of the buf, or incomplete
    /// if we need to keep reading (if we accidentally entered here w/out the full output), or trash
    /// if we need to just bin some trailing junk.
    fn processSingleFoundMessageVersion1_1(
        self: *Driver,
        buf: []const u8,
    ) !ParseMessageVersion1_1Result {
        const truncated_error = "netconf.Driver processFoundMessageVersion1_1: failed " ++
            "parsing netconf message, message truncated";

        try self.parsed_scratch.reset(
            self.allocator,
            self.session.options.scratch_retain_max,
        );

        // everything in buf that is *not* chunk content (leading whitespace, chunk size
        // markers, the end of message marker) is framing -- which gets written into the "journal"
        // of the raw bits so it can be reconstructed later if users want. removed_start tracks the
        // start of the current run of framing stuff
        var removed_start: usize = 0;

        var iter_idx: usize = 0;

        while (iter_idx < buf.len) {
            if (std.ascii.isWhitespace(buf[iter_idx])) {
                iter_idx += 1;

                continue;
            }

            if (buf[iter_idx] != ascii.control_chars.hash_char) {
                // we *must* have found a hash indicating a chunk size, but we didn't --
                // something is wrong and/or we have trailing data like "Connection closed"
                // kind of stuff
                return .trash;
            }

            iter_idx += 1;

            if (iter_idx >= buf.len) {
                // bare hash truncated at the end of the buffer, prolly need to keep consuming
                return .incomplete;
            }

            if (buf[iter_idx] == ascii.control_chars.hash_char) {
                // now we've found two consecutive hash signs, indicating end of message --
                // stuff this into the raw "journal" then dump the processed/raw into the message
                // map for users to get them later
                try self.parsed_scratch.appendRaw(
                    self.allocator,
                    buf[removed_start..iter_idx],
                );

                const owned = try self.parsed_scratch.dupeOwnedSlices(self.allocator);

                try self.storeMessageOrSubscription(owned[0], owned[1]);

                return .{
                    .consumed = iter_idx + 1,
                };
            }

            // https://datatracker.ietf.org/doc/html/rfc6242#section-4.2 max chunk size is
            // 4294967295 so for us that is a max of 10 chars that the chunk size could be
            // when we are parsing it out of raw bytes
            const max_digits = @min(10, buf.len - iter_idx);

            var digit_count: usize = 0;

            while (digit_count < max_digits and
                std.ascii.isDigit(buf[iter_idx + digit_count]))
            {
                digit_count += 1;
            }

            if (digit_count == 0 or iter_idx + digit_count >= buf.len) {
                self.last_error.set(truncated_error);

                return errors.wrapCriticalError(
                    errors.ScrapliError.Driver,
                    @src(),
                    self.log,
                    truncated_error,
                    .{},
                );
            }

            var chunk_size: usize = 0;

            for (buf[iter_idx .. iter_idx + digit_count]) |digit| {
                chunk_size = chunk_size * 10 + (digit - '0');
            }

            self.log.debug(
                "netconf.Driver processFoundMessageVersion1_1: found message chunk " ++
                    "of size {d}",
                .{chunk_size},
            );

            if (chunk_size == 0) {
                const last_error = "netconf.Driver processFoundMessageVersion1_1: failed " ++
                    "parsing netconf message, found chunk size of zero";

                self.last_error.set(last_error);

                return errors.wrapCriticalError(
                    errors.ScrapliError.Driver,
                    @src(),
                    self.log,
                    last_error,
                    .{},
                );
            }

            // move past the chunk size marker, then consume cr/lf before the actual chunk
            // content (whitespace like an actual space is valid *within* chunks!) --
            // bounded, since a truncated buffer can end mid newline run
            iter_idx += digit_count;

            while (iter_idx < buf.len and
                (buf[iter_idx] == ascii.control_chars.cr or
                    buf[iter_idx] == ascii.control_chars.lf))
            {
                iter_idx += 1;
            }

            if (iter_idx + chunk_size >= buf.len) {
                self.log.debug(
                    "netconf.Driver processFoundMessageVersion1_1 incomplete read",
                    .{},
                );

                return .incomplete;
            }

            // the framing run (whitespace/hash/size/newlines) between the previous chunk
            // (or message start) and this chunk's content
            try self.parsed_scratch.appendRaw(
                self.allocator,
                buf[removed_start..iter_idx],
            );

            try self.parsed_scratch.appendProcessed(
                self.allocator,
                buf[iter_idx .. iter_idx + chunk_size],
            );

            // finally increment iter_idx past this chunk
            iter_idx += chunk_size;
            removed_start = iter_idx;
        }

        // ran out of buffer without seeing the ## end of message marker
        return .incomplete;
    }

    /// Fetch a subscription message by ID. Caller owns returned memory -- w/ the allocator the
    /// netconf object was created with!
    pub fn getSubscriptionMessages(
        self: *Driver,
        id: u64,
    ) ![][]const u8 {
        try self.subscriptions_lock.lock(self.io);
        defer self.subscriptions_lock.unlock(self.io);

        if (!self.subscriptions.contains(id)) {
            return &[_][]const u8{};
        }

        // we know key is present since we already checked
        var ret = self.subscriptions.fetchRemove(id);
        return ret.?.value.toOwnedSlice(self.allocator);
    }

    /// Fetch any stored notification messages. Caller owns returned memory -- w/ the allocator the
    /// netconf object was created with!
    pub fn getNotificationMessages(
        self: *Driver,
    ) ![][]const u8 {
        try self.notifications_lock.lock(self.io);
        defer self.notifications_lock.unlock(self.io);

        return self.notifications.toOwnedSlice(self.allocator);
    }

    fn processCancelAndTimeout(
        self: *Driver,
        start_timestamp: std.Io.Timestamp,
        cancel: ?*bool,
    ) !void {
        if (cancellation.cancelled(cancel)) {
            const last_error = "netconf.Driver processCancelAndTimeout: operation cancelled";

            self.last_error.set(last_error);

            return errors.wrapCriticalError(
                errors.ScrapliError.Cancelled,
                @src(),
                self.log,
                last_error,
                .{},
            );
        }

        // if timeout is 0 we dont timeout -- we do this to let users 1) disable it but also
        // 2) to let the ffi layer via (go) context control it for example
        if (self.session.options.operation_timeout_ns != 0) {
            const ns_since_start = start_timestamp.untilNow(self.io, .awake).nanoseconds;

            if (ns_since_start > self.session.options.operation_timeout_ns) {
                const ns_exceeded_by = ns_since_start - self.session.options.operation_timeout_ns;

                self.last_error.set(
                    "netconf.Driver processCancelAndTimeout: operation timeout exceeded",
                );

                return errors.wrapCriticalError(
                    errors.ScrapliError.TimeoutExceeded,
                    @src(),
                    self.log,
                    "netconf.Driver processCancelAndTimeout: operation timeout exceeded. " ++
                        "{d}ns since start, {d}ns timeout, {d}ns over timeout",
                    .{
                        ns_since_start,
                        self.session.options.operation_timeout_ns,
                        ns_exceeded_by,
                    },
                );
            }
        }
    }

    fn rpcStart(
        writer: *xml.Writer,
    ) !void {
        try writer.elementStart("rpc");
        try writer.bindNs("", base_capability_name);
    }

    /// Returns true if the root element of the payload is in the valid tag names list. For example
    /// `config` or `url` element -- the two elements rfc 6241 permits in edit-config (and rfc
    /// 8526 in edit-data). When true the user has upplied the wrapper element themselves and the
    /// payload is embedded as-is rather than being wrapped in a generated `<config>` element.
    fn findRootElement(
        payload: []const u8,
        options: struct {
            valid_tag_names: []const []const u8,
            want_namespaced_tag: bool = false,
        },
    ) ?[]const u8 {
        var rest = std.mem.trimStart(u8, payload, &std.ascii.whitespace);

        // skip declaration / processing instructions or comments
        while (true) {
            if (std.mem.startsWith(u8, rest, "<?")) {
                const end = std.mem.find(u8, rest, "?>") orelse return null;

                rest = rest[end + 2 ..];
            } else if (std.mem.startsWith(u8, rest, "<!--")) {
                const end = std.mem.find(u8, rest, "-->") orelse return null;

                rest = rest[end + 3 ..];
            } else {
                break;
            }

            rest = std.mem.trimStart(u8, rest, &std.ascii.whitespace);
        }

        if (!std.mem.startsWith(u8, rest, "<")) {
            return null;
        }

        rest = rest[1..];

        const name_end = std.mem.findAny(u8, rest, " \t\r\n>/") orelse rest.len;

        var name = rest[0..name_end];
        const namespaced_name = rest[0..name_end];

        if (std.mem.lastIndexOfScalar(u8, name, ':')) |idx| {
            name = name[idx + 1 ..];
        }

        for (options.valid_tag_names) |valid_tag_name| {
            if (std.mem.eql(u8, name, valid_tag_name)) {
                if (options.want_namespaced_tag) {
                    return namespaced_name;
                }

                return name;
            }
        }

        return null;
    }

    fn addFilterElem(
        writer: *xml.Writer,
        filter: []const u8,
        filter_type: operation.FilterType,
        filter_namespace_prefix: ?[]const u8,
        filter_namespace: ?[]const u8,
    ) !void {
        try writer.elementStartNs(base_capability_name, "filter");
        try writer.attribute("type", @tagName(filter_type));

        if (filter_namespace) |ns| {
            if (ns.len > 0) {
                try writer.bindNs(
                    filter_namespace_prefix orelse "",
                    ns,
                );
            }
        }

        if (filter_type == operation.FilterType.xpath) {
            try writer.attribute("select", filter);
        } else {
            // we need to load the user's provided filter as an object so we can stuff it into
            // our rpc, mercifully zig-xml is dope and has this where we can just embed what they
            // give us directly. they do have to provide valid xml, but... ya know, the rest is not
            // our problem!
            try writer.embed(filter);
        }

        // finally close out the filter tag
        try writer.elementEnd();
    }

    // for at least get-data rpc that expects subtree-filter / xpath-filter tags rather than the
    // "traditional" filter tag
    fn addFilterElemExplicitTag(
        writer: *xml.Writer,
        filter: []const u8,
        filter_type: operation.FilterType,
        filter_namespace_prefix: ?[]const u8,
        filter_namespace: ?[]const u8,
    ) !void {
        if (filter_type == operation.FilterType.subtree) {
            try writer.elementStartNs(base_capability_name, "subtree-filter");

            if (filter_namespace) |ns| {
                if (ns.len > 0) {
                    try writer.bindNs(
                        filter_namespace_prefix orelse "",
                        ns,
                    );
                }
            }
        } else {
            try writer.elementStartNs(base_capability_name, "xpath-filter");

            if (filter_namespace) |ns| {
                if (ns.len > 0) {
                    try writer.bindNs(
                        filter_namespace_prefix orelse "",
                        ns,
                    );
                }
            }
        }

        // with either "outer" tag opened, we can write the filter
        try writer.embed(filter);

        // finally close out the filter tag
        try writer.elementEnd();
    }
    fn addTargetElem(
        writer: *xml.Writer,
        target: []const u8,
    ) !void {
        try writer.elementStartNs(base_capability_name, "target");
        try writer.elementStartNs(base_capability_name, target);
        try writer.elementEnd();
        try writer.elementEnd();
    }

    fn addSourceElem(
        writer: *xml.Writer,
        source: []const u8,
    ) !void {
        try writer.elementStartNs(base_capability_name, "source");
        try writer.elementStartNs(base_capability_name, source);
        try writer.elementEnd();
        try writer.elementEnd();
    }

    fn addDefaultsElem(
        writer: *xml.Writer,
        default_type: operation.DefaultsType,
    ) !void {
        try writer.elementStart("with-defaults");
        try writer.bindNs(
            "",
            with_defaults_namespace,
        );
        try writer.text(default_type.toString());

        // finally close out the with-defaults tag
        try writer.elementEnd();
    }

    fn finalizeElem(
        self: *Driver,
        allocator: std.mem.Allocator,
        elem_conent: []const u8,
    ) ![]const u8 {
        if (self.negotiated_version == .version_1_0) {
            return allocator.print(
                "{s}\n{s}",
                .{ elem_conent, delimiter_version_1_0 },
            );
        } else {
            return allocator.print(
                "#{d}\n{s}\n{s}",
                .{ elem_conent.len, elem_conent, delimiter_version_1_1 },
            );
        }
    }

    fn buildRawRpcElement(
        self: *Driver,
        allocator: std.mem.Allocator,
        options: operation.RawRpcOptions,
    ) ![]const u8 {
        var message_id_buf: [20]u8 = undefined;

        var output: std.Io.Writer.Allocating = .init(self.allocator);
        defer output.deinit();

        var writer: xml.Writer = .init(
            self.allocator,
            &output.writer,
            .{ .indent = "" },
        );
        defer writer.deinit();

        try writer.xmlDeclaration("UTF-8", null);

        if (options.base_namespace_prefix) |prefix| {
            try writer.bindNs(
                prefix,
                base_capability_name,
            );
            try writer.elementStartNs(base_capability_name, "rpc");
        } else {
            try Driver.rpcStart(&writer);
        }

        try writer.attribute(
            "message-id",
            try std.mem.print(
                &message_id_buf,
                "{}",
                .{self.message_id},
            ),
        );

        if (options.extra_namespaces) |extra_namespaces| {
            for (extra_namespaces) |namespace| {
                try writer.bindNs(namespace[0], namespace[1]);
            }
        }

        try writer.embed(options.payload);
        try writer.elementEnd();
        try writer.eof();

        return self.finalizeElem(allocator, output.written());
    }

    /// Execute a "raw" rpc -- meaning execute any arbitrary rpc that libscrapli doesn't natively
    /// support.
    pub fn rawRpc(
        self: *Driver,
        allocator: std.mem.Allocator,
        options: operation.RawRpcOptions,
    ) !*result.Result {
        return self.dispatchRpc(
            allocator,
            operation.RpcOptions{
                .raw_rpc = options,
            },
        );
    }

    fn buildGetConfigElem(
        self: *Driver,
        allocator: std.mem.Allocator,
        options: operation.GetConfigOptions,
    ) ![]const u8 {
        var message_id_buf: [20]u8 = undefined;

        var output: std.Io.Writer.Allocating = .init(self.allocator);
        defer output.deinit();

        var writer: xml.Writer = .init(self.allocator, &output.writer, .{ .indent = "" });
        defer writer.deinit();

        try writer.xmlDeclaration("UTF-8", null);
        try Driver.rpcStart(&writer);
        try writer.attribute(
            "message-id",
            try std.mem.print(
                &message_id_buf,
                "{}",
                .{self.message_id},
            ),
        );

        try writer.elementStartNs(base_capability_name, "get-config");
        try Driver.addSourceElem(&writer, @tagName(options.source));

        if (options.filter) |filter| {
            if (filter.len > 0) {
                try Driver.addFilterElem(
                    &writer,
                    filter,
                    options.filter_type,
                    options.filter_namespace_prefix,
                    options.filter_namespace,
                );
            }
        }

        if (options.defaults_type) |defaults_type| {
            try Driver.addDefaultsElem(
                &writer,
                defaults_type,
            );
        }

        try writer.elementEnd();
        try writer.elementEnd();
        try writer.eof();

        return self.finalizeElem(allocator, output.written());
    }

    /// Execute a GetConfig rpc.
    pub fn getConfig(
        self: *Driver,
        allocator: std.mem.Allocator,
        options: operation.GetConfigOptions,
    ) !*result.Result {
        return self.dispatchRpc(
            allocator,
            operation.RpcOptions{
                .get_config = options,
            },
        );
    }

    fn buildEditConfigElem(
        self: *Driver,
        allocator: std.mem.Allocator,
        options: operation.EditConfigOptions,
    ) ![]const u8 {
        var message_id_buf: [20]u8 = undefined;

        var output: std.Io.Writer.Allocating = .init(self.allocator);
        defer output.deinit();

        var writer: xml.Writer = .init(self.allocator, &output.writer, .{ .indent = "" });
        defer writer.deinit();

        try writer.xmlDeclaration("UTF-8", null);
        try Driver.rpcStart(&writer);
        try writer.attribute(
            "message-id",
            try std.mem.print(
                &message_id_buf,
                "{}",
                .{self.message_id},
            ),
        );

        try writer.elementStartNs(base_capability_name, "edit-config");

        try Driver.addTargetElem(&writer, @tagName(options.target));

        if (options.default_operation) |default_operation| {
            try writer.elementStartNs(base_capability_name, "default-operation");
            try writer.text(@tagName(default_operation));
            try writer.elementEnd();
        }

        if (options.test_option) |test_option| {
            try writer.elementStartNs(base_capability_name, "test-option");
            try writer.text(test_option.toString());
            try writer.elementEnd();
        }

        if (options.error_option) |error_option| {
            try writer.elementStartNs(base_capability_name, "error-option");
            try writer.text(error_option.toString());
            try writer.elementEnd();
        }

        if (Driver.findRootElement(
            options.config,
            .{
                .valid_tag_names = &.{
                    "config",
                    "url",
                },
            },
        ) != null) {
            try writer.embed(options.config);
        } else {
            try writer.elementStartNs(base_capability_name, "config");
            try writer.embed(options.config);
            try writer.elementEnd();
        }

        try writer.elementEnd();
        try writer.elementEnd();
        try writer.eof();

        return self.finalizeElem(allocator, output.written());
    }

    /// Execute an EditConfig rpc.
    /// Note: options.config may include the actual "<config></config>" tags or only the content
    /// that should be placed inside the config tags. See `Driver.payloadHasRootWrapper` for
    /// context.
    pub fn editConfig(
        self: *Driver,
        allocator: std.mem.Allocator,
        options: operation.EditConfigOptions,
    ) !*result.Result {
        return self.dispatchRpc(
            allocator,
            operation.RpcOptions{
                .edit_config = options,
            },
        );
    }

    fn buildCopyConfigElem(
        self: *Driver,
        allocator: std.mem.Allocator,
        options: operation.CopyConfigOptions,
    ) ![]const u8 {
        var message_id_buf: [20]u8 = undefined;

        var output: std.Io.Writer.Allocating = .init(self.allocator);
        defer output.deinit();

        var writer: xml.Writer = .init(self.allocator, &output.writer, .{ .indent = "" });
        defer writer.deinit();

        try writer.xmlDeclaration("UTF-8", null);
        try Driver.rpcStart(&writer);
        try writer.attribute(
            "message-id",
            try std.mem.print(
                &message_id_buf,
                "{}",
                .{self.message_id},
            ),
        );
        try writer.elementStartNs(base_capability_name, "copy-config");

        try Driver.addSourceElem(&writer, @tagName(options.source));
        try Driver.addTargetElem(&writer, @tagName(options.target));

        try writer.elementEnd();
        try writer.elementEnd();
        try writer.eof();

        return self.finalizeElem(allocator, output.written());
    }

    /// Execute a CopyConfig rpc.
    pub fn copyConfig(
        self: *Driver,
        allocator: std.mem.Allocator,
        options: operation.CopyConfigOptions,
    ) !*result.Result {
        return self.dispatchRpc(
            allocator,
            operation.RpcOptions{
                .copy_config = options,
            },
        );
    }

    fn buildDeleteConfigElem(
        self: *Driver,
        allocator: std.mem.Allocator,
        options: operation.DeleteConfigOptions,
    ) ![]const u8 {
        var message_id_buf: [20]u8 = undefined;

        var output: std.Io.Writer.Allocating = .init(self.allocator);
        defer output.deinit();

        var writer: xml.Writer = .init(self.allocator, &output.writer, .{ .indent = "" });
        defer writer.deinit();

        try writer.xmlDeclaration("UTF-8", null);
        try Driver.rpcStart(&writer);
        try writer.attribute(
            "message-id",
            try std.mem.print(
                &message_id_buf,
                "{}",
                .{self.message_id},
            ),
        );
        try writer.elementStartNs(base_capability_name, "delete-config");

        try Driver.addTargetElem(&writer, @tagName(options.target));

        try writer.elementEnd();
        try writer.elementEnd();
        try writer.eof();

        return self.finalizeElem(allocator, output.written());
    }

    /// Execute a DeleteConfig rpc.
    pub fn deleteConfig(
        self: *Driver,
        allocator: std.mem.Allocator,
        options: operation.DeleteConfigOptions,
    ) !*result.Result {
        return self.dispatchRpc(
            allocator,
            operation.RpcOptions{
                .delete_config = options,
            },
        );
    }

    fn buildLockElem(
        self: *Driver,
        allocator: std.mem.Allocator,
        options: operation.LockUnlockOptions,
    ) ![]const u8 {
        var message_id_buf: [20]u8 = undefined;

        var output: std.Io.Writer.Allocating = .init(self.allocator);
        defer output.deinit();

        var writer: xml.Writer = .init(self.allocator, &output.writer, .{ .indent = "" });
        defer writer.deinit();

        try writer.xmlDeclaration("UTF-8", null);
        try Driver.rpcStart(&writer);
        try writer.attribute(
            "message-id",
            try std.mem.print(
                &message_id_buf,
                "{}",
                .{self.message_id},
            ),
        );
        try writer.elementStartNs(base_capability_name, "lock");

        try Driver.addTargetElem(&writer, @tagName(options.target));

        try writer.elementEnd();
        try writer.elementEnd();
        try writer.eof();

        return self.finalizeElem(allocator, output.written());
    }

    /// Execute a Lock rpc.
    pub fn lock(
        self: *Driver,
        allocator: std.mem.Allocator,
        options: operation.LockUnlockOptions,
    ) !*result.Result {
        return self.dispatchRpc(
            allocator,
            operation.RpcOptions{
                .lock = options,
            },
        );
    }

    fn buildUnlockElem(
        self: *Driver,
        allocator: std.mem.Allocator,
        options: operation.LockUnlockOptions,
    ) ![]const u8 {
        var message_id_buf: [20]u8 = undefined;

        var output: std.Io.Writer.Allocating = .init(self.allocator);
        defer output.deinit();

        var writer: xml.Writer = .init(self.allocator, &output.writer, .{ .indent = "" });
        defer writer.deinit();

        try writer.xmlDeclaration("UTF-8", null);
        try Driver.rpcStart(&writer);
        try writer.attribute(
            "message-id",
            try std.mem.print(
                &message_id_buf,
                "{}",
                .{self.message_id},
            ),
        );
        try writer.elementStartNs(base_capability_name, "unlock");

        try Driver.addTargetElem(&writer, @tagName(options.target));

        try writer.elementEnd();
        try writer.elementEnd();
        try writer.eof();

        return self.finalizeElem(allocator, output.written());
    }

    /// Execute an Unlock rpc.
    pub fn unlock(
        self: *Driver,
        allocator: std.mem.Allocator,
        options: operation.LockUnlockOptions,
    ) !*result.Result {
        return self.dispatchRpc(
            allocator,
            operation.RpcOptions{
                .unlock = options,
            },
        );
    }

    fn buildGetElem(
        self: *Driver,
        allocator: std.mem.Allocator,
        options: operation.GetOptions,
    ) ![]const u8 {
        var message_id_buf: [20]u8 = undefined;

        var output: std.Io.Writer.Allocating = .init(self.allocator);
        defer output.deinit();

        var writer: xml.Writer = .init(self.allocator, &output.writer, .{ .indent = "" });
        defer writer.deinit();

        try writer.xmlDeclaration("UTF-8", null);
        try Driver.rpcStart(&writer);
        try writer.attribute(
            "message-id",
            try std.mem.print(
                &message_id_buf,
                "{}",
                .{self.message_id},
            ),
        );
        try writer.elementStartNs(base_capability_name, "get");

        if (options.filter) |filter| {
            if (filter.len > 0) {
                try Driver.addFilterElem(
                    &writer,
                    filter,
                    options.filter_type,
                    options.filter_namespace_prefix,
                    options.filter_namespace,
                );
            }
        }

        try writer.elementEnd();

        if (options.defaults_type) |defaults_type| {
            try Driver.addDefaultsElem(
                &writer,
                defaults_type,
            );
        }

        try writer.elementEnd();
        try writer.eof();

        return self.finalizeElem(allocator, output.written());
    }

    /// Execute a Get rpc.
    pub fn get(
        self: *Driver,
        allocator: std.mem.Allocator,
        options: operation.GetOptions,
    ) !*result.Result {
        return self.dispatchRpc(
            allocator,
            operation.RpcOptions{
                .get = options,
            },
        );
    }

    fn buildCloseSessionElem(
        self: *Driver,
        allocator: std.mem.Allocator,
        options: operation.CloseSessionOptions,
    ) ![]const u8 {
        _ = options;

        var message_id_buf: [20]u8 = undefined;

        var output: std.Io.Writer.Allocating = .init(self.allocator);
        defer output.deinit();

        var writer: xml.Writer = .init(self.allocator, &output.writer, .{ .indent = "" });
        defer writer.deinit();

        try writer.xmlDeclaration("UTF-8", null);
        try Driver.rpcStart(&writer);
        try writer.attribute(
            "message-id",
            try std.mem.print(
                &message_id_buf,
                "{}",
                .{self.message_id},
            ),
        );
        try writer.elementStartNs(base_capability_name, "close-session");
        try writer.elementEnd();
        try writer.elementEnd();
        try writer.eof();

        return self.finalizeElem(allocator, output.written());
    }

    /// Execute a CloseSession rpc.
    pub fn closeSession(
        self: *Driver,
        allocator: std.mem.Allocator,
        options: operation.CloseSessionOptions,
    ) !*result.Result {
        return self.dispatchRpc(
            allocator,
            operation.RpcOptions{
                .close_session = options,
            },
        ) catch |err| {
            switch (err) {
                error.EOF, errors.ScrapliError.Transport, errors.ScrapliError.Driver => {
                    // we may read an EOF and miss the reply when using ssh2 transport (due i think
                    // in part or whole to being in non blocking mode). so... we lie. if we hit eof
                    // *or* a parsing error (which can happen when we only read part of the close
                    // reply from the server), we did indeed close the session... good enough...
                    // format up and send an appropriate response, allocate it and everything so
                    // normal deinit flow is as expected
                    const res = try self.newResult(
                        allocator,
                        "",
                        operation.Kind.close,
                    );

                    try res.record(
                        [2][]const u8{
                            // an "empty" raw means no diff from the processed, which in this case
                            // obv is true since we know we made a nice message to return
                            try allocator.dupe(u8, ""),
                            try allocator.print(
                                \\<rpc-reply xmlns="urn:ietf:params:xml:ns:netconf:base:1.0" message-id="{d}"><ok/></rpc-reply>
                            ,
                                .{self.message_id - 1},
                            ),
                        },
                    );

                    return res;
                },
                else => {
                    return err;
                },
            }
        };
    }

    fn buildKillSessionElem(
        self: *Driver,
        allocator: std.mem.Allocator,
        options: operation.KillSessionOptions,
    ) ![]const u8 {
        var message_id_buf: [20]u8 = undefined;

        var output: std.Io.Writer.Allocating = .init(self.allocator);
        defer output.deinit();

        var writer: xml.Writer = .init(self.allocator, &output.writer, .{ .indent = "" });
        defer writer.deinit();

        try writer.xmlDeclaration("UTF-8", null);
        try Driver.rpcStart(&writer);
        try writer.attribute(
            "message-id",
            try std.mem.print(
                &message_id_buf,
                "{}",
                .{self.message_id},
            ),
        );
        try writer.elementStartNs(base_capability_name, "kill-session");

        try writer.elementStartNs(base_capability_name, "session-id");

        // see also getMessageId, same situation
        var session_id_buf: [20]u8 = undefined;
        try writer.text(try std.mem.print(
            &session_id_buf,
            "{}",
            .{options.session_id},
        ));
        try writer.elementEnd();

        try writer.elementEnd();
        try writer.elementEnd();
        try writer.eof();

        return self.finalizeElem(allocator, output.written());
    }

    /// Execute a KillSession rpc.
    pub fn killSession(
        self: *Driver,
        allocator: std.mem.Allocator,
        options: operation.KillSessionOptions,
    ) !*result.Result {
        return self.dispatchRpc(
            allocator,
            operation.RpcOptions{
                .kill_session = options,
            },
        );
    }

    fn buildCommitElem(
        self: *Driver,
        allocator: std.mem.Allocator,
        options: operation.CommitOptions,
    ) ![]const u8 {
        _ = options;

        var message_id_buf: [20]u8 = undefined;

        var output: std.Io.Writer.Allocating = .init(self.allocator);
        defer output.deinit();

        var writer: xml.Writer = .init(self.allocator, &output.writer, .{ .indent = "" });
        defer writer.deinit();

        try writer.xmlDeclaration("UTF-8", null);
        try Driver.rpcStart(&writer);
        try writer.attribute(
            "message-id",
            try std.mem.print(
                &message_id_buf,
                "{}",
                .{self.message_id},
            ),
        );
        try writer.elementStartNs(base_capability_name, "commit");
        try writer.elementEnd();
        try writer.elementEnd();
        try writer.eof();

        return self.finalizeElem(allocator, output.written());
    }

    /// Execute a Commit rpc.
    pub fn commit(
        self: *Driver,
        allocator: std.mem.Allocator,
        options: operation.CommitOptions,
    ) !*result.Result {
        return self.dispatchRpc(
            allocator,
            operation.RpcOptions{
                .commit = options,
            },
        );
    }

    fn buildDiscardElem(
        self: *Driver,
        allocator: std.mem.Allocator,
        options: operation.DiscardOptions,
    ) ![]const u8 {
        _ = options;

        var message_id_buf: [20]u8 = undefined;

        var output: std.Io.Writer.Allocating = .init(self.allocator);
        defer output.deinit();

        var writer: xml.Writer = .init(self.allocator, &output.writer, .{ .indent = "" });
        defer writer.deinit();

        try writer.xmlDeclaration("UTF-8", null);
        try Driver.rpcStart(&writer);
        try writer.attribute(
            "message-id",
            try std.mem.print(
                &message_id_buf,
                "{}",
                .{self.message_id},
            ),
        );
        try writer.elementStartNs(base_capability_name, "discard-changes");
        try writer.elementEnd();
        try writer.elementEnd();
        try writer.eof();

        return self.finalizeElem(allocator, output.written());
    }

    /// Execute a Discard rpc.
    pub fn discard(
        self: *Driver,
        allocator: std.mem.Allocator,
        options: operation.DiscardOptions,
    ) !*result.Result {
        return self.dispatchRpc(
            allocator,
            operation.RpcOptions{
                .discard = options,
            },
        );
    }

    fn buildCancelCommitElem(
        self: *Driver,
        allocator: std.mem.Allocator,
        options: operation.CancelCommitOptions,
    ) ![]const u8 {
        var message_id_buf: [20]u8 = undefined;

        var output: std.Io.Writer.Allocating = .init(self.allocator);
        defer output.deinit();

        var writer: xml.Writer = .init(self.allocator, &output.writer, .{ .indent = "" });
        defer writer.deinit();

        try writer.xmlDeclaration("UTF-8", null);
        try Driver.rpcStart(&writer);
        try writer.attribute(
            "message-id",
            try std.mem.print(
                &message_id_buf,
                "{}",
                .{self.message_id},
            ),
        );

        try writer.elementStartNs(base_capability_name, "cancel-commit");

        if (options.persist_id) |persist_id| {
            try writer.elementStartNs(base_capability_name, "persist-id");
            try writer.text(persist_id);
            try writer.elementEnd();
        }

        try writer.elementEnd();
        try writer.elementEnd();
        try writer.eof();

        return self.finalizeElem(allocator, output.written());
    }

    /// Execute a CancelCommit rpc.
    pub fn cancelCommit(
        self: *Driver,
        allocator: std.mem.Allocator,
        options: operation.CancelCommitOptions,
    ) !*result.Result {
        return self.dispatchRpc(
            allocator,
            operation.RpcOptions{
                .cancel_commit = options,
            },
        );
    }

    fn buildValidateElem(
        self: *Driver,
        allocator: std.mem.Allocator,
        options: operation.ValidateOptions,
    ) ![]const u8 {
        var message_id_buf: [20]u8 = undefined;

        var output: std.Io.Writer.Allocating = .init(self.allocator);
        defer output.deinit();

        var writer: xml.Writer = .init(self.allocator, &output.writer, .{ .indent = "" });
        defer writer.deinit();

        try writer.xmlDeclaration("UTF-8", null);
        try Driver.rpcStart(&writer);
        try writer.attribute(
            "message-id",
            try std.mem.print(
                &message_id_buf,
                "{}",
                .{self.message_id},
            ),
        );

        // validate is a base netconf operation, so it inherits the base namespace from the rpc
        try writer.elementStart("validate");

        try Driver.addSourceElem(&writer, @tagName(options.source));

        try writer.elementEnd();
        try writer.elementEnd();
        try writer.eof();

        return self.finalizeElem(allocator, output.written());
    }

    /// Execute a Validate rpc.
    pub fn validate(
        self: *Driver,
        allocator: std.mem.Allocator,
        options: operation.ValidateOptions,
    ) !*result.Result {
        return self.dispatchRpc(
            allocator,
            operation.RpcOptions{
                .validate = options,
            },
        );
    }

    fn buildGetSchemaElem(
        self: *Driver,
        allocator: std.mem.Allocator,
        options: operation.GetSchemaOptions,
    ) ![]const u8 {
        var message_id_buf: [20]u8 = undefined;

        var output: std.Io.Writer.Allocating = .init(self.allocator);
        defer output.deinit();

        var writer: xml.Writer = .init(self.allocator, &output.writer, .{ .indent = "" });
        defer writer.deinit();

        try writer.xmlDeclaration("UTF-8", null);
        try Driver.rpcStart(&writer);
        try writer.attribute(
            "message-id",
            try std.mem.print(
                &message_id_buf,
                "{}",
                .{self.message_id},
            ),
        );

        try writer.elementStart("get-schema");
        try writer.bindNs("", get_schema_capability_name);

        try writer.elementStartNs(get_schema_capability_name, "identifier");
        try writer.text(options.identifier);
        try writer.elementEnd();

        if (options.version) |version| {
            if (version.len > 0) {
                try writer.elementStartNs(get_schema_capability_name, "version");
                try writer.text(version);
                try writer.elementEnd();
            }
        }

        try writer.elementStartNs(get_schema_capability_name, "format");
        try writer.text(@tagName(options.format));
        try writer.elementEnd();

        try writer.elementEnd();
        try writer.elementEnd();
        try writer.eof();

        return self.finalizeElem(allocator, output.written());
    }

    /// Execute a GetSchema rpc.
    pub fn getSchema(
        self: *Driver,
        allocator: std.mem.Allocator,
        options: operation.GetSchemaOptions,
    ) !*result.Result {
        return self.dispatchRpc(
            allocator,
            operation.RpcOptions{
                .get_schema = options,
            },
        );
    }

    fn buildGetDataElem(
        self: *Driver,
        allocator: std.mem.Allocator,
        options: operation.GetDataOptions,
    ) ![]const u8 {
        var message_id_buf: [20]u8 = undefined;

        var output: std.Io.Writer.Allocating = .init(self.allocator);
        defer output.deinit();

        var writer: xml.Writer = .init(self.allocator, &output.writer, .{ .indent = "" });
        defer writer.deinit();

        try writer.xmlDeclaration("UTF-8", null);
        try Driver.rpcStart(&writer);
        try writer.attribute(
            "message-id",
            try std.mem.print(
                &message_id_buf,
                "{}",
                .{self.message_id},
            ),
        );

        try writer.elementStart("get-data");
        try writer.bindNs("", "urn:ietf:params:xml:ns:yang:ietf-netconf-nmda");
        try writer.bindNs("ds", "urn:ietf:params:xml:ns:yang:ietf-datastores");
        try writer.bindNs("or", "urn:ietf:params:xml:ns:yang:ietf-origin");

        try writer.elementStart("datastore");
        // like the message id and such, but for datastore, longest (currently) is 12, so 20
        // just for consistency and overhead
        var datastore_buf: [20]u8 = undefined;
        try writer.text(try std.mem.print(
            &datastore_buf,
            "ds:{s}",
            .{@tagName(options.datastore)},
        ));
        try writer.elementEnd();

        if (options.filter) |filter| {
            if (filter.len > 0) {
                try Driver.addFilterElemExplicitTag(
                    &writer,
                    filter,
                    options.filter_type,
                    options.filter_namespace_prefix,
                    options.filter_namespace,
                );
            }
        }

        if (options.config_filter) |cf| {
            try writer.elementStart("config-filter");
            if (cf) {
                try writer.text("true");
            } else {
                try writer.text("false");
            }
            try writer.elementEnd();
        }

        if (options.origin_filters) |origin_filters| {
            if (origin_filters.len > 0) {
                try writer.embed(origin_filters);
            }
        }

        if (options.max_depth) |max_depth| {
            try writer.elementStart("max-depth");
            var session_id_buf: [20]u8 = undefined;
            try writer.text(try std.mem.print(
                &session_id_buf,
                "{}",
                .{max_depth},
            ));
            try writer.elementEnd();
        }

        if (options.with_origin) |_| {
            try writer.elementStart("with-origin");
            try writer.elementEnd();
        }

        if (options.defaults_type) |defaults_type| {
            try Driver.addDefaultsElem(
                &writer,
                defaults_type,
            );
        }

        try writer.elementEnd();
        try writer.elementEnd();
        try writer.eof();

        return self.finalizeElem(allocator, output.written());
    }

    /// Execute a GetData rpc.
    pub fn getData(
        self: *Driver,
        allocator: std.mem.Allocator,
        options: operation.GetDataOptions,
    ) !*result.Result {
        return self.dispatchRpc(
            allocator,
            operation.RpcOptions{
                .get_data = options,
            },
        );
    }

    fn buildEditDataElem(
        self: *Driver,
        allocator: std.mem.Allocator,
        options: operation.EditDataOptions,
    ) ![]const u8 {
        var message_id_buf: [20]u8 = undefined;

        var output: std.Io.Writer.Allocating = .init(self.allocator);
        defer output.deinit();

        var writer: xml.Writer = .init(self.allocator, &output.writer, .{ .indent = "" });
        defer writer.deinit();

        try writer.xmlDeclaration("UTF-8", null);
        try Driver.rpcStart(&writer);
        try writer.attribute(
            "message-id",
            try std.mem.print(
                &message_id_buf,
                "{}",
                .{self.message_id},
            ),
        );

        try writer.elementStart("edit-data");
        try writer.bindNs("", "urn:ietf:params:xml:ns:yang:ietf-netconf-nmda");
        try writer.bindNs("ds", "urn:ietf:params:xml:ns:yang:ietf-datastores");

        try writer.elementStart("datastore");
        // like the message id and such, but for datastore, longest (currently) is 12, so 20
        // just for consistency and overhead
        var datastore_buf: [20]u8 = undefined;
        try writer.text(try std.mem.print(
            &datastore_buf,
            "ds:{s}",
            .{@tagName(options.datastore)},
        ));
        try writer.elementEnd();

        if (options.default_operation) |default_operation| {
            try writer.elementStartNs(base_capability_name, "default-operation");
            try writer.text(@tagName(default_operation));
            try writer.elementEnd();
        }

        if (Driver.findRootElement(
            options.edit_content,
            .{
                .valid_tag_names = &.{
                    "config",
                    "url",
                },
            },
        ) != null) {
            try writer.embed(options.edit_content);
        } else {
            try writer.elementStart("config");
            try writer.embed(options.edit_content);
            try writer.elementEnd();
        }

        try writer.elementEnd();
        try writer.elementEnd();
        try writer.eof();

        return self.finalizeElem(allocator, output.written());
    }

    /// Execute an EditData rpc.
    /// Note: options.edit_content may include the actual "<config></config>" tags or only the
    /// content that should be placed inside the config tags. See `Driver.payloadHasRootWrapper` for
    /// context.
    pub fn editData(
        self: *Driver,
        allocator: std.mem.Allocator,
        options: operation.EditDataOptions,
    ) !*result.Result {
        return self.dispatchRpc(
            allocator,
            operation.RpcOptions{
                .edit_data = options,
            },
        );
    }

    fn buildActionElem(
        self: *Driver,
        allocator: std.mem.Allocator,
        options: operation.ActionOptions,
    ) ![]const u8 {
        var message_id_buf: [20]u8 = undefined;

        var output: std.Io.Writer.Allocating = .init(self.allocator);
        defer output.deinit();

        var writer: xml.Writer = .init(self.allocator, &output.writer, .{ .indent = "" });
        defer writer.deinit();

        try writer.xmlDeclaration("UTF-8", null);
        try Driver.rpcStart(&writer);
        try writer.attribute(
            "message-id",
            try std.mem.print(
                &message_id_buf,
                "{}",
                .{self.message_id},
            ),
        );

        try writer.elementStart("action");
        try writer.bindNs("", "urn:ietf:params:xml:ns:yang:1");

        try writer.embed(options.action);

        try writer.elementEnd();
        try writer.elementEnd();
        try writer.eof();

        return self.finalizeElem(allocator, output.written());
    }

    /// Execute an Action rpc.
    pub fn action(
        self: *Driver,
        allocator: std.mem.Allocator,
        options: operation.ActionOptions,
    ) !*result.Result {
        return self.dispatchRpc(
            allocator,
            operation.RpcOptions{
                .action = options,
            },
        );
    }

    fn dispatchRpc(
        self: *Driver,
        allocator: std.mem.Allocator,
        options: operation.RpcOptions,
    ) !*result.Result {
        self.log.info("netconf.Driver dispatchRpc requested", .{});
        self.log.debug(
            "netconf.Driver dispatchRpc:  '{s}'",
            .{@tagName(options)},
        );

        const start_timestamp = std.Io.Timestamp.now(self.io, .awake);

        var cancel: ?*bool = null;

        var input: []const u8 = "";

        switch (options) {
            .raw_rpc => |o| {
                cancel = o.cancel;
                input = try self.buildRawRpcElement(
                    allocator,
                    o,
                );
            },
            .get_config => |o| {
                cancel = o.cancel;
                input = try self.buildGetConfigElem(
                    allocator,
                    o,
                );
            },
            .edit_config => |o| {
                cancel = o.cancel;
                input = try self.buildEditConfigElem(
                    allocator,
                    o,
                );
            },
            .copy_config => |o| {
                cancel = o.cancel;
                input = try self.buildCopyConfigElem(
                    allocator,
                    o,
                );
            },
            .delete_config => |o| {
                cancel = o.cancel;
                input = try self.buildDeleteConfigElem(
                    allocator,
                    o,
                );
            },
            .lock => |o| {
                cancel = o.cancel;
                input = try self.buildLockElem(
                    allocator,
                    o,
                );
            },
            .unlock => |o| {
                cancel = o.cancel;
                input = try self.buildUnlockElem(
                    allocator,
                    o,
                );
            },
            .get => |o| {
                cancel = o.cancel;
                input = try self.buildGetElem(
                    allocator,
                    o,
                );
            },
            .close_session => |o| {
                cancel = o.cancel;
                input = try self.buildCloseSessionElem(
                    allocator,
                    o,
                );
            },
            .kill_session => |o| {
                cancel = o.cancel;
                input = try self.buildKillSessionElem(
                    allocator,
                    o,
                );
            },
            .commit => |o| {
                cancel = o.cancel;
                input = try self.buildCommitElem(
                    allocator,
                    o,
                );
            },
            .discard => |o| {
                cancel = o.cancel;
                input = try self.buildDiscardElem(
                    allocator,
                    o,
                );
            },
            .cancel_commit => |o| {
                cancel = o.cancel;
                input = try self.buildCancelCommitElem(
                    allocator,
                    o,
                );
            },
            .validate => |o| {
                cancel = o.cancel;
                input = try self.buildValidateElem(
                    allocator,
                    o,
                );
            },
            .get_schema => |o| {
                cancel = options.get_schema.cancel;
                input = try self.buildGetSchemaElem(
                    allocator,
                    o,
                );
            },
            .get_data => |o| {
                cancel = o.cancel;
                input = try self.buildGetDataElem(
                    allocator,
                    o,
                );
            },
            .edit_data => |o| {
                cancel = o.cancel;
                input = try self.buildEditDataElem(
                    allocator,
                    o,
                );
            },
            .action => |o| {
                cancel = o.cancel;
                input = try self.buildActionElem(
                    allocator,
                    o,
                );
            },
            else => {
                const last_error = "netconf.Driver dispatchRpc: unsupported operation type";

                self.last_error.set(last_error);

                return errors.wrapCriticalError(
                    errors.ScrapliError.Driver,
                    @src(),
                    self.log,
                    last_error,
                    .{},
                );
            },
        }

        var res = try self.newResult(
            allocator,
            input,
            options.getKind(),
        );
        errdefer res.deinit();

        // before sending increment, but remember that in sendRpc we need to check for the
        // *previous* message id!
        self.message_id += 1;

        const ret = try self.sendRpc(
            start_timestamp,
            cancel,
            res.input,
            self.message_id - 1,
        );

        try res.record(ret);

        return res;
    }

    /// Send a fully formed rpc.
    pub fn sendRpc(
        self: *Driver,
        start_timestamp: std.Io.Timestamp,
        cancel: ?*bool,
        input: []const u8,
        message_id: u64,
    ) ![2][]const u8 {
        self.log.info("netconf.Driver sendRpc requested", .{});

        // trace because will be lots of output potentially
        self.log.trace(
            "netconf.Driver sendRpc: input '{s}', message_id '{d}'",
            .{
                input,
                message_id,
            },
        );

        try self.session.writeAndReturn(input, false);

        if (self.negotiated_version == .version_1_1) {
            try self.session.writeReturn();
        }

        return self.waitForMessage(start_timestamp, cancel, message_id);
    }

    fn waitForMessage(
        self: *Driver,
        start_timestamp: std.Io.Timestamp,
        cancel: ?*bool,
        message_id: u64,
    ) ![2][]const u8 {
        try self.message_ready_lock.lock(self.io);
        defer self.message_ready_lock.unlock(self.io);

        while (true) {
            try self.processCancelAndTimeout(start_timestamp, cancel);

            if (try self.getMessage(message_id)) |v| {
                self.log.debug(
                    "netconf.Driver waitForMessage message id {d} found, returning",
                    .{
                        message_id,
                    },
                );

                return v;
            }

            if (self.session.read_thread_errored.load(std.lang.AtomicOrder.acquire)) {
                if (self.session.read_thread_error) |err| {
                    return err;
                }

                return errors.ScrapliError.EOF;
            }

            // only downside to this is session read thread erroring isnt noticed until this
            // is released. worth it imo because like... 100ms on the failure path... prolly fine.
            // maybe if it is important to somebody in the future we can have session have a
            // condition it can broadcast to so we can catch it faster. for now... meh.
            self.message_ready_condition.waitTimeout(
                self.io,
                &self.message_ready_lock,
                .{
                    .duration = .{
                        .raw = .fromNanoseconds(self.options.message_poll_interval_ns),
                        .clock = .awake,
                    },
                },
            ) catch {
                // nothing to do, this is just the poll timeout, the next loop
                // iteration will process if we were cancelled or timedout or are
                // just keepin on keepin on.
            };
        }
    }

    fn getMessage(
        self: *Driver,
        message_id: u64,
    ) !?[2][]const u8 {
        try self.messages_lock.lock(self.io);
        defer self.messages_lock.unlock(self.io);

        const kv = self.messages.fetchRemove(message_id) orelse return null;

        return kv.value;
    }
};

test "processFoundMessageIds" {
    const cases = [_]struct {
        name: []const u8,
        input: []const u8,
        expected: struct {
            found: bool = false,
            is_notification_message: bool = false,
            is_subscription_message: bool = false,
            found_id: usize = 0,
        },
    }{
        .{
            .name = "simple-nothing-found",
            .input =
            \\#1097
            \\<?xml version="1.0" encoding="UTF-8"?>
            \\<zzzz xmlns="urn:ietf:params:xml:ns:netconf:notification:1.0"></zzzz>
            \\
            \\##
            ,
            .expected = .{},
        },
        .{
            .name = "simple-notification",
            .input =
            \\#1097
            \\<?xml version="1.0" encoding="UTF-8"?>
            \\<notification xmlns="urn:ietf:params:xml:ns:netconf:notification:1.0"></notification>
            \\
            \\##
            ,
            .expected = .{
                .found = true,
                .is_notification_message = true,
            },
        },
        .{
            .name = "simple-message-id",
            .input =
            \\#422
            \\<?xml version="1.0" encoding="UTF-8"?>
            \\<rpc-reply xmlns="urn:ietf:params:xml:ns:netconf:base:1.0" message-id="101"><subscription-result xmlns='urn:ietf:params:xml:ns:yang:ietf-event-notifications' \\xmlns:notif-bis="urn:ietf:params:xml:ns:yang:ietf-event-notifications">notif-bis:ok</subscription-result>
            \\<subscription-id xmlns='urn:ietf:params:xml:ns:yang:ietf-event-notifications'>2147483729</subscription-id>
            \\</rpc-reply>
            \\#
            ,
            .expected = .{
                .found = true,
                .found_id = 101,
            },
        },
        .{
            .name = "simple-subscription-id",
            .input =
            \\#1097
            \\<?xml version="1.0" encoding="UTF-8"?>
            \\<notification xmlns="urn:ietf:params:xml:ns:netconf:notification:1.0"><eventTime>2025-03-29T00:37:34.12Z</eventTime><push-update xmlns="urn:ietf:params:xml:ns:yang:ietf-yang-push"><subscription-id>2147483680</subscription-id><datastore-contents-xml><mdt-oper-data xmlns="http://cisco.com/ns/yang/Cisco-IOS-XE-mdt-oper"><mdt-subscriptions><subscription-id>2147483680</subscription-id><base><stream>yang-push</stream><source-vrf></source-vrf><period>1000</period><xpath>/mdt-oper:mdt-oper-data/mdt-subscriptions</xpath></base><type>sub-type-dynamic</type><state>sub-state-valid</state><comments>Subscription validated</comments><mdt-receivers><address>10.0.0.2</address><port>44712</port><protocol>netconf</protocol><state>rcvr-state-connected</state><comments></comments><profile></profile><last-state-change-time>2025-03-29T00:37:34.113431+00:00</last-state-change-time></mdt-receivers><last-state-change-time>2025-03-29T00:37:34.111926+00:00</last-state-change-time></mdt-subscriptions></mdt-oper-data></datastore-contents-xml></push-update></notification>
            \\
            \\##
            ,
            .expected = .{
                .found = true,
                .is_subscription_message = true,
                .found_id = 2147483680,
            },
        },
    };

    for (cases) |case| {
        const actual = try Driver.processFoundMessageIds(case.input);
        try std.testing.expectEqual(case.expected.found, actual.found);
        try std.testing.expectEqual(case.expected.is_notification_message, actual.is_notification_message);
        try std.testing.expectEqual(case.expected.is_subscription_message, actual.is_subscription_message);
        try std.testing.expectEqual(case.expected.found_id, actual.found_id);
    }
}

test "processFoundMessageVersion1_0" {
    const cases = [_]struct {
        name: []const u8,
        input: []const u8,
        expected: []const u8,
    }{
        .{
            .name = "simple-with-delim",
            .input =
            \\<rpc-reply xmlns="urn:ietf:params:xml:ns:netconf:base:1.0" message-id="101">
            \\  <data>
            \\    <cli-config-data-block>
            \\    some cli output here
            \\    </cli-config-data-block>
            \\  </data>
            \\</rpc-reply>]]>]]>
            ,
            .expected =
            \\<rpc-reply xmlns="urn:ietf:params:xml:ns:netconf:base:1.0" message-id="101">
            \\  <data>
            \\    <cli-config-data-block>
            \\    some cli output here
            \\    </cli-config-data-block>
            \\  </data>
            \\</rpc-reply>
            ,
        },
        .{
            .name = "simple-with-declaration",
            .input =
            \\<?xml version="1.0" encoding="UTF-8"?>
            \\<rpc-reply xmlns="urn:ietf:params:xml:ns:netconf:base:1.0" message-id="101">
            \\  <data>
            \\    <cli-config-data-block>
            \\    some cli output here
            \\    </cli-config-data-block>
            \\  </data>
            \\</rpc-reply>]]>]]>
            ,
            .expected =
            \\<?xml version="1.0" encoding="UTF-8"?>
            \\<rpc-reply xmlns="urn:ietf:params:xml:ns:netconf:base:1.0" message-id="101">
            \\  <data>
            \\    <cli-config-data-block>
            \\    some cli output here
            \\    </cli-config-data-block>
            \\  </data>
            \\</rpc-reply>
            ,
        },
        .{
            .name = "erroneous-trailing-data",
            .input =
            \\<rpc-reply xmlns="urn:ietf:params:xml:ns:netconf:base:1.0" message-id="101"><ok/></rpc-reply>
            \\]]>]]>
            \\Connection to localhost closed by remote host.
            ,
            .expected =
            \\<rpc-reply xmlns="urn:ietf:params:xml:ns:netconf:base:1.0" message-id="101"><ok/></rpc-reply>
            \\
            ,
        },
    };

    for (cases) |case| {
        const d = try Driver.init(
            std.testing.allocator,
            std.testing.io,
            "localhost",
            .{},
        );

        defer d.deinit();

        d.negotiated_version = .version_1_0;

        try d.processFoundMessageVersion1_0(case.input);

        const actual_kv = d.messages.fetchRemove(101);
        defer d.allocator.free(actual_kv.?.value[0]);
        defer d.allocator.free(actual_kv.?.value[1]);

        try std.testing.expectEqualStrings(case.expected, actual_kv.?.value[1]);
    }
}

test "findServerHelloQualifiedTag" {
    const cases = [_]struct {
        name: []const u8,
        buf: []const u8,
        expected_qualified_tag: ?[]const u8,
        expected_end_index: usize = 0,
    }{
        .{
            .name = "unprefixed",
            .buf = "<hello xmlns=\"urn:ietf:params:xml:ns:netconf:base:1.0\"><capabilities><capability>urn:ietf:params:netconf:base:1.0</capability></capabilities></hello>",
            .expected_qualified_tag = "hello",
            .expected_end_index = 149,
        },
        .{
            .name = "junos-rfc-compliant-prefixed",
            .buf = "<nc:hello xmlns:nc=\"urn:ietf:params:xml:ns:netconf:base:1.0\"><nc:capabilities><nc:capability>urn:ietf:params:netconf:base:1.0</nc:capability></nc:capabilities></nc:hello>",
            .expected_qualified_tag = "nc:hello",
            .expected_end_index = 170,
        },
        .{
            .name = "leading-banner-and-decl",
            .buf = "Warning: Permanently added 'host' (ED25519) to the list of known hosts.\n<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n<hello xmlns=\"urn:ietf:params:xml:ns:netconf:base:1.0\"></hello>",
            .expected_qualified_tag = "hello",
            .expected_end_index = 174,
        },
        .{
            .name = "trailing-delimiter-and-noise",
            .buf = "<hello xmlns=\"urn:ietf:params:xml:ns:netconf:base:1.0\"></hello>\n]]>]]>\n",
            .expected_qualified_tag = "hello",
            .expected_end_index = 63,
        },
        .{
            .name = "no-hello",
            .buf = "<rpc-reply><ok/></rpc-reply>",
            .expected_qualified_tag = null,
        },
        .{
            .name = "open-tag-only-no-close",
            .buf = "<hello xmlns=\"urn:ietf:params:xml:ns:netconf:base:1.0\"><capabilities>",
            .expected_qualified_tag = null,
        },
        .{
            .name = "attributeless-open-tag-no-close",
            .buf = "<hello><capabilities></capabilities>",
            .expected_qualified_tag = null,
        },
        .{
            .name = "empty",
            .buf = "",
            .expected_qualified_tag = null,
        },
    };

    for (cases) |case| {
        const actual = Driver.findServerHelloQualifiedTag(case.buf);

        if (case.expected_qualified_tag) |expected_qualified_tag| {
            try std.testing.expectEqualStrings(expected_qualified_tag, actual.?.qualified_tag);
            try std.testing.expectEqual(case.expected_end_index, actual.?.end_index);
            // the slice we hand back must end exactly on the closing tag
            try std.testing.expect(std.mem.endsWith(u8, case.buf[0..actual.?.end_index], "hello>"));
        } else {
            try std.testing.expect(actual == null);
        }
    }
}

const WaitForMessageFeeder = struct {
    d: *Driver,
    count: u64,
    received: *std.atomic.Value(u64),
    failed: *std.atomic.Value(bool),

    // acts as the session read thread -- stores message i only once the waiter has consumed
    // message i-1, so every iteration requires the waiter to park on the condition and be woken
    // by the signal (the poll interval is far too long to rescue it).
    fn run(self: WaitForMessageFeeder) void {
        var i: u64 = 1;

        while (i <= self.count) : (i += 1) {
            while (self.received.load(std.lang.AtomicOrder.acquire) != i - 1) {
                std.atomic.spinLoopHint();
            }

            var buf: [256]u8 = undefined;

            const input = std.fmt.bufPrint(
                &buf,
                "<rpc-reply xmlns=\"urn:ietf:params:xml:ns:netconf:base:1.0\" " ++
                    "message-id=\"{d}\"><ok/></rpc-reply>]]>]]>",
                .{i},
            ) catch {
                self.failed.store(true, std.lang.AtomicOrder.release);
                return;
            };

            self.d.processFoundMessageVersion1_0(input) catch {
                self.failed.store(true, std.lang.AtomicOrder.release);
                return;
            };
        }
    }
};

// ping-pong between a fake read thread storing messages and waitForMessage consuming them. the
// poll interval is set far longer than the operation timeout so the *only* way an iteration
// completes in time is via the condition signal -- if signalling ever stops working this fails
// with TimeoutExceeded rather than being papered over by the poll. note that the check->park
// window in waitForMessage is sub-microsecond, so a signal sent *without* holding
// message_ready_lock (a lost wakeup) is unlikely to be caught here; the lock discipline in
// storeMessageOrSubscription is what closes that, this just guards the happy path.
test "waitForMessageSignalWakesWaiter" {
    const count: u64 = 250;

    const d = try Driver.init(
        std.testing.allocator,
        std.testing.io,
        "localhost",
        .{
            .session = .{
                .operation_timeout_ns = 1_000_000_000,
            },
            .message_poll_interval_ns = 5_000_000_000,
        },
    );
    defer d.deinit();

    d.negotiated_version = .version_1_0;

    var received = std.atomic.Value(u64).init(0);
    var failed = std.atomic.Value(bool).init(false);

    const feeder = try std.Thread.spawn(
        .{},
        WaitForMessageFeeder.run,
        .{
            WaitForMessageFeeder{
                .d = d,
                .count = count,
                .received = &received,
                .failed = &failed,
            },
        },
    );
    defer feeder.join();

    var i: u64 = 1;

    while (i <= count) : (i += 1) {
        const start_timestamp = std.Io.Timestamp.now(std.testing.io, .awake);

        const v = try d.waitForMessage(start_timestamp, null, i);

        std.testing.allocator.free(v[0]);
        std.testing.allocator.free(v[1]);

        received.store(i, std.lang.AtomicOrder.release);
    }

    try std.testing.expect(!failed.load(std.lang.AtomicOrder.acquire));
}

// a message stored before the waiter ever looks must be returned without waiting at all.
test "waitForMessageAlreadyStored" {
    const d = try Driver.init(
        std.testing.allocator,
        std.testing.io,
        "localhost",
        .{
            .session = .{
                .operation_timeout_ns = 1_000_000_000,
            },
            .message_poll_interval_ns = 5_000_000_000,
        },
    );
    defer d.deinit();

    d.negotiated_version = .version_1_0;

    try d.processFoundMessageVersion1_0(
        "<rpc-reply xmlns=\"urn:ietf:params:xml:ns:netconf:base:1.0\" " ++
            "message-id=\"101\"><ok/></rpc-reply>]]>]]>",
    );

    const start_timestamp = std.Io.Timestamp.now(std.testing.io, .awake);

    const v = try d.waitForMessage(start_timestamp, null, 101);
    defer std.testing.allocator.free(v[0]);
    defer std.testing.allocator.free(v[1]);

    try std.testing.expect(std.mem.find(u8, v[1], "<ok/>") != null);
}

// no message ever arrives; the operation timeout must still fire, bounded by the poll interval.
test "waitForMessageTimeout" {
    const d = try Driver.init(
        std.testing.allocator,
        std.testing.io,
        "localhost",
        .{
            .session = .{
                .operation_timeout_ns = 50_000_000,
            },
            .message_poll_interval_ns = 10_000_000,
        },
    );
    defer d.deinit();

    const start_timestamp = std.Io.Timestamp.now(std.testing.io, .awake);

    try std.testing.expectError(
        errors.ScrapliError.TimeoutExceeded,
        d.waitForMessage(start_timestamp, null, 101),
    );

    // sanity check that we didnt blow way past the timeout (i.e. poll interval is honored)
    try std.testing.expect(
        start_timestamp.untilNow(std.testing.io, .awake).nanoseconds < 500_000_000,
    );
}

const WaitForMessageCanceller = struct {
    io: std.Io,
    cancel: *bool,

    fn run(self: WaitForMessageCanceller) void {
        std.Io.sleep(self.io, .fromNanoseconds(20_000_000), .awake) catch {};

        @atomicStore(bool, self.cancel, true, std.lang.AtomicOrder.release);
    }
};

// no message ever arrives and the operation timeout is disabled; cancellation from another thread
// must still get us out, bounded by the poll interval.
test "waitForMessageCancel" {
    const d = try Driver.init(
        std.testing.allocator,
        std.testing.io,
        "localhost",
        .{
            .session = .{
                .operation_timeout_ns = 0,
            },
            .message_poll_interval_ns = 10_000_000,
        },
    );
    defer d.deinit();

    var cancel: bool = false;

    const canceller = try std.Thread.spawn(
        .{},
        WaitForMessageCanceller.run,
        .{
            WaitForMessageCanceller{
                .io = std.testing.io,
                .cancel = &cancel,
            },
        },
    );
    defer canceller.join();

    const start_timestamp = std.Io.Timestamp.now(std.testing.io, .awake);

    try std.testing.expectError(
        errors.ScrapliError.Cancelled,
        d.waitForMessage(start_timestamp, &cancel, 101),
    );

    try std.testing.expect(
        start_timestamp.untilNow(std.testing.io, .awake).nanoseconds < 500_000_000,
    );
}

const test_reply_101 = "<rpc-reply xmlns=\"urn:ietf:params:xml:ns:netconf:base:1.0\" " ++
    "message-id=\"101\"><ok/></rpc-reply>";

const test_reply_101_double_hash = "<rpc-reply " ++
    "xmlns=\"urn:ietf:params:xml:ns:netconf:base:1.0\" message-id=\"101\">" ++
    "<data><banner>\n##\nhello</banner></data></rpc-reply>";

const test_reply_102 = "<rpc-reply xmlns=\"urn:ietf:params:xml:ns:netconf:base:1.0\" " ++
    "message-id=\"102\"><ok/></rpc-reply>";

/// Frames content as a single chunk rfc6242 message (chunk header, content, end of message).
/// Inline so the result stays comptime-known and can be concatenated w/ ++ by callers.
inline fn testFrameVersion1_1(comptime content: []const u8) []const u8 {
    return "\n#" ++ std.fmt.comptimePrint("{d}", .{content.len}) ++ "\n" ++ content ++ "\n##\n";
}

test "processFoundMessageVersion1_1" {
    const ExpectedMessage = struct {
        id: u64,
        content: []const u8,
    };

    // a partial second message -- header and some of its chunk, no end of message yet
    const partial_102 = "\n#" ++ std.fmt.comptimePrint("{d}", .{test_reply_102.len}) ++ "\n" ++
        test_reply_102[0..20];

    const cases = [_]struct {
        name: []const u8,
        input: []const u8,
        // null means "all of the input"
        expected_consumed: ?usize = null,
        expected_messages: []const ExpectedMessage = &.{},
        expect_error: bool = false,
    }{
        .{
            .name = "simple",
            .input =
            \\#293
            \\<?xml version="1.0"?>
            \\<rpc-reply message-id="101" xmlns="urn:ietf:params:xml:ns:netconf:base:1.0">
            \\ <data>
            \\  <netconf-yang xmlns="http://cisco.com/ns/yang/Cisco-IOS-XR-man-netconf-cfg">
            \\   <agent>
            \\    <ssh>
            \\     <enable></enable>
            \\    </ssh>
            \\   </agent>
            \\  </netconf-yang>
            \\ </data>
            \\</rpc-reply>
            \\
            \\##
            ,
            .expected_messages = &.{.{
                .id = 101,
                .content =
                \\<?xml version="1.0"?>
                \\<rpc-reply message-id="101" xmlns="urn:ietf:params:xml:ns:netconf:base:1.0">
                \\ <data>
                \\  <netconf-yang xmlns="http://cisco.com/ns/yang/Cisco-IOS-XR-man-netconf-cfg">
                \\   <agent>
                \\    <ssh>
                \\     <enable></enable>
                \\    </ssh>
                \\   </agent>
                \\  </netconf-yang>
                \\ </data>
                \\</rpc-reply>
                \\
                ,
            }},
        },
        .{
            .name = "erroneous-trailing-data",
            .input =
            \\#93
            \\<rpc-reply xmlns="urn:ietf:params:xml:ns:netconf:base:1.0" message-id="101"><ok/></rpc-reply>
            \\##
            \\Connection to localhost closed by remote host.
            ,
            .expected_messages = &.{.{
                .id = 101,
                .content =
                \\<rpc-reply xmlns="urn:ietf:params:xml:ns:netconf:base:1.0" message-id="101"><ok/></rpc-reply>
                ,
            }},
        },
        .{
            // "##" inside chunk data is content, only the marker after the chunk ends the message
            .name = "double hash in chunk data",
            .input = testFrameVersion1_1(test_reply_101_double_hash),
            .expected_messages = &.{
                .{
                    .id = 101,
                    .content = test_reply_101_double_hash,
                },
            },
        },
        .{
            // the complete first message is stored, the partial second is left for the caller
            .name = "complete message then partial message",
            .input = testFrameVersion1_1(test_reply_101) ++ partial_102,
            .expected_consumed = testFrameVersion1_1(test_reply_101).len - 1,
            .expected_messages = &.{
                .{
                    .id = 101,
                    .content = test_reply_101,
                },
            },
        },
        // incomplete -- nothing consumed, caller keeps reading
        .{
            .name = "empty",
            .input = "",
            .expected_consumed = 0,
        },
        .{
            .name = "bare hash at end",
            .input = "#",
            .expected_consumed = 0,
        },
        .{
            .name = "chunk data truncated",
            .input = "#10\nhello",
            .expected_consumed = 0,
        },
        // trash or only whitespace -- all consumed (dropped), nothing stored
        .{
            .name = "trailing junk only",
            .input = "Connection closed.",
        },
        .{
            .name = "whitespace only",
            .input = "\n\n",
        },
        // malformed
        .{
            .name = "digits truncated",
            .input = "#123",
            .expect_error = true,
        },
        .{
            .name = "hash then garbage",
            .input = "#x",
            .expect_error = true,
        },
    };

    for (cases) |case| {
        errdefer std.debug.print("case failed: {s}\n", .{case.name});

        const d = try Driver.init(
            std.testing.allocator,
            std.testing.io,
            "localhost",
            .{},
        );
        defer d.deinit();

        d.negotiated_version = .version_1_1;

        const r = d.processFoundMessageVersion1_1(case.input);

        if (case.expect_error) {
            try std.testing.expectError(errors.ScrapliError.Driver, r);

            continue;
        }

        try std.testing.expectEqual(case.expected_consumed orelse case.input.len, try r);

        for (case.expected_messages) |expected| {
            const kv = d.messages.fetchRemove(expected.id) orelse return error.TestExpectedMessage;
            defer d.allocator.free(kv.value[0]);
            defer d.allocator.free(kv.value[1]);

            try std.testing.expectEqualStrings(expected.content, kv.value[1]);
        }

        try std.testing.expectEqual(0, d.messages.count());
    }
}

test "processFoundMessageVersion1_1 handle multi message" {
    const message_one = "<rpc-reply xmlns=\"urn:ietf:params:xml:ns:netconf:base:1.0\" message-id=\"101\"><one/></rpc-reply>";
    const message_two = "<rpc-reply xmlns=\"urn:ietf:params:xml:ns:netconf:base:1.0\" message-id=\"102\"><two/></rpc-reply>";

    const input = "\n#" ++
        std.fmt.comptimePrint("{d}", .{message_one.len}) ++
        "\n" ++
        message_one ++
        "\n##\n" ++
        "\n#" ++
        std.fmt.comptimePrint("{d}", .{message_two.len}) ++
        "\n" ++
        message_two ++
        "\n##\n";

    const d = try Driver.init(
        std.testing.allocator,
        std.testing.io,
        "localhost",
        .{},
    );

    defer d.deinit();

    d.negotiated_version = .version_1_1;

    try std.testing.expectEqual(input.len, try d.processFoundMessageVersion1_1(input));

    const first_kv = d.messages.fetchRemove(101);
    defer d.allocator.free(first_kv.?.value[0]);
    defer d.allocator.free(first_kv.?.value[1]);

    try std.testing.expectEqualStrings(message_one, first_kv.?.value[1]);

    const second_kv = d.messages.fetchRemove(102);
    defer d.allocator.free(second_kv.?.value[0]);
    defer d.allocator.free(second_kv.?.value[1]);

    try std.testing.expectEqualStrings(message_two, second_kv.?.value[1]);

    // the stored raw slot is the journal -- reconstructing against the parsed content must
    // yield the exact framed bytes as they came off the wire (up to where the historical
    // raw ended: not including the second end of message hash)
    const first_expected_raw = "\n#" ++
        std.fmt.comptimePrint("{d}", .{message_one.len}) ++
        "\n" ++
        message_one ++
        "\n#";

    const first_raw = try bytes.reconstructRaw(
        std.testing.allocator,
        first_kv.?.value[0],
        first_kv.?.value[1],
    );
    defer std.testing.allocator.free(first_raw);

    try std.testing.expectEqualStrings(first_expected_raw, first_raw);

    // note the extra leading newline: message one's consumption stops at its second end
    // of message hash, so the newline that followed it belongs to message two's framing
    const second_expected_raw = "\n\n#" ++
        std.fmt.comptimePrint("{d}", .{message_two.len}) ++
        "\n" ++
        message_two ++
        "\n#";

    const second_raw = try bytes.reconstructRaw(
        std.testing.allocator,
        second_kv.?.value[0],
        second_kv.?.value[1],
    );
    defer std.testing.allocator.free(second_raw);

    try std.testing.expectEqualStrings(second_expected_raw, second_raw);
}

test "processReadCallback version 1.1 double hash in chunk data" {
    // rfc6242 only treats "##" as the end of message marker *between* chunks -- inside chunk
    // data it is just content (a banner, a description, a comment...). feeding the input a
    // byte at a time (like the file/test transport does w/ read_size 1) means a read ends right
    // after the "##" inside the chunk, which must not be mistaken for the end of the message
    // (see scrapligo #266 for the same issue on that side of things)
    const two_messages = testFrameVersion1_1(test_reply_102) ++
        testFrameVersion1_1(test_reply_101_double_hash);

    const cases = [_]struct {
        name: []const u8,
        input: []const u8,
        // bytes delivered in the first read, the rest arrive one byte at a time
        first_read_len: usize = 0,
        expected_ids: []const u64,
    }{
        .{
            .name = "single message",
            .input = testFrameVersion1_1(test_reply_101_double_hash),
            .expected_ids = &.{101},
        },
        .{
            // the first read holds all of message 102 and ends right after the "##" inside
            // message 101's chunk -- so 102 is stored and the callback has to trim it off and
            // keep 101's bytes for the following reads
            .name = "complete message then double hash message in one read",
            .input = two_messages,
            .first_read_len = comptime std.mem.indexOf(u8, two_messages, "<banner>\n##").? +
                "<banner>\n##".len,
            .expected_ids = &.{ 102, 101 },
        },
    };

    for (cases) |case| {
        errdefer std.debug.print("case failed: {s}\n", .{case.name});

        const d = try Driver.init(
            std.testing.allocator,
            std.testing.io,
            "localhost",
            .{},
        );
        defer d.deinit();

        d.negotiated_version = .version_1_1;

        if (case.first_read_len > 0) {
            try Driver.processReadCallback(d, case.input[0..case.first_read_len]);
        }

        for (case.first_read_len..case.input.len) |idx| {
            try Driver.processReadCallback(d, case.input[idx .. idx + 1]);
        }

        for (case.expected_ids) |id| {
            const kv = d.messages.fetchRemove(id) orelse return error.TestExpectedMessage;
            defer d.allocator.free(kv.value[0]);
            defer d.allocator.free(kv.value[1]);

            const expected = if (id == 101) test_reply_101_double_hash else test_reply_102;

            try std.testing.expectEqualStrings(expected, kv.value[1]);
        }

        try std.testing.expectEqual(0, d.messages.count());
    }
}

test "buildRawRpcElement" {
    const test_name = "buildRawRpcElement";

    const cases = [_]struct {
        name: []const u8,
        version: operation.Version,
        driver_options: Options,
        options: operation.RawRpcOptions,
        expected: []const u8,
    }{
        .{
            .name = "simple-1.0",
            .version = .version_1_0,
            .driver_options = .{},
            .options = .{
                .payload =
                \\<get-config><source><running></running></source></get-config>
                ,
            },
            .expected =
            \\<?xml version="1.0" encoding="UTF-8"?><rpc xmlns="urn:ietf:params:xml:ns:netconf:base:1.0" message-id="101"><get-config><source><running></running></source></get-config></rpc>
            \\]]>]]>
            ,
        },
        .{
            .name = "simple-1.1",
            .version = .version_1_1,
            .driver_options = .{},
            .options = .{
                .payload =
                \\<get-config><source><running></running></source></get-config>
                ,
            },
            .expected =
            \\#175
            \\<?xml version="1.0" encoding="UTF-8"?><rpc xmlns="urn:ietf:params:xml:ns:netconf:base:1.0" message-id="101"><get-config><source><running></running></source></get-config></rpc>
            \\##
            ,
        },
        .{
            .name = "simple-1.0-with-extra-namespaces",
            .version = .version_1_0,
            .driver_options = .{},
            .options = .{
                .payload =
                \\<get-config><source><running></running></source></get-config>
                ,
                .extra_namespaces = &[1][2][]const u8{
                    [2][]const u8{ "bar", "urn:example:bar" },
                },
            },
            .expected =
            \\<?xml version="1.0" encoding="UTF-8"?><rpc xmlns="urn:ietf:params:xml:ns:netconf:base:1.0" message-id="101" xmlns:bar="urn:example:bar"><get-config><source><running></running></source></get-config></rpc>
            \\]]>]]>
            ,
        },
        .{
            .name = "simple-1.1-with-extra-namespaces",
            .version = .version_1_1,
            .driver_options = .{},
            .options = .{
                .payload =
                \\<get-config><source><running></running></source></get-config>
                ,
                .extra_namespaces = &[1][2][]const u8{
                    [2][]const u8{ "bar", "urn:example:bar" },
                },
            },
            .expected =
            \\#203
            \\<?xml version="1.0" encoding="UTF-8"?><rpc xmlns="urn:ietf:params:xml:ns:netconf:base:1.0" message-id="101" xmlns:bar="urn:example:bar"><get-config><source><running></running></source></get-config></rpc>
            \\##
            ,
        },
        .{
            .name = "simple-1.0-with-prefix-and-extra-namespaces",
            .version = .version_1_0,
            .driver_options = .{},
            .options = .{
                .payload =
                \\<get-config><source><running></running></source></get-config>
                ,
                .base_namespace_prefix = "foo",
                .extra_namespaces = &[1][2][]const u8{
                    [2][]const u8{ "bar", "urn:example:bar" },
                },
            },
            .expected =
            \\<?xml version="1.0" encoding="UTF-8"?><foo:rpc xmlns:foo="urn:ietf:params:xml:ns:netconf:base:1.0" message-id="101" xmlns:bar="urn:example:bar"><get-config><source><running></running></source></get-config></foo:rpc>
            \\]]>]]>
            ,
        },
        .{
            .name = "simple-1.1-with-prefix-and-extra-namespaces",
            .version = .version_1_1,
            .driver_options = .{},
            .options = .{
                .payload =
                \\<get-config><source><running></running></source></get-config>
                ,
                .base_namespace_prefix = "foo",
                .extra_namespaces = &[1][2][]const u8{
                    [2][]const u8{ "bar", "urn:example:bar" },
                },
            },
            .expected =
            \\#215
            \\<?xml version="1.0" encoding="UTF-8"?><foo:rpc xmlns:foo="urn:ietf:params:xml:ns:netconf:base:1.0" message-id="101" xmlns:bar="urn:example:bar"><get-config><source><running></running></source></get-config></foo:rpc>
            \\##
            ,
        },
    };

    for (cases) |case| {
        const d = try Driver.init(
            std.testing.allocator,
            std.testing.io,
            "localhost",
            case.driver_options,
        );

        defer d.deinit();

        d.negotiated_version = case.version;

        const actual = try d.buildRawRpcElement(
            std.testing.allocator,
            case.options,
        );
        defer std.testing.allocator.free(actual);

        try test_helper.testStrResult(
            test_name,
            case.name,
            actual,
            case.expected,
        );
    }
}

test "buildGetConfigElem" {
    const test_name = "buildGetConfigElem";

    const cases = [_]struct {
        name: []const u8,
        version: operation.Version,
        driver_options: Options,
        options: operation.GetConfigOptions,
        expected: []const u8,
    }{
        .{
            .name = "simple-1.0",
            .version = .version_1_0,
            .driver_options = .{},
            .options = .{},
            .expected =
            \\<?xml version="1.0" encoding="UTF-8"?><rpc xmlns="urn:ietf:params:xml:ns:netconf:base:1.0" message-id="101"><get-config><source><running></running></source></get-config></rpc>
            \\]]>]]>
            ,
        },
        .{
            .name = "simple-1.1",
            .version = .version_1_1,
            .driver_options = .{},
            .options = .{},
            .expected =
            \\#175
            \\<?xml version="1.0" encoding="UTF-8"?><rpc xmlns="urn:ietf:params:xml:ns:netconf:base:1.0" message-id="101"><get-config><source><running></running></source></get-config></rpc>
            \\##
            ,
        },
        .{
            .name = "filtered-1.0",
            .version = .version_1_0,
            .driver_options = .{},
            .options = .{
                .filter = "<foo:interface/>",
                .filter_type = operation.FilterType.subtree,
            },
            .expected =
            \\<?xml version="1.0" encoding="UTF-8"?><rpc xmlns="urn:ietf:params:xml:ns:netconf:base:1.0" message-id="101"><get-config><source><running></running></source><filter type="subtree"><foo:interface/></filter></get-config></rpc>
            \\]]>]]>
            ,
        },
        .{
            .name = "filtered-1.1",
            .version = .version_1_1,
            .driver_options = .{},
            .options = .{
                .filter = "<foo:interface/>",
                .filter_type = operation.FilterType.subtree,
            },
            .expected =
            \\#223
            \\<?xml version="1.0" encoding="UTF-8"?><rpc xmlns="urn:ietf:params:xml:ns:netconf:base:1.0" message-id="101"><get-config><source><running></running></source><filter type="subtree"><foo:interface/></filter></get-config></rpc>
            \\##
            ,
        },
        .{
            .name = "filtered-1.0-with-defaults",
            .version = .version_1_0,
            .driver_options = .{},
            .options = .{
                .filter = "<foo:interface/>",
                .filter_type = operation.FilterType.subtree,
                .defaults_type = operation.DefaultsType.report_all,
            },
            .expected =
            \\<?xml version="1.0" encoding="UTF-8"?><rpc xmlns="urn:ietf:params:xml:ns:netconf:base:1.0" message-id="101"><get-config><source><running></running></source><filter type="subtree"><foo:interface/></filter><with-defaults xmlns="urn:ietf:params:xml:ns:yang:ietf-netconf-with-defaults">report-all</with-defaults></get-config></rpc>
            \\]]>]]>
            ,
        },
        .{
            .name = "filtered-1.1-with-defaults",
            .version = .version_1_1,
            .driver_options = .{},
            .options = .{
                .filter = "<foo:interface/>",
                .filter_type = operation.FilterType.subtree,
                .defaults_type = operation.DefaultsType.report_all,
            },
            .expected =
            \\#327
            \\<?xml version="1.0" encoding="UTF-8"?><rpc xmlns="urn:ietf:params:xml:ns:netconf:base:1.0" message-id="101"><get-config><source><running></running></source><filter type="subtree"><foo:interface/></filter><with-defaults xmlns="urn:ietf:params:xml:ns:yang:ietf-netconf-with-defaults">report-all</with-defaults></get-config></rpc>
            \\##
            ,
        },
        .{
            .name = "filtered-1.0-xpath",
            .version = .version_1_0,
            .driver_options = .{},
            .options = .{
                .filter = "/interfaces/interface[name='Management0']/state",
                .filter_type = operation.FilterType.xpath,
            },
            .expected =
            \\<?xml version="1.0" encoding="UTF-8"?><rpc xmlns="urn:ietf:params:xml:ns:netconf:base:1.0" message-id="101"><get-config><source><running></running></source><filter type="xpath" select="/interfaces/interface[name='Management0']/state"></filter></get-config></rpc>
            \\]]>]]>
            ,
        },
        .{
            .name = "filtered-1.1-xpath",
            .version = .version_1_1,
            .driver_options = .{},
            .options = .{
                .filter = "/interfaces/interface[name='Management0']/state",
                .filter_type = operation.FilterType.xpath,
            },
            .expected =
            \\#262
            \\<?xml version="1.0" encoding="UTF-8"?><rpc xmlns="urn:ietf:params:xml:ns:netconf:base:1.0" message-id="101"><get-config><source><running></running></source><filter type="xpath" select="/interfaces/interface[name='Management0']/state"></filter></get-config></rpc>
            \\##
            ,
        },
    };

    for (cases) |case| {
        const d = try Driver.init(
            std.testing.allocator,
            std.testing.io,
            "localhost",
            case.driver_options,
        );

        defer d.deinit();

        d.negotiated_version = case.version;

        const actual = try d.buildGetConfigElem(
            std.testing.allocator,
            case.options,
        );
        defer std.testing.allocator.free(actual);

        try test_helper.testStrResult(
            test_name,
            case.name,
            actual,
            case.expected,
        );
    }
}

test "findRootElement" {
    const cases = [_]struct {
        payload: []const u8,
        options: struct {
            valid_tag_names: []const []const u8 = &[_][]const u8{
                "config",
                "url",
            },
            want_namespaced_tag: bool = false,
        } = .{},
        expected: ?[]const u8 = "config",
    }{
        .{
            .payload = "<config><foo/></config>",
        },
        .{
            .payload = "<config/>",
        },
        .{
            .payload = "<config xmlns=\"urn:ietf:params:xml:ns:netconf:base:1.0\"><foo/></config>",
        },
        .{
            .payload = "<nc:config xmlns:nc=\"urn:ietf:params:xml:ns:netconf:base:1.0\"><foo/></nc:config>",
        },
        .{
            .payload = "\n\t  <config><foo/></config>",
        },
        .{
            .payload = "<?xml version=\"1.0\"?><config><foo/></config>",
        },
        .{
            .payload = "<!-- comment --> <config><foo/></config>",
        },
        .{
            .payload = "<url>file:///foo.xml</url>",
            .expected = "url",
        },
        .{
            .payload = "<configuration><foo/></configuration>",
            .expected = null,
        },
        .{
            .payload = "<config-text><foo/></config-text>",
            .expected = null,
        },
        .{
            .payload = "<interfaces><interface><config><foo/></config></interface></interfaces>",
            .expected = null,
        },
        .{
            .payload = "<top><config/></top>",
            .expected = null,
        },
        .{
            .payload = "",
            .expected = null,
        },
        .{
            .payload = "   ",
            .expected = null,
        },
        .{
            .payload = "not xml",
            .expected = null,
        },
        .{
            .payload = "<?xml version=\"1.0\"?>",
            .expected = null,
        },
        // the server hello use case
        .{
            .payload = "<nc:hello xmlns:nc=\"urn:ietf:params:xml:ns:netconf:base:1.0\">",
            .options = .{
                .valid_tag_names = &[_][]const u8{},
            },
            .expected = null,
        },
        .{
            .payload = "<nc:hello xmlns:nc=\"urn:ietf:params:xml:ns:netconf:base:1.0\">",
            .options = .{
                .valid_tag_names = &[_][]const u8{
                    "hello",
                },
            },
            .expected = "hello",
        },
        .{
            .payload = "<nc:hello xmlns:nc=\"urn:ietf:params:xml:ns:netconf:base:1.0\">",
            .options = .{
                .valid_tag_names = &[_][]const u8{
                    "hello",
                },
                .want_namespaced_tag = true,
            },
            .expected = "nc:hello",
        },
    };

    for (cases) |case| {
        if (case.expected) |expected| {
            try std.testing.expectEqualStrings(
                expected,
                Driver.findRootElement(
                    case.payload,
                    .{
                        .valid_tag_names = case.options.valid_tag_names,
                        .want_namespaced_tag = case.options.want_namespaced_tag,
                    },
                ).?,
            );
        } else {
            try std.testing.expectEqual(
                case.expected,
                Driver.findRootElement(
                    case.payload,
                    .{
                        .valid_tag_names = case.options.valid_tag_names,
                        .want_namespaced_tag = case.options.want_namespaced_tag,
                    },
                ),
            );
        }
    }
}

test "builEditConfigElem" {
    const test_name = "builEditConfigElem";

    const cases = [_]struct {
        name: []const u8,
        version: operation.Version,
        driver_options: Options,
        options: operation.EditConfigOptions,
        expected: []const u8,
    }{
        .{
            .name = "simple-1.0",
            .version = .version_1_0,
            .driver_options = .{},
            .options = operation.EditConfigOptions{
                .cancel = null,
                .config = "<top xmlns=\"http://example.com/schema/1.2/config\"><interface><name>Ethernet0/0</name></interface></top>",
                .target = operation.DatastoreType.running,
            },
            .expected =
            \\<?xml version="1.0" encoding="UTF-8"?><rpc xmlns="urn:ietf:params:xml:ns:netconf:base:1.0" message-id="101"><edit-config><target><running></running></target><config><top xmlns="http://example.com/schema/1.2/config"><interface><name>Ethernet0/0</name></interface></top></config></edit-config></rpc>
            \\]]>]]>
            ,
        },
        .{
            .name = "simple-1.1",
            .version = .version_1_1,
            .driver_options = .{},
            .options = operation.EditConfigOptions{
                .cancel = null,
                .config = "<top xmlns=\"http://example.com/schema/1.2/config\"><interface><name>Ethernet0/0</name></interface></top>",
                .target = operation.DatastoreType.running,
            },
            .expected =
            \\#297
            \\<?xml version="1.0" encoding="UTF-8"?><rpc xmlns="urn:ietf:params:xml:ns:netconf:base:1.0" message-id="101"><edit-config><target><running></running></target><config><top xmlns="http://example.com/schema/1.2/config"><interface><name>Ethernet0/0</name></interface></top></config></edit-config></rpc>
            \\##
            ,
        },
        .{
            .name = "1.1-with-defaults-operation",
            .version = .version_1_1,
            .driver_options = .{},
            .options = operation.EditConfigOptions{
                .cancel = null,
                .config = "<top xmlns=\"http://example.com/schema/1.2/config\"><interface><name>Ethernet0/0</name></interface></top>",
                .target = operation.DatastoreType.running,
                .default_operation = operation.DefaultOperation.merge,
            },
            .expected =
            \\#341
            \\<?xml version="1.0" encoding="UTF-8"?><rpc xmlns="urn:ietf:params:xml:ns:netconf:base:1.0" message-id="101"><edit-config><target><running></running></target><default-operation>merge</default-operation><config><top xmlns="http://example.com/schema/1.2/config"><interface><name>Ethernet0/0</name></interface></top></config></edit-config></rpc>
            \\##
            ,
        },
        .{
            .name = "1.1-with-test-option",
            .version = .version_1_1,
            .driver_options = .{},
            .options = operation.EditConfigOptions{
                .cancel = null,
                .config = "<top xmlns=\"http://example.com/schema/1.2/config\"><interface><name>Ethernet0/0</name></interface></top>",
                .target = operation.DatastoreType.running,
                .test_option = operation.TestOption.set,
            },
            .expected =
            \\#327
            \\<?xml version="1.0" encoding="UTF-8"?><rpc xmlns="urn:ietf:params:xml:ns:netconf:base:1.0" message-id="101"><edit-config><target><running></running></target><test-option>set</test-option><config><top xmlns="http://example.com/schema/1.2/config"><interface><name>Ethernet0/0</name></interface></top></config></edit-config></rpc>
            \\##
            ,
        },
        .{
            .name = "1.1-with-error-option",
            .version = .version_1_1,
            .driver_options = .{},
            .options = operation.EditConfigOptions{
                .cancel = null,
                .config = "<top xmlns=\"http://example.com/schema/1.2/config\"><interface><name>Ethernet0/0</name></interface></top>",
                .target = operation.DatastoreType.running,
                .error_option = operation.ErrorOption.continue_on_error,
            },
            .expected =
            \\#343
            \\<?xml version="1.0" encoding="UTF-8"?><rpc xmlns="urn:ietf:params:xml:ns:netconf:base:1.0" message-id="101"><edit-config><target><running></running></target><error-option>continue-on-error</error-option><config><top xmlns="http://example.com/schema/1.2/config"><interface><name>Ethernet0/0</name></interface></top></config></edit-config></rpc>
            \\##
            ,
        },
        .{
            .name = "user-supplied-config-elem",
            .version = .version_1_0,
            .driver_options = .{},
            .options = operation.EditConfigOptions{
                .cancel = null,
                .config = "<config xmlns:nc=\"urn:ietf:params:xml:ns:netconf:base:1.0\"><top xmlns=\"http://example.com/schema/1.2/config\"><interface nc:operation=\"delete\"><name>Ethernet0/0</name></interface></top></config>",
                .target = operation.DatastoreType.running,
            },
            .expected =
            \\<?xml version="1.0" encoding="UTF-8"?><rpc xmlns="urn:ietf:params:xml:ns:netconf:base:1.0" message-id="101"><edit-config><target><running></running></target><config xmlns:nc="urn:ietf:params:xml:ns:netconf:base:1.0"><top xmlns="http://example.com/schema/1.2/config"><interface nc:operation="delete"><name>Ethernet0/0</name></interface></top></config></edit-config></rpc>
            \\]]>]]>
            ,
        },
        .{
            .name = "user-supplied-prefixed-config-elem-with-leading-whitespace",
            .version = .version_1_0,
            .driver_options = .{},
            .options = operation.EditConfigOptions{
                .cancel = null,
                .config = "\n  <nc:config xmlns:nc=\"urn:ietf:params:xml:ns:netconf:base:1.0\"><top xmlns=\"http://example.com/schema/1.2/config\"><interface><name>Ethernet0/0</name></interface></top></nc:config>",
                .target = operation.DatastoreType.running,
            },
            .expected =
            \\<?xml version="1.0" encoding="UTF-8"?><rpc xmlns="urn:ietf:params:xml:ns:netconf:base:1.0" message-id="101"><edit-config><target><running></running></target>
            \\  <nc:config xmlns:nc="urn:ietf:params:xml:ns:netconf:base:1.0"><top xmlns="http://example.com/schema/1.2/config"><interface><name>Ethernet0/0</name></interface></top></nc:config></edit-config></rpc>
            \\]]>]]>
            ,
        },
        .{
            .name = "user-supplied-url-elem",
            .version = .version_1_0,
            .driver_options = .{},
            .options = operation.EditConfigOptions{
                .cancel = null,
                .config = "<url>file:///config.xml</url>",
                .target = operation.DatastoreType.running,
            },
            .expected =
            \\<?xml version="1.0" encoding="UTF-8"?><rpc xmlns="urn:ietf:params:xml:ns:netconf:base:1.0" message-id="101"><edit-config><target><running></running></target><url>file:///config.xml</url></edit-config></rpc>
            \\]]>]]>
            ,
        },
        .{
            .name = "nested-config-elem-still-wrapped",
            .version = .version_1_0,
            .driver_options = .{},
            .options = operation.EditConfigOptions{
                .cancel = null,
                .config = "<interfaces xmlns=\"http://openconfig.net/yang/interfaces\"><interface><name>Ethernet0/0</name><config><name>Ethernet0/0</name></config></interface></interfaces>",
                .target = operation.DatastoreType.running,
            },
            .expected =
            \\<?xml version="1.0" encoding="UTF-8"?><rpc xmlns="urn:ietf:params:xml:ns:netconf:base:1.0" message-id="101"><edit-config><target><running></running></target><config><interfaces xmlns="http://openconfig.net/yang/interfaces"><interface><name>Ethernet0/0</name><config><name>Ethernet0/0</name></config></interface></interfaces></config></edit-config></rpc>
            \\]]>]]>
            ,
        },
        .{
            .name = "configuration-elem-still-wrapped",
            .version = .version_1_0,
            .driver_options = .{},
            .options = operation.EditConfigOptions{
                .cancel = null,
                .config = "<configuration><system><host-name>foo</host-name></system></configuration>",
                .target = operation.DatastoreType.running,
            },
            .expected =
            \\<?xml version="1.0" encoding="UTF-8"?><rpc xmlns="urn:ietf:params:xml:ns:netconf:base:1.0" message-id="101"><edit-config><target><running></running></target><config><configuration><system><host-name>foo</host-name></system></configuration></config></edit-config></rpc>
            \\]]>]]>
            ,
        },
    };

    for (cases) |case| {
        const d = try Driver.init(
            std.testing.allocator,
            std.testing.io,
            "localhost",
            case.driver_options,
        );

        defer d.deinit();

        d.negotiated_version = case.version;

        const actual = try d.buildEditConfigElem(
            std.testing.allocator,
            case.options,
        );
        defer std.testing.allocator.free(actual);

        try test_helper.testStrResult(
            test_name,
            case.name,
            actual,
            case.expected,
        );
    }
}

test "builCopyConfigElem" {
    const test_name = "builCopyConfigElem";

    const cases = [_]struct {
        name: []const u8,
        version: operation.Version,
        driver_options: Options,
        options: operation.CopyConfigOptions,
        expected: []const u8,
    }{
        .{
            .name = "simple-1.0",
            .version = .version_1_0,
            .driver_options = .{},
            .options = .{},
            .expected =
            \\<?xml version="1.0" encoding="UTF-8"?><rpc xmlns="urn:ietf:params:xml:ns:netconf:base:1.0" message-id="101"><copy-config><source><running></running></source><target><startup></startup></target></copy-config></rpc>
            \\]]>]]>
            ,
        },
        .{
            .name = "simple-1.1",
            .version = .version_1_1,
            .driver_options = .{},
            .options = .{},
            .expected =
            \\#213
            \\<?xml version="1.0" encoding="UTF-8"?><rpc xmlns="urn:ietf:params:xml:ns:netconf:base:1.0" message-id="101"><copy-config><source><running></running></source><target><startup></startup></target></copy-config></rpc>
            \\##
            ,
        },
    };

    for (cases) |case| {
        const d = try Driver.init(
            std.testing.allocator,
            std.testing.io,
            "localhost",
            case.driver_options,
        );

        defer d.deinit();

        d.negotiated_version = case.version;

        const actual = try d.buildCopyConfigElem(
            std.testing.allocator,
            case.options,
        );
        defer std.testing.allocator.free(actual);

        try test_helper.testStrResult(
            test_name,
            case.name,
            actual,
            case.expected,
        );
    }
}

test "builDeleteConfigElem" {
    const test_name = "builDeleteConfigElem";

    const cases = [_]struct {
        name: []const u8,
        version: operation.Version,
        driver_options: Options,
        options: operation.DeleteConfigOptions,
        expected: []const u8,
    }{
        .{
            .name = "simple-1.0",
            .version = .version_1_0,
            .driver_options = .{},
            .options = .{},
            .expected =
            \\<?xml version="1.0" encoding="UTF-8"?><rpc xmlns="urn:ietf:params:xml:ns:netconf:base:1.0" message-id="101"><delete-config><target><running></running></target></delete-config></rpc>
            \\]]>]]>
            ,
        },
        .{
            .name = "simple-1.1",
            .version = .version_1_1,
            .driver_options = .{},
            .options = .{},
            .expected =
            \\#181
            \\<?xml version="1.0" encoding="UTF-8"?><rpc xmlns="urn:ietf:params:xml:ns:netconf:base:1.0" message-id="101"><delete-config><target><running></running></target></delete-config></rpc>
            \\##
            ,
        },
    };

    for (cases) |case| {
        const d = try Driver.init(
            std.testing.allocator,
            std.testing.io,
            "localhost",
            case.driver_options,
        );

        defer d.deinit();

        d.negotiated_version = case.version;

        const actual = try d.buildDeleteConfigElem(
            std.testing.allocator,
            case.options,
        );
        defer std.testing.allocator.free(actual);

        try test_helper.testStrResult(
            test_name,
            case.name,
            actual,
            case.expected,
        );
    }
}

test "buildLockElem" {
    const test_name = "buildLockElem";

    const cases = [_]struct {
        name: []const u8,
        version: operation.Version,
        driver_options: Options,
        options: operation.LockUnlockOptions,
        expected: []const u8,
    }{
        .{
            .name = "simple-1.0",
            .version = .version_1_0,
            .driver_options = .{},
            .options = .{},
            .expected =
            \\<?xml version="1.0" encoding="UTF-8"?><rpc xmlns="urn:ietf:params:xml:ns:netconf:base:1.0" message-id="101"><lock><target><running></running></target></lock></rpc>
            \\]]>]]>
            ,
        },
        .{
            .name = "simple-1.1",
            .version = .version_1_1,
            .driver_options = .{},
            .options = .{},
            .expected =
            \\#163
            \\<?xml version="1.0" encoding="UTF-8"?><rpc xmlns="urn:ietf:params:xml:ns:netconf:base:1.0" message-id="101"><lock><target><running></running></target></lock></rpc>
            \\##
            ,
        },
    };

    for (cases) |case| {
        const d = try Driver.init(
            std.testing.allocator,
            std.testing.io,
            "localhost",
            case.driver_options,
        );

        defer d.deinit();

        d.negotiated_version = case.version;

        const actual = try d.buildLockElem(
            std.testing.allocator,
            case.options,
        );
        defer std.testing.allocator.free(actual);

        try test_helper.testStrResult(
            test_name,
            case.name,
            actual,
            case.expected,
        );
    }
}

test "buildUnlockElem" {
    const test_name = "buildUnlockElem";

    const cases = [_]struct {
        name: []const u8,
        version: operation.Version,
        driver_options: Options,
        options: operation.LockUnlockOptions,
        expected: []const u8,
    }{
        .{
            .name = "simple-1.0",
            .version = .version_1_0,
            .driver_options = .{},
            .options = .{},
            .expected =
            \\<?xml version="1.0" encoding="UTF-8"?><rpc xmlns="urn:ietf:params:xml:ns:netconf:base:1.0" message-id="101"><unlock><target><running></running></target></unlock></rpc>
            \\]]>]]>
            ,
        },
        .{
            .name = "simple-1.1",
            .version = .version_1_1,
            .driver_options = .{},
            .options = .{},
            .expected =
            \\#167
            \\<?xml version="1.0" encoding="UTF-8"?><rpc xmlns="urn:ietf:params:xml:ns:netconf:base:1.0" message-id="101"><unlock><target><running></running></target></unlock></rpc>
            \\##
            ,
        },
    };

    for (cases) |case| {
        const d = try Driver.init(
            std.testing.allocator,
            std.testing.io,
            "localhost",
            case.driver_options,
        );

        defer d.deinit();

        d.negotiated_version = case.version;

        const actual = try d.buildUnlockElem(
            std.testing.allocator,
            case.options,
        );
        defer std.testing.allocator.free(actual);

        try test_helper.testStrResult(
            test_name,
            case.name,
            actual,
            case.expected,
        );
    }
}

test "buildGetElem" {
    const test_name = "buildGetElem";

    const cases = [_]struct {
        name: []const u8,
        version: operation.Version,
        driver_options: Options,
        options: operation.GetOptions,
        expected: []const u8,
    }{
        .{
            .name = "simple-1.0",
            .version = .version_1_0,
            .driver_options = .{},
            .options = .{},
            .expected =
            \\<?xml version="1.0" encoding="UTF-8"?><rpc xmlns="urn:ietf:params:xml:ns:netconf:base:1.0" message-id="101"><get></get></rpc>
            \\]]>]]>
            ,
        },
        .{
            .name = "simple-1.1",
            .version = .version_1_1,
            .driver_options = .{},
            .options = .{},
            .expected =
            \\#125
            \\<?xml version="1.0" encoding="UTF-8"?><rpc xmlns="urn:ietf:params:xml:ns:netconf:base:1.0" message-id="101"><get></get></rpc>
            \\##
            ,
        },
    };

    for (cases) |case| {
        const d = try Driver.init(
            std.testing.allocator,
            std.testing.io,
            "localhost",
            case.driver_options,
        );

        defer d.deinit();

        d.negotiated_version = case.version;

        const actual = try d.buildGetElem(
            std.testing.allocator,
            case.options,
        );
        defer std.testing.allocator.free(actual);

        try test_helper.testStrResult(
            test_name,
            case.name,
            actual,
            case.expected,
        );
    }
}

test "buildCloseSessionElem" {
    const test_name = "buildCloseSessionElem";

    const cases = [_]struct {
        name: []const u8,
        version: operation.Version,
        driver_options: Options,
        options: operation.CloseSessionOptions,
        expected: []const u8,
    }{
        .{
            .name = "simple-1.0",
            .version = .version_1_0,
            .driver_options = .{},
            .options = .{},
            .expected =
            \\<?xml version="1.0" encoding="UTF-8"?><rpc xmlns="urn:ietf:params:xml:ns:netconf:base:1.0" message-id="101"><close-session></close-session></rpc>
            \\]]>]]>
            ,
        },
        .{
            .name = "simple-1.1",
            .version = .version_1_1,
            .driver_options = .{},
            .options = .{},
            .expected =
            \\#145
            \\<?xml version="1.0" encoding="UTF-8"?><rpc xmlns="urn:ietf:params:xml:ns:netconf:base:1.0" message-id="101"><close-session></close-session></rpc>
            \\##
            ,
        },
    };

    for (cases) |case| {
        const d = try Driver.init(
            std.testing.allocator,
            std.testing.io,
            "localhost",
            case.driver_options,
        );

        defer d.deinit();

        d.negotiated_version = case.version;

        const actual = try d.buildCloseSessionElem(
            std.testing.allocator,
            case.options,
        );
        defer std.testing.allocator.free(actual);

        try test_helper.testStrResult(
            test_name,
            case.name,
            actual,
            case.expected,
        );
    }
}

test "buildKillSessionElem" {
    const test_name = "buildKillSessionElem";

    const cases = [_]struct {
        name: []const u8,
        version: operation.Version,
        driver_options: Options,
        options: operation.KillSessionOptions,
        expected: []const u8,
    }{
        .{
            .name = "simple-1.0",
            .version = .version_1_0,
            .driver_options = .{},
            .options = operation.KillSessionOptions{
                .cancel = null,
                .session_id = 1234,
            },
            .expected =
            \\<?xml version="1.0" encoding="UTF-8"?><rpc xmlns="urn:ietf:params:xml:ns:netconf:base:1.0" message-id="101"><kill-session><session-id>1234</session-id></kill-session></rpc>
            \\]]>]]>
            ,
        },
        .{
            .name = "simple-1.1",
            .version = .version_1_1,
            .driver_options = .{},
            .options = operation.KillSessionOptions{
                .cancel = null,
                .session_id = 1234,
            },
            .expected =
            \\#172
            \\<?xml version="1.0" encoding="UTF-8"?><rpc xmlns="urn:ietf:params:xml:ns:netconf:base:1.0" message-id="101"><kill-session><session-id>1234</session-id></kill-session></rpc>
            \\##
            ,
        },
    };

    for (cases) |case| {
        const d = try Driver.init(
            std.testing.allocator,
            std.testing.io,
            "localhost",
            case.driver_options,
        );

        defer d.deinit();

        d.negotiated_version = case.version;

        const actual = try d.buildKillSessionElem(
            std.testing.allocator,
            case.options,
        );
        defer std.testing.allocator.free(actual);

        try test_helper.testStrResult(
            test_name,
            case.name,
            actual,
            case.expected,
        );
    }
}

test "buildCommitElem" {
    const test_name = "buildCommitElem";

    const cases = [_]struct {
        name: []const u8,
        version: operation.Version,
        driver_options: Options,
        options: operation.CommitOptions,
        expected: []const u8,
    }{
        .{
            .name = "simple-1.0",
            .version = .version_1_0,
            .driver_options = .{},
            .options = .{},
            .expected =
            \\<?xml version="1.0" encoding="UTF-8"?><rpc xmlns="urn:ietf:params:xml:ns:netconf:base:1.0" message-id="101"><commit></commit></rpc>
            \\]]>]]>
            ,
        },
        .{
            .name = "simple-1.1",
            .version = .version_1_1,
            .driver_options = .{},
            .options = .{},
            .expected =
            \\#131
            \\<?xml version="1.0" encoding="UTF-8"?><rpc xmlns="urn:ietf:params:xml:ns:netconf:base:1.0" message-id="101"><commit></commit></rpc>
            \\##
            ,
        },
    };

    for (cases) |case| {
        const d = try Driver.init(
            std.testing.allocator,
            std.testing.io,
            "localhost",
            case.driver_options,
        );

        defer d.deinit();

        d.negotiated_version = case.version;

        const actual = try d.buildCommitElem(
            std.testing.allocator,
            case.options,
        );
        defer std.testing.allocator.free(actual);

        try test_helper.testStrResult(
            test_name,
            case.name,
            actual,
            case.expected,
        );
    }
}

test "buildDiscardElem" {
    const test_name = "buildDiscardElem";

    const cases = [_]struct {
        name: []const u8,
        version: operation.Version,
        driver_options: Options,
        options: operation.DiscardOptions,
        expected: []const u8,
    }{
        .{
            .name = "simple-1.0",
            .version = .version_1_0,
            .driver_options = .{},
            .options = .{},
            .expected =
            \\<?xml version="1.0" encoding="UTF-8"?><rpc xmlns="urn:ietf:params:xml:ns:netconf:base:1.0" message-id="101"><discard-changes></discard-changes></rpc>
            \\]]>]]>
            ,
        },
        .{
            .name = "simple-1.1",
            .version = .version_1_1,
            .driver_options = .{},
            .options = .{},
            .expected =
            \\#149
            \\<?xml version="1.0" encoding="UTF-8"?><rpc xmlns="urn:ietf:params:xml:ns:netconf:base:1.0" message-id="101"><discard-changes></discard-changes></rpc>
            \\##
            ,
        },
    };

    for (cases) |case| {
        const d = try Driver.init(
            std.testing.allocator,
            std.testing.io,
            "localhost",
            case.driver_options,
        );

        defer d.deinit();

        d.negotiated_version = case.version;

        const actual = try d.buildDiscardElem(
            std.testing.allocator,
            case.options,
        );
        defer std.testing.allocator.free(actual);

        try test_helper.testStrResult(
            test_name,
            case.name,
            actual,
            case.expected,
        );
    }
}

test "buildCancelCommitElem" {
    const test_name = "buildCancelCommitElem";

    const cases = [_]struct {
        name: []const u8,
        version: operation.Version,
        driver_options: Options,
        options: operation.CancelCommitOptions,
        expected: []const u8,
    }{
        .{
            .name = "simple-1.0",
            .version = .version_1_0,
            .driver_options = .{},
            .options = .{},
            .expected =
            \\<?xml version="1.0" encoding="UTF-8"?><rpc xmlns="urn:ietf:params:xml:ns:netconf:base:1.0" message-id="101"><cancel-commit></cancel-commit></rpc>
            \\]]>]]>
            ,
        },
        .{
            .name = "simple-1.1",
            .version = .version_1_1,
            .driver_options = .{},
            .options = .{},
            .expected =
            \\#145
            \\<?xml version="1.0" encoding="UTF-8"?><rpc xmlns="urn:ietf:params:xml:ns:netconf:base:1.0" message-id="101"><cancel-commit></cancel-commit></rpc>
            \\##
            ,
        },
        .{
            .name = "persist-id",
            .version = .version_1_1,
            .driver_options = .{},
            .options = .{
                .persist_id = "1234",
            },
            .expected =
            \\#174
            \\<?xml version="1.0" encoding="UTF-8"?><rpc xmlns="urn:ietf:params:xml:ns:netconf:base:1.0" message-id="101"><cancel-commit><persist-id>1234</persist-id></cancel-commit></rpc>
            \\##
            ,
        },
    };

    for (cases) |case| {
        const d = try Driver.init(
            std.testing.allocator,
            std.testing.io,
            "localhost",
            case.driver_options,
        );

        defer d.deinit();

        d.negotiated_version = case.version;

        const actual = try d.buildCancelCommitElem(
            std.testing.allocator,
            case.options,
        );
        defer std.testing.allocator.free(actual);

        try test_helper.testStrResult(
            test_name,
            case.name,
            actual,
            case.expected,
        );
    }
}

test "buildValidateElem" {
    const test_name = "buildValidateElem";

    const cases = [_]struct {
        name: []const u8,
        version: operation.Version,
        driver_options: Options,
        options: operation.ValidateOptions,
        expected: []const u8,
    }{
        .{
            .name = "simple-1.0",
            .version = .version_1_0,
            .driver_options = .{},
            .options = .{},
            .expected =
            \\<?xml version="1.0" encoding="UTF-8"?><rpc xmlns="urn:ietf:params:xml:ns:netconf:base:1.0" message-id="101"><validate><source><running></running></source></validate></rpc>
            \\]]>]]>
            ,
        },
        .{
            .name = "simple-1.1",
            .version = .version_1_1,
            .driver_options = .{},
            .options = .{},
            .expected =
            \\#171
            \\<?xml version="1.0" encoding="UTF-8"?><rpc xmlns="urn:ietf:params:xml:ns:netconf:base:1.0" message-id="101"><validate><source><running></running></source></validate></rpc>
            \\##
            ,
        },
    };

    for (cases) |case| {
        const d = try Driver.init(
            std.testing.allocator,
            std.testing.io,
            "localhost",
            case.driver_options,
        );

        defer d.deinit();

        d.negotiated_version = case.version;

        const actual = try d.buildValidateElem(
            std.testing.allocator,
            case.options,
        );
        defer std.testing.allocator.free(actual);

        try test_helper.testStrResult(
            test_name,
            case.name,
            actual,
            case.expected,
        );
    }
}

test "buildGetSchemaElem" {
    const test_name = "buildGetSchemaElem";

    const cases = [_]struct {
        name: []const u8,
        version: operation.Version,
        driver_options: Options,
        options: operation.GetSchemaOptions,
        expected: []const u8,
    }{
        .{
            .name = "simple-1.0",
            .version = .version_1_0,
            .driver_options = .{},
            .options = .{
                .identifier = "foo",
            },
            .expected =
            \\<?xml version="1.0" encoding="UTF-8"?><rpc xmlns="urn:ietf:params:xml:ns:netconf:base:1.0" message-id="101"><get-schema xmlns="urn:ietf:params:xml:ns:yang:ietf-netconf-monitoring"><identifier>foo</identifier><format>yang</format></get-schema></rpc>
            \\]]>]]>
            ,
        },
        .{
            .name = "simple-1.1",
            .version = .version_1_1,
            .driver_options = .{},
            .options = .{
                .identifier = "foo",
            },
            .expected =
            \\#248
            \\<?xml version="1.0" encoding="UTF-8"?><rpc xmlns="urn:ietf:params:xml:ns:netconf:base:1.0" message-id="101"><get-schema xmlns="urn:ietf:params:xml:ns:yang:ietf-netconf-monitoring"><identifier>foo</identifier><format>yang</format></get-schema></rpc>
            \\##
            ,
        },
    };

    for (cases) |case| {
        const d = try Driver.init(
            std.testing.allocator,
            std.testing.io,
            "localhost",
            case.driver_options,
        );

        defer d.deinit();

        d.negotiated_version = case.version;

        const actual = try d.buildGetSchemaElem(
            std.testing.allocator,
            case.options,
        );
        defer std.testing.allocator.free(actual);

        try test_helper.testStrResult(
            test_name,
            case.name,
            actual,
            case.expected,
        );
    }
}

test "buildGetDataElem" {
    const test_name = "buildGetDataElem";

    const cases = [_]struct {
        name: []const u8,
        version: operation.Version,
        driver_options: Options,
        options: operation.GetDataOptions,
        expected: []const u8,
    }{
        .{
            .name = "simple-1.0",
            .version = .version_1_0,
            .driver_options = .{},
            .options = .{},
            .expected =
            \\<?xml version="1.0" encoding="UTF-8"?><rpc xmlns="urn:ietf:params:xml:ns:netconf:base:1.0" message-id="101"><get-data xmlns="urn:ietf:params:xml:ns:yang:ietf-netconf-nmda" xmlns:ds="urn:ietf:params:xml:ns:yang:ietf-datastores" xmlns:or="urn:ietf:params:xml:ns:yang:ietf-origin"><datastore>ds:running</datastore></get-data></rpc>
            \\]]>]]>
            ,
        },
        .{
            .name = "simple-1.1",
            .version = .version_1_1,
            .driver_options = .{},
            .options = .{},
            .expected =
            \\#328
            \\<?xml version="1.0" encoding="UTF-8"?><rpc xmlns="urn:ietf:params:xml:ns:netconf:base:1.0" message-id="101"><get-data xmlns="urn:ietf:params:xml:ns:yang:ietf-netconf-nmda" xmlns:ds="urn:ietf:params:xml:ns:yang:ietf-datastores" xmlns:or="urn:ietf:params:xml:ns:yang:ietf-origin"><datastore>ds:running</datastore></get-data></rpc>
            \\##
            ,
        },
    };

    for (cases) |case| {
        const d = try Driver.init(
            std.testing.allocator,
            std.testing.io,
            "localhost",
            case.driver_options,
        );

        defer d.deinit();

        d.negotiated_version = case.version;

        const actual = try d.buildGetDataElem(
            std.testing.allocator,
            case.options,
        );
        defer std.testing.allocator.free(actual);

        try test_helper.testStrResult(
            test_name,
            case.name,
            actual,
            case.expected,
        );
    }
}

test "builEditDataElem" {
    const test_name = "buildEditDataElem";

    const cases = [_]struct {
        name: []const u8,
        version: operation.Version,
        driver_options: Options,
        options: operation.EditDataOptions,
        expected: []const u8,
    }{
        .{
            .name = "simple-1.0",
            .version = .version_1_0,
            .driver_options = .{},
            .options = .{
                .edit_content = "foo",
            },
            .expected =
            \\<?xml version="1.0" encoding="UTF-8"?><rpc xmlns="urn:ietf:params:xml:ns:netconf:base:1.0" message-id="101"><edit-data xmlns="urn:ietf:params:xml:ns:yang:ietf-netconf-nmda" xmlns:ds="urn:ietf:params:xml:ns:yang:ietf-datastores"><datastore>ds:running</datastore><config>foo</config></edit-data></rpc>
            \\]]>]]>
            ,
        },
        .{
            .name = "simple-1.1",
            .version = .version_1_1,
            .driver_options = .{},
            .options = .{
                .edit_content = "foo",
            },
            .expected =
            \\#299
            \\<?xml version="1.0" encoding="UTF-8"?><rpc xmlns="urn:ietf:params:xml:ns:netconf:base:1.0" message-id="101"><edit-data xmlns="urn:ietf:params:xml:ns:yang:ietf-netconf-nmda" xmlns:ds="urn:ietf:params:xml:ns:yang:ietf-datastores"><datastore>ds:running</datastore><config>foo</config></edit-data></rpc>
            \\##
            ,
        },
        .{
            .name = "default-operation",
            .version = .version_1_1,
            .driver_options = .{},
            .options = .{
                .edit_content = "foo",
                .default_operation = operation.DefaultOperation.merge,
            },
            .expected =
            \\#343
            \\<?xml version="1.0" encoding="UTF-8"?><rpc xmlns="urn:ietf:params:xml:ns:netconf:base:1.0" message-id="101"><edit-data xmlns="urn:ietf:params:xml:ns:yang:ietf-netconf-nmda" xmlns:ds="urn:ietf:params:xml:ns:yang:ietf-datastores"><datastore>ds:running</datastore><default-operation>merge</default-operation><config>foo</config></edit-data></rpc>
            \\##
            ,
        },
    };

    for (cases) |case| {
        const d = try Driver.init(
            std.testing.allocator,
            std.testing.io,
            "localhost",
            case.driver_options,
        );

        defer d.deinit();

        d.negotiated_version = case.version;

        const actual = try d.buildEditDataElem(
            std.testing.allocator,
            case.options,
        );
        defer std.testing.allocator.free(actual);

        try test_helper.testStrResult(
            test_name,
            case.name,
            actual,
            case.expected,
        );
    }
}

test "builActionElem" {
    const test_name = "builActionElem";

    const cases = [_]struct {
        name: []const u8,
        version: operation.Version,
        driver_options: Options,
        options: operation.ActionOptions,
        expected: []const u8,
    }{
        .{
            .name = "simple-1.0",
            .version = .version_1_0,
            .driver_options = .{},
            .options = .{
                .action = "foo",
            },
            .expected =
            \\<?xml version="1.0" encoding="UTF-8"?><rpc xmlns="urn:ietf:params:xml:ns:netconf:base:1.0" message-id="101"><action xmlns="urn:ietf:params:xml:ns:yang:1">foo</action></rpc>
            \\]]>]]>
            ,
        },
        .{
            .name = "simple-1.1",
            .version = .version_1_1,
            .driver_options = .{},
            .options = .{
                .action = "foo",
            },
            .expected =
            \\#172
            \\<?xml version="1.0" encoding="UTF-8"?><rpc xmlns="urn:ietf:params:xml:ns:netconf:base:1.0" message-id="101"><action xmlns="urn:ietf:params:xml:ns:yang:1">foo</action></rpc>
            \\##
            ,
        },
    };

    for (cases) |case| {
        const d = try Driver.init(
            std.testing.allocator,
            std.testing.io,
            "localhost",
            case.driver_options,
        );

        defer d.deinit();

        d.negotiated_version = case.version;

        const actual = try d.buildActionElem(
            std.testing.allocator,
            case.options,
        );
        defer std.testing.allocator.free(actual);

        try test_helper.testStrResult(
            test_name,
            case.name,
            actual,
            case.expected,
        );
    }
}

test "processReadCallbackBufContainsCompleteDelim" {
    const cases = [_]struct {
        name: []const u8,
        content: []const u8,
        read_n: usize,
        expected: bool,
    }{
        .{
            .name = "simple",
            .content =
            \\ <vlan-id>100</vlan-id><config><vlan-id>100</vlan-id><name>ADM</name></config></vlan><vlan><vlan-id>101</vlan-id><config><vlan-id>101</vlan-id><name>BOUCLE_CXR</name></config></vlan><vlan><vlan-id>666</vlan-id><config><vlan-id>666</vlan-id><name>DISCARD</name></config></vlan><vlan><vlan-id>1000</vlan-id><config><vlan-id>1000</vlan-id><name>NATIVE</name></config></vlan></vlans></data></rpc-reply>
            \\ ##
            \\
            ,
            .read_n = 100,
            .expected = true,
        },
        .{
            .name = "mismatch before end",
            .content = "#x#\n",
            .read_n = 4,
            .expected = false,
        },
    };

    for (cases) |case| {
        var message_buf: std.ArrayList(u8) = .empty;
        defer message_buf.deinit(std.testing.allocator);

        try message_buf.appendSlice(std.testing.allocator, case.content);

        const actual = try Driver.processReadCallbackBufContainsCompleteDelim(
            case.read_n,
            message_buf,
            delimiter_version_1_1,
        );

        try std.testing.expectEqual(case.expected, actual);
    }
}

test "refAllDecls" {
    std.testing.refAllDecls(Driver);
}

fn driverInitForAllocFailures(allocator: std.mem.Allocator) !void {
    const d = try Driver.init(
        allocator,
        std.testing.io,
        "localhost",
        .{},
    );

    d.deinit();
}

test "driverInitAllocationFailures" {
    try std.testing.checkAllAllocationFailures(
        std.testing.allocator,
        driverInitForAllocFailures,
        .{},
    );
}

fn optionsInitForAllocFailures(allocator: std.mem.Allocator) !void {
    // options w/ the owned field populated so allocation failures exercise the partial-failure
    // cleanup path (and would catch any invalid free of caller owned memory)
    const o = try Options.init(
        allocator,
        .{
            .error_tag = "custom-error-tag",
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
