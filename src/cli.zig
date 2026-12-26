const std = @import("std");

const auth = @import("auth.zig");
const bytes = @import("bytes.zig");
const bytes_check = @import("bytes-check.zig");
const errors = @import("errors.zig");
const logging = @import("logging.zig");
const mode = @import("cli-mode.zig");
const operation = @import("cli-operation.zig");
const platform = @import("cli-platform.zig");
const re = @import("re.zig");
const result = @import("cli-result.zig");
const session = @import("session.zig");
const transport = @import("transport.zig");

/// The default/standard ssh port.
const default_ssh_port: u16 = 22;
/// The default/standard telnet port.
const default_telnet_port: u16 = 23;

/// The default definition string.
const default_definition_string =
    \\---
    \\prompt_pattern: '^.*[>#$]\s?+$'
    \\default_mode: 'cli'
    \\modes:
    \\  - name: 'cli'
    \\    prompt_pattern: '^.*[>#$]\s?+$'
    \\on_close_instructions:
    \\  - write:
    \\      input: 'exit'
;

/// An enum representing possible sources for a (cli) definition.
pub const DefinitionSource = union(enum) {
    string: []const u8,
    file: []const u8,
    // ownership note: string fields of the given definition are *copied*, but its modes map and
    // any bound on open/close callbacks are *adopted* by the driver's definition -- once
    // Driver.init has been called do not deinit or reuse the given definition. the only
    // exception is when Driver.init fails while loading the definition itself (before the
    // driver's own cleanup takes over), in which case the caller still owns those resources.
    definition: *platform.Definition,
};

/// Options for the cli driver, driven from a config struct.
pub const Options = struct {
    definition: DefinitionSource = .{
        .string = default_definition_string,
    },
    logger: ?logging.Logger = null,
    port: ?u16 = null,
    auth: auth.Options = .{},
    session: session.Options = .{},
    transport: transport.Options = .{
        .bin = .{},
    },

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

/// The cli "driver" -- the thing that drives a cli (telnet/ssh/etc.) connection.
pub const Driver = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    log: logging.Logger,
    definition: platform.Definition,
    host: []const u8,
    port: u16 = default_ssh_port,
    session: session.Session,
    current_mode: []const u8 = mode.unknown_mode,

    last_error: errors.LastError = .{},

    /// Initialize the cli driver.
    pub fn init(
        allocator: std.mem.Allocator,
        io: std.Io,
        host: []const u8,
        options: Options,
    ) !*Driver {
        const log = options.logger orelse logging.Logger{
            .allocator = allocator,
        };

        logging.traceWithSrc(log, @src(), "cli.Driver initializing", .{});

        try options.validate(log);

        var definition = try Driver.loadDefinition(allocator, io, options.definition);
        errdefer definition.deinit(allocator);

        var s = try session.Session.init(
            allocator,
            io,
            log,
            definition.prompt_pattern,
            definition.prompt_excludes,
            options.session,
            options.auth,
            options.transport,
        );
        errdefer s.deinit();

        const d = try allocator.create(Driver);

        d.* = Driver{
            .allocator = allocator,
            .io = io,
            .log = log,
            .definition = definition,
            .host = host,
            .session = s,
        };

        if (options.port) |p| {
            d.port = p;
        } else {
            switch (options.transport) {
                transport.Kind.telnet => {
                    d.port = default_telnet_port;
                },
                else => {
                    d.port = default_ssh_port;
                },
            }
        }

        return d;
    }

    /// Deinitialize the cli object.
    pub fn deinit(self: *Driver) void {
        logging.traceWithSrc(self.log, @src(), "cli.Driver deinitializing", .{});

        self.session.deinit();
        self.definition.deinit(self.allocator);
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

    fn loadDefinition(
        allocator: std.mem.Allocator,
        io: std.Io,
        definition_source: DefinitionSource,
    ) !platform.Definition {
        return switch (definition_source) {
            .string => |d| try platform.YamlDefinition.toDefinition(
                allocator,
                io,
                .{
                    .string = d,
                },
            ),
            .file => |d| try platform.YamlDefinition.toDefinition(
                allocator,
                io,
                .{
                    .file = d,
                },
            ),
            .definition => |d| try platform.Definition.init(
                allocator,
                d.*,
            ),
        };
    }

    /// Create a new result object for the given operation.
    pub fn newResult(
        self: *Driver,
        allocator: std.mem.Allocator,
        operation_kind: operation.Kind,
    ) !*result.Result {
        self.log.debug(
            "cli.Driver creating new Result object for operation {s}",
            .{@tagName(operation_kind)},
        );

        return result.Result.init(
            allocator,
            self.io,
            self.host,
            self.port,
            operation_kind,
            self.definition.failure_indicators,
        );
    }

    /// Executes the on open callback for the configured platform (if present).
    pub fn executePlatformOnOpenCallback(
        self: *Driver,
        allocator: std.mem.Allocator,
        options: operation.OpenOptions,
    ) !?*result.Result {
        if (self.definition.on_open_callback != null or
            self.definition.bound_on_open_callback != null)
        {
            var res = try self.newResult(
                allocator,
                operation.Kind.open,
            );
            errdefer res.deinit();

            self.log.info("cli.Driver open: on open callback set, executing...", .{});

            if (self.definition.on_open_callback) |cb| {
                try res.recordExtend(
                    try cb(
                        self,
                        allocator,
                        options.cancel,
                    ),
                );
            } else {
                try res.recordExtend(
                    try self.definition.bound_on_open_callback.?.callback(
                        allocator,
                        self,
                        options.cancel,
                    ),
                );
            }

            return res;
        }

        return null;
    }

    /// Executes the on close callback for the configured platform (if present).
    pub fn executePlatformOnCloseCallback(
        self: *Driver,
        allocator: std.mem.Allocator,
        options: operation.CloseOptions,
    ) !?*result.Result {
        if (!options.force and (self.definition.on_close_callback != null or
            self.definition.bound_on_close_callback != null))
        {
            var res = try self.newResult(
                allocator,
                operation.Kind.close,
            );
            errdefer res.deinit();

            self.log.info("cli.Driver close: on close callback set, executing...", .{});

            if (self.definition.on_close_callback) |cb| {
                try res.recordExtend(
                    try cb(
                        self,
                        allocator,
                        options.cancel,
                    ),
                );
            } else {
                try res.recordExtend(
                    try self.definition.bound_on_close_callback.?.callback(
                        allocator,
                        self,
                        options.cancel,
                    ),
                );
            }

            return res;
        }

        return null;
    }

    /// Open the cli connection.
    pub fn open(
        self: *Driver,
        allocator: std.mem.Allocator,
        options: operation.OpenOptions,
    ) !*result.Result {
        self.log.info("cli.Driver open requested", .{});

        var res = try self.newResult(
            allocator,
            operation.Kind.open,
        );
        errdefer res.deinit();

        try res.record(
            .{
                .rets = try self.session.open(
                    allocator,
                    self.host,
                    self.port,
                    options.cancel,
                ),
            },
        );

        // getting prompt also ensures we vacuum up anything in the buffer from after login (matters
        // for in channel auth stuff). we *dont* try to acquire default priv mode because there may
        // be things in on open that need to happen first, so let that do that!
        try res.recordExtend(
            try self.getPrompt(
                allocator,
                .{
                    .cancel = options.cancel,
                },
            ),
        );

        const maybe_callback_res = try self.executePlatformOnOpenCallback(
            allocator,
            options,
        );
        if (maybe_callback_res) |cb_res| {
            try res.recordExtend(cb_res);
        }

        return res;
    }

    /// Close the cli connection.
    pub fn close(
        self: *Driver,
        allocator: std.mem.Allocator,
        options: operation.CloseOptions,
    ) !*result.Result {
        self.log.info("cli.Driver close requested", .{});
        self.log.debug(
            "cli.Driver close: force '{any}'",
            .{options.force},
        );

        var res = try self.newResult(
            allocator,
            operation.Kind.close,
        );
        errdefer res.deinit();

        if (!self.session.isOpen()) {
            self.log.debug(
                "cli.Driver close: skipping on-close, session never opened",
                .{},
            );

            try self.session.close();

            return res;
        }

        const maybe_callback_res = try self.executePlatformOnCloseCallback(
            allocator,
            options,
        );
        if (maybe_callback_res) |cb_res| {
            try res.recordExtend(cb_res);
        }

        try self.session.close();

        return res;
    }

    /// Get the current "prompt" of the cli connection.
    pub fn getPrompt(
        self: *Driver,
        allocator: std.mem.Allocator,
        options: operation.GetPromptOptions,
    ) !*result.Result {
        self.log.info("cli.Driver getPrompt requested", .{});

        var res = try self.newResult(
            allocator,
            operation.Kind.get_prompt,
        );
        errdefer res.deinit();

        try res.record(
            .{
                .rets = try self.session.getPrompt(allocator, options),
            },
        );

        return res;
    }

    /// Enter the requested "mode" (i.e. config, or privileged, as defined by the definition) for
    /// the cli object.
    pub fn enterMode(
        self: *Driver,
        allocator: std.mem.Allocator,
        options: operation.EnterModeOptions,
    ) anyerror!*result.Result {
        self.log.info("cli.Driver enterMode requested", .{});
        self.log.debug(
            "cli.Driver enterMode: mode '{s}', current mode '{s}'",
            .{ options.requested_mode, self.current_mode },
        );

        if (!self.definition.modes.contains(options.requested_mode)) {
            self.last_error.set("cli.Driver requested mode not in definition");

            return errors.wrapCriticalError(
                errors.ScrapliError.Operation,
                @src(),
                self.log,
                "cli.Driver no mode '{s}' in definition",
                .{options.requested_mode},
            );
        }

        var res = try self.newResult(
            allocator,
            operation.Kind.enter_mode,
        );
        errdefer res.deinit();

        if (std.mem.eql(u8, self.current_mode, options.requested_mode)) {
            return res;
        }

        try res.recordExtend(
            try self.getPrompt(
                allocator,
                .{
                    .cancel = options.cancel,
                },
            ),
        );

        const current_prompt = std.mem.trim(
            u8,
            res.results.items[0],
            "\t\n\r",
        );

        self.current_mode = mode.determineMode(
            self.definition.modes,
            current_prompt,
        ) catch |err| {
            self.last_error.set("cli.Driver enterMode: failed determining prompt");

            return errors.wrapCriticalError(
                err,
                @src(),
                self.log,
                "cli.Driver enterMode: failed determining prompt from '{s}' | {X}",
                .{
                    current_prompt,
                    current_prompt,
                },
            );
        };

        if (std.mem.eql(u8, self.current_mode, options.requested_mode)) {
            self.log.info(
                "cli.Driver enterMode: current mode is requested mode, nothing to do",
                .{},
            );

            return res;
        }

        var visited = std.StringHashMap(bool).init(self.allocator);
        defer visited.deinit();

        var steps = try mode.getPathToMode(
            self.allocator,
            self.definition.modes,
            self.current_mode,
            options.requested_mode,
            &visited,
        );
        defer steps.deinit(self.allocator);

        for (0.., steps.items) |step_idx, step| {
            self.log.debug(
                "cli.Driver enterMode: determined next step to requested mode '{s}' is: '{s}'",
                .{ options.requested_mode, step },
            );

            if (step_idx == steps.items.len - 1) {
                break;
            }

            const step_mode = self.definition.modes.get(step) orelse {
                self.last_error.set("cli.Driver enterMode mode not in definition");

                return errors.wrapCriticalError(
                    errors.ScrapliError.Operation,
                    @src(),
                    self.log,
                    "cli.Driver enterMode: no mode '{s}' in definition",
                    .{step},
                );
            };

            const next_mode_name = steps.items[step_idx + 1];

            const next_operation = step_mode.accessible_modes.get(next_mode_name) orelse {
                self.last_error.set("cli.Driver enterMode mode not accessible from current mode");

                return errors.wrapCriticalError(
                    errors.ScrapliError.Operation,
                    @src(),
                    self.log,
                    "cli.Driver enterMode: mode '{s}' not accessible from current mode '{s}'",
                    .{ next_mode_name, self.current_mode },
                );
            };

            for (next_operation) |op| {
                switch (op) {
                    .send_input => {
                        try res.recordExtend(
                            try self.sendInput(
                                allocator,
                                .{
                                    .cancel = options.cancel,
                                    .input = op.send_input.send_input.input,
                                    .requested_mode = self.current_mode,
                                    .retain_input = true,
                                    .retain_trailing_prompt = true,
                                },
                            ),
                        );
                    },
                    .send_prompted_input => {
                        var response: []const u8 = "";

                        if (self.session.auth_options.resolveAuthValue(
                            op.send_prompted_input.send_prompted_input.response,
                        )) |resolved_response| {
                            response = resolved_response;
                        } else |err| switch (err) {
                            else => {},
                        }

                        if (response.len == 0) {
                            // no "response" (usually "enable"/escalation type password), so we will
                            // log it and just try a send input rather than "prompted" input
                            self.log.warn(
                                "cli.Driver enterMode: prompted input requested to change to " ++
                                    "mode '{s}', but no response found, trying standard send input",
                                .{options.requested_mode},
                            );

                            try res.recordExtend(
                                try self.sendInput(
                                    allocator,
                                    .{
                                        .cancel = options.cancel,
                                        .input = op.send_prompted_input.send_prompted_input.input,
                                        .requested_mode = self.current_mode,
                                        .retain_input = true,
                                        .retain_trailing_prompt = true,
                                    },
                                ),
                            );
                        } else {
                            try res.recordExtend(
                                try self.sendPromptedInput(
                                    allocator,
                                    .{
                                        .cancel = options.cancel,
                                        .input = op.send_prompted_input.send_prompted_input.input,
                                        .prompt_exact = op.send_prompted_input.send_prompted_input.prompt_exact,
                                        .prompt_pattern = op.send_prompted_input.send_prompted_input.prompt_pattern,
                                        .response = response,
                                        .requested_mode = self.current_mode,
                                        .retain_trailing_prompt = true,
                                    },
                                ),
                            );
                        }
                    },
                }
            }
        }

        self.current_mode = self.definition.modes.getKey(options.requested_mode).?;

        return res;
    }

    /// Send the given input to the device.
    pub fn sendInput(
        self: *Driver,
        allocator: std.mem.Allocator,
        options: operation.SendInputOptions,
    ) !*result.Result {
        self.log.info("cli.Driver sendInput requested", .{});
        self.log.debug(
            "cli.Driver sendInput: input '{s}'",
            .{options.input},
        );

        var res = try self.newResult(
            allocator,
            operation.Kind.send_input,
        );
        errdefer res.deinit();

        var target_mode = options.requested_mode;

        if (std.mem.eql(u8, target_mode, mode.default_mode)) {
            target_mode = self.definition.default_mode;
        }

        if (!std.mem.eql(u8, target_mode, self.current_mode)) {
            const ret = try self.enterMode(
                allocator,
                .{
                    .cancel = options.cancel,
                    .requested_mode = target_mode,
                },
            );
            ret.deinit();
        }

        try res.record(
            .{
                .input = options.input,
                .rets = try self.session.sendInput(allocator, options),
            },
        );

        return res;
    }

    /// Send a file (the given bytes) to destination on the device via scp. Runs on its own,
    /// short lived ssh connection (same host, port, auth and transport options) since some
    /// platforms (ios-xe) refuse a second channel on the shell's connection; the shell session is
    /// left as is. Only supported with the ssh2 transport.
    pub fn sendFile(
        self: *Driver,
        allocator: std.mem.Allocator,
        options: operation.SendFileOptions,
    ) !*result.Result {
        self.log.info("cli.Driver sendFile requested", .{});
        self.log.debug(
            "cli.Driver sendFile: destination '{s}', {d} bytes",
            .{ options.destination, options.data.len },
        );

        var res = try self.newResult(
            allocator,
            operation.Kind.send_file,
        );
        errdefer res.deinit();

        try self.session.transport.sendFile(
            std.Io.Timestamp.now(self.io, .awake),
            options.cancel,
            self.session.options.operation_timeout_ns,
            self.host,
            self.port,
            self.session.auth_options,
            options.destination,
            options.data,
            options.mode,
        );

        const raw = try allocator.alloc(u8, 0);
        errdefer allocator.free(raw);

        const processed = try allocator.alloc(u8, 0);
        errdefer allocator.free(processed);

        try res.record(
            .{
                .input = options.destination,
                .rets = .{ raw, processed },
            },
        );

        return res;
    }

    /// Send multiple inputs to the device.
    pub fn sendInputs(
        self: *Driver,
        allocator: std.mem.Allocator,
        options: operation.SendInputsOptions,
    ) !*result.Result {
        self.log.info("cli.Driver sendInputs requested", .{});
        self.log.debug(
            "cli.Driver sendInputs: inputs '{any}'",
            .{options.inputs},
        );

        var target_mode = options.requested_mode;

        if (std.mem.eql(u8, target_mode, mode.default_mode)) {
            target_mode = self.definition.default_mode;
        }

        if (!std.mem.eql(u8, target_mode, self.current_mode)) {
            const ret = try self.enterMode(
                allocator,
                .{
                    .cancel = options.cancel,
                    .requested_mode = target_mode,
                },
            );
            ret.deinit();
        }

        var res = try self.newResult(
            allocator,
            operation.Kind.send_inputs,
        );
        errdefer res.deinit();

        for (options.inputs) |input| {
            try res.record(
                .{
                    .input = input,
                    .rets = try self.session.sendInput(
                        allocator,
                        .{
                            .cancel = options.cancel,
                            .input = input,
                            .requested_mode = options.requested_mode,
                            .input_handling = options.input_handling,
                            .retain_input = options.retain_input,
                            .retain_trailing_prompt = options.retain_trailing_prompt,
                        },
                    ),
                },
            );

            if (options.stop_on_indicated_failure and res.result_failure_indicated) {
                return res;
            }
        }

        return res;
    }

    /// Send a "prompted" input to a device -- meaning an input that generates a basic prompt for
    /// a user to respond to -- i.e. "are you sure you want to do this [y]n: ".
    pub fn sendPromptedInput(
        self: *Driver,
        allocator: std.mem.Allocator,
        options: operation.SendPromptedInputOptions,
    ) !*result.Result {
        self.log.info("cli.Driver sendPromptedInput requested", .{});
        self.log.debug(
            "cli.Driver sendPromptedInput: input '{s}', response '{s}'",
            .{ options.input, options.response },
        );

        var res = try self.newResult(
            allocator,
            operation.Kind.send_prompted_input,
        );
        errdefer res.deinit();

        var target_mode = options.requested_mode;

        if (std.mem.eql(u8, target_mode, mode.default_mode)) {
            target_mode = self.definition.default_mode;
        }

        if (!std.mem.eql(u8, target_mode, self.current_mode)) {
            const ret = try self.enterMode(
                allocator,
                .{
                    .cancel = options.cancel,
                    .requested_mode = target_mode,
                },
            );
            ret.deinit();
        }

        try res.record(
            .{
                .input = options.input,
                .rets = try self.session.sendPromptedInput(
                    allocator,
                    options,
                ),
            },
        );

        return res;
    }

    /// Safely reads any bytes from the session with the deafult timeout handling. "nicer" than just
    /// directly reading from the session since timeouts are handled and ascii/ansi things are
    /// stripped if present, however no whitespace is trimmed! this is because we dont want to chomp
    /// off a newline that actually matters to output, and since we are not reading to "well known"
    /// places (i.e. the next prompt) we have no idea what we've read so we better not faff w/ it.
    pub fn readAny(
        self: *Driver,
        allocator: std.mem.Allocator,
        options: operation.ReadAnyOptions,
    ) !*result.Result {
        self.log.info("cli.Driver readAny requested", .{});

        var res = try self.newResult(
            allocator,
            operation.Kind.read_any,
        );
        errdefer res.deinit();

        try res.record(
            .{
                .rets = try self.session.readAny(allocator, options),
            },
        );

        return res;
    }

    fn innerReadWithCallbacks(
        self: *Driver,
        allocator: std.mem.Allocator,
        start_timestamp: std.Io.Timestamp,
        cancel: ?*bool,
        callbacks: []const operation.ReadCallback,
        bufs: *bytes.ProcessedBuf,
        buf_pos: usize,
        triggered_callbacks: *std.ArrayList([]const u8),
    ) !void {
        var t = start_timestamp;

        while (true) {
            _ = try self.session.readTimeout(
                t,
                cancel,
                bytes_check.nonZeroBuf,
                .{},
                bufs,
                self.session.options.operation_max_search_depth,
            );

            for (callbacks) |callback| {
                self.log.debug(
                    "cli.Driver readWithCallbacks: checking if callback '{s}' should execute " ++
                        "based on current buffer '{s}'",
                    .{
                        callback.options.name,
                        bufs.processed.items[buf_pos..],
                    },
                );

                const execute = readCallbackShouldExecute(
                    // we look from the last "pos" -> the end
                    bufs.processed.items[buf_pos..],
                    callback.options.name,
                    callback.options.contains,
                    callback.options.contains_pattern,
                    callback.options.not_contains,
                    callback.options.only_once,
                    triggered_callbacks,
                ) catch |err| {
                    self.last_error.set(
                        "cli.Driver readWithCallbacks failed determining if callback should execute",
                    );

                    return errors.wrapCriticalError(
                        err,
                        @src(),
                        self.log,
                        "cli.Driver readWithCallbacks failed determining if callback should execute",
                        .{},
                    );
                };

                if (!execute) {
                    self.log.debug(
                        "cli.Driver readWithCallbacks: callback '{s}' skipped...",
                        .{
                            callback.options.name,
                        },
                    );

                    continue;
                }

                self.log.debug(
                    "cli.Driver readWithCallbacks: callback '{s}' matched, executing...",
                    .{callback.options.name},
                );

                try callback.callback(self);

                if (callback.options.completes) {
                    self.log.debug(
                        "cli.Driver readWithCallbacks: callback '{s}' completes...",
                        .{
                            callback.options.name,
                        },
                    );

                    return;
                }

                if (callback.options.reset_timer) {
                    t = std.Io.Timestamp.now(self.io, .awake);
                }

                try triggered_callbacks.append(allocator, callback.options.name);

                return self.innerReadWithCallbacks(
                    allocator,
                    t,
                    cancel,
                    callbacks,
                    bufs,
                    // pass the end of the current buf so we dont re-read old stuff
                    bufs.processed.items.len,
                    triggered_callbacks,
                );
            }
        }
    }

    /// Read from the connection, checking each output to see if it should trigger any number of
    /// callback functions.
    pub fn readWithCallbacks(
        self: *Driver,
        allocator: std.mem.Allocator,
        options: operation.ReadWithCallbacksOptions,
    ) !*result.Result {
        self.log.info("cli.Driver readWithCallbacks requested", .{});
        self.log.debug(
            "cli.Driver readWithCallbacks: initial_input '{s}'",
            .{options.initial_input orelse "n/a"},
        );

        var res = try self.newResult(
            allocator,
            operation.Kind.read_with_callbacks,
        );
        errdefer res.deinit();

        const start_time = std.Io.Timestamp.now(self.io, .awake);

        if (options.initial_input) |initial_input| {
            try self.session.writeAndReturn(initial_input, false);
        }

        var bufs = bytes.ProcessedBuf.init();
        defer bufs.deinit(allocator);

        var triggered_callbacks: std.ArrayList([]const u8) = .empty;
        defer triggered_callbacks.deinit(allocator);

        try self.innerReadWithCallbacks(
            allocator,
            start_time,
            options.cancel,
            options.callbacks,
            &bufs,
            0,
            &triggered_callbacks,
        );

        try res.record(
            .{
                .input = options.initial_input orelse "",
                .rets = try bufs.toOwnedSlices(allocator),
                // this may be the only place we *dont* want to trim whitespace
                // .trim_processed = false,
            },
        );

        return res;
    }

    //// Replaces the configured definition. This frees the existing definition and compiled prompt
    /// pattern, replacing them both with the given definition source. You may want to use this in
    /// situations like connecting to a device via a console server (starting with a definition that
    /// has no concept of modes and an ultra grabby prompt pattern (maybe even `.*`)) - then once
    /// attached to a network device you want to replace the definition to be "cisco_iosxe" or
    /// similar. Basically the same as the historical scrapli `commandeer` functionality.
    pub fn replaceDefinition(
        self: *Driver,
        definition_source: DefinitionSource,
    ) !void {
        self.log.info("cli.Driver replaceDefinition requested", .{});

        var new_definition = try Driver.loadDefinition(
            self.allocator,
            self.io,
            definition_source,
        );
        errdefer new_definition.deinit(self.allocator);

        const pattern_changed = !std.mem.eql(
            u8,
            new_definition.prompt_pattern,
            self.definition.prompt_pattern,
        );

        var new_compiled_pattern = self.session.compiled_prompt_pattern;

        if (pattern_changed) {
            new_compiled_pattern = re.pcre2Compile(new_definition.prompt_pattern) orelse {
                self.last_error.set("cli.replaceDefinition failed compiling prompt pattern");

                return errors.wrapCriticalError(
                    errors.ScrapliError.Driver,
                    @src(),
                    self.log,
                    "cli.replaceDefinition: failed compiling prompt pattern {s}",
                    .{new_definition.prompt_pattern},
                );
            };
        }

        self.definition.deinit(self.allocator);
        self.definition = new_definition;

        self.current_mode = mode.unknown_mode;
        self.session.prompt_pattern = new_definition.prompt_pattern;
        self.session.prompt_excludes = new_definition.prompt_excludes;

        if (pattern_changed) {
            if (self.session.compiled_prompt_pattern) |p| {
                re.pcre2Free(p);
            }

            self.session.compiled_prompt_pattern = new_compiled_pattern;
        }
    }
};

/// Check if a "read callback" should execute based on the given buffer.
pub fn readCallbackShouldExecute(
    buf: []const u8,
    name: []const u8,
    contains: ?[]const u8,
    contains_pattern: ?[]const u8,
    not_contains: ?[]const u8,
    only_once: bool,
    triggered_callbacks: *std.ArrayList([]const u8),
) !bool {
    if (only_once) {
        var skip = false;
        for (triggered_callbacks.items) |tcb| {
            if (std.mem.eql(u8, tcb, name)) {
                skip = true;
                break;
            }
        }

        if (skip) {
            return false;
        }
    }

    var callback_contains_or_pattern_matches = false;

    if (contains) |c| {
        if (std.mem.find(u8, buf, c) != null) {
            callback_contains_or_pattern_matches = true;
        }
    } else if (contains_pattern) |cp| {
        const compiled_cp = re.pcre2Compile(cp) orelse {
            return errors.ScrapliError.Operation;
        };

        defer re.pcre2Free(compiled_cp);

        const match = try re.pcre2Find(
            compiled_cp,
            buf,
        );
        if (match != null) {
            callback_contains_or_pattern_matches = true;
        }
    }

    if (!callback_contains_or_pattern_matches) {
        return false;
    }

    if (not_contains) |nc| {
        // not contains applies regardless of string or pattern containment check
        if (std.mem.find(u8, buf, nc) != null) {
            return false;
        }
    }

    return true;
}

test "readCallbackShouldExecute" {
    const cases = [_]struct {
        name: []const u8,
        buf: []const u8,
        cb_name: []const u8,
        contains: ?[]const u8 = null,
        contains_pattern: ?[]const u8 = null,
        not_contains: ?[]const u8 = null,
        only_once: bool = false,
        triggered_callbacks: std.ArrayList([]const u8),
        expected: bool,
    }{
        .{
            .name = "no contains match",
            .buf = "foo bar baz",
            .cb_name = "cb1",
            .contains = "bloop",
            .triggered_callbacks = .empty,
            .expected = false,
        },
        .{
            .name = "contains match",
            .buf = "foo bar baz",
            .cb_name = "cb1",
            .contains = "bar",
            .triggered_callbacks = .empty,
            .expected = true,
        },
        .{
            .name = "contains match but has not contains",
            .buf = "foo bar baz",
            .cb_name = "cb1",
            .contains = "bar",
            .not_contains = "baz",
            .triggered_callbacks = .empty,
            .expected = false,
        },
        .{
            .name = "contain pattern match",
            .buf = "foo bar baz",
            .cb_name = "cb1",
            .contains_pattern = "\\sbar\\s",
            .triggered_callbacks = .empty,
            .expected = true,
        },
        .{
            .name = "contain pattern match but has not contains",
            .buf = "foo bar baz",
            .cb_name = "cb1",
            .contains_pattern = "\\sbar\\s",
            .not_contains = "baz",
            .triggered_callbacks = .empty,
            .expected = false,
        },
    };

    for (cases) |case| {
        var triggered_callbacks = case.triggered_callbacks;

        const actual = try readCallbackShouldExecute(
            @constCast(case.buf),
            case.cb_name,
            case.contains,
            case.contains_pattern,
            case.not_contains,
            case.only_once,
            &triggered_callbacks,
        );

        try std.testing.expectEqual(case.expected, actual);
    }
}

test "refAllDecls" {
    std.testing.refAllDecls(Driver);
}

fn driverInitForAllocFailures(allocator: std.mem.Allocator) !void {
    // note: this deliberately passes a pre-built definition rather than exercising the default
    // (yaml string) definition source -- zig-yaml's Value.fromNode has a bug in its error
    // cleanup path where the errdefer deinits a just-inserted (still undefined) map value when
    // a child allocation fails, panicking with "switch on corrupt value" under failure
    // injection. the yaml -> definition path is otherwise covered by
    // definitionInitAllocationFailures (cli-platform.zig) minus the yaml parse itself.
    // thank you to our friend clawd for helping figuring this one out, even if im not fully
    // sure i am satisified w/ the explanation since it only happens in release safe and is not
    // reproducible on darwin? so thats weird
    var definition = platform.Definition{
        .prompt_pattern = "^.*[>#$]\\s?+$",
        .default_mode = "cli",
    };

    const d = try Driver.init(
        allocator,
        std.testing.io,
        "localhost",
        .{
            .definition = .{
                .definition = &definition,
            },
        },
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
