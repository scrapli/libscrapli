// zlint-disable no-print
const std = @import("std");

const ascii = @import("ascii.zig");
const bytes = @import("bytes.zig");
const file = @import("file.zig");
const re = @import("re.zig");

const user_at_host_pattern = "\\w+@[\\w\\d\\.]+";
const known_hosts_pattern = "^Warning: Permanently added .* to the list of known hosts.\\s*\n";
const timestamp_pattern = "((mon)|(tue)|(wed)|(thu)|(fri)|(sat)|(sun))\\s+((jan)|(feb)|(mar)|(apr)|(may)|(jun)|(jul)|(aug)|(sep)|(oct)|(nov)|(dec))\\s+\\d+\\s+\\d+:\\d+:\\d+ \\d+";
const last_login_pattern = "^last login.*$";
const netconf_timestamp_pattern = "\\d{4}-\\d{2}-\\d{2}T\\d+:\\d+:\\d+.\\d+Z";
const netconf_session_id_pattern = "<session-id>\\d+</session-id>";
const netconf_password_pattern = "<password>.*</password>";
// yang-library content-id (rfc8525) / module-set-id (rfc7895) can be willy nilly
const netconf_yang_library_id_pattern = "(?<=content-id=|module-set-id=)[^&\\s]+";
const netconf_yang_library_id_replacement = "NORMALIZED";

/// Args holds process args for testing.
// zlinter-disable no_global_vars
pub var args: ?std.process.Args = null;

/// Simple bool flag parser for use with test flags.
pub fn parseCustomFlag(
    flag: []const u8,
    default: bool,
) bool {
    var args_iterator = args.?.iterate();

    while (args_iterator.next()) |arg| {
        if (std.mem.eql(u8, arg, flag)) {
            return !default;
        }
    }

    return default;
}

const normalize_funcs = [7]*const fn (
    allocator: std.mem.Allocator,
    haystack: []const u8,
) anyerror![]const u8{
    normalizeUserAtHost,
    normalizeBinTransportOutput,
    normalizeTimestamps,
    normalizeLastLogin,
    normalizeNetconfSessionId,
    normalizeNetconfPassword,
    normalizeNetconfYangLibraryId,
};

fn processCommon(
    golden_filename: []const u8,
    actual: []const u8,
) !?[2][]const u8 {
    const update = parseCustomFlag("--update", false);
    const record = parseCustomFlag("--record", false);

    var _actual = try std.testing.allocator.alloc(u8, actual.len);
    errdefer std.testing.allocator.free(_actual);
    @memcpy(_actual, actual);

    for (normalize_funcs) |f| {
        const ret = try f(std.testing.allocator, _actual);
        defer std.testing.allocator.free(ret);

        std.testing.allocator.free(_actual);
        _actual = try std.testing.allocator.alloc(u8, ret.len);

        @memcpy(_actual, ret);
    }

    if (update or record) {
        try file.writeToPath(std.testing.io, golden_filename, _actual);

        // sometimes we can have things like ETX that do not have an ESC in the sequence...
        // just for testing reasons we'll remove that (since when using recorder we also remove!)
        try ascii.stripAsciiAndAnsiControlCharsInFile(std.testing.io, golden_filename);

        std.testing.allocator.free(_actual);

        return null;
    }

    const expected = try file.readFromPath(
        std.testing.allocator,
        std.testing.io,
        golden_filename,
    );
    defer std.testing.allocator.free(expected);

    var _expected = try std.testing.allocator.alloc(u8, expected.len);
    errdefer std.testing.allocator.free(_expected);
    @memcpy(_expected, expected);

    // normalize expected
    for (normalize_funcs) |f| {
        const ret = try f(std.testing.allocator, _expected);
        defer std.testing.allocator.free(ret);

        std.testing.allocator.free(_expected);
        _expected = try std.testing.allocator.alloc(u8, ret.len);

        @memcpy(_expected, ret);
    }

    return [2][]const u8{ _actual, _expected };
}

/// Processes the given actual, applying all required normalize funcs, then compares the processed
/// actual to the loaded golden content.
pub fn processFixutreTestStrResult(
    test_name: []const u8,
    case_name: []const u8,
    golden_filename: []const u8,
    actual: []const u8,
) !void {
    const maybe_processed = try processCommon(golden_filename, actual);

    if (maybe_processed == null) {
        // we wrote golden, so no point comparing
        return;
    }

    defer std.testing.allocator.free(maybe_processed.?[0]);
    defer std.testing.allocator.free(maybe_processed.?[1]);

    try testStrResult(
        test_name,
        case_name,
        maybe_processed.?[0],
        maybe_processed.?[1],
    );
}

/// Processes the given actual, applying all required normalize funcs, then compares the processed
/// actual to the loaded golden content. Compares "roughly" meaning all actual should be in the
/// golden in the same order but may have characters interrupting the actual.
pub fn processFixutreTestStrResultRoughly(
    test_name: []const u8,
    case_name: []const u8,
    golden_filename: []const u8,
    actual: []const u8,
) !void {
    const maybe_processed = try processCommon(golden_filename, actual);

    if (maybe_processed == null) {
        // we wrote golden, so no point comparing
        return;
    }

    defer std.testing.allocator.free(maybe_processed.?[0]);
    defer std.testing.allocator.free(maybe_processed.?[1]);

    try testStrResultRoughly(
        test_name,
        case_name,
        maybe_processed.?[0],
        maybe_processed.?[1],
    );
}

/// Asserts the given actual string matches the expected string.
pub fn testStrResult(
    test_name: []const u8,
    case_name: []const u8,
    actual: []const u8,
    expected: []const u8,
) !void {
    var display_name = test_name;
    if (case_name.len > 0) {
        display_name = try std.testing.allocator.print(
            "{s} {s}",
            .{ test_name, case_name },
        );
    }

    defer if (case_name.len > 0) {
        std.testing.allocator.free(display_name);
    };

    const diff_index = std.mem.findDiff(u8, actual, expected);

    if (diff_index == null) {
        return;
    }

    displayDiff(
        display_name,
        diff_index,
        actual,
        expected,
    );

    return error.AssertionFailed;
}

/// Asserts the given actual string roughly matches the expected string.
pub fn testStrResultRoughly(
    test_name: []const u8,
    case_name: []const u8,
    actual: []const u8,
    expected: []const u8,
) !void {
    var display_name = test_name;
    if (case_name.len > 0) {
        display_name = try std.testing.allocator.print(
            "{s} {s}",
            .{ test_name, case_name },
        );
    }

    defer if (case_name.len > 0) {
        std.testing.allocator.free(display_name);
    };

    // the tests in actions (at least driver open for now) that call this can have extra newlines
    // and weird shit that cant be reproduced on darwin or linux locally it seems, so... just say
    // screw it and make sure that all of the expected stuff is in there
    const match_indexes = bytes.roughlyContains(actual, expected);

    if (match_indexes[0] == 0 and match_indexes[1] == 0) {
        displayDiff(
            display_name,
            null,
            actual,
            expected,
        );

        return error.AssertionFailed;
    }
}

fn displayDiff(
    display_name: []const u8,
    diff_index: ?usize,
    actual: []const u8,
    expected: []const u8,
) void {
    std.debug.print("test {s} failed...\n", .{display_name});
    std.debug.print("===========================\n\n", .{});
    std.debug.print("actual ------------------->\n", .{});
    printWithVisibleNewlines(actual);
    std.debug.print("<-actual---------expected->\n", .{});
    printWithVisibleNewlines(expected);
    std.debug.print("<----------------- expected\n\n", .{});

    if (diff_index == null) {
        return;
    }

    var diff_line_number: usize = 1;
    for (expected[0..diff_index.?]) |value| {
        if (value == '\n') diff_line_number += 1;
    }
    std.debug.print("\nFirst difference occurs on line {d}:\n", .{diff_line_number});

    std.debug.print("expected:\n", .{});
    printIndicatorLine(expected, diff_index.?);

    std.debug.print("found:\n", .{});
    printIndicatorLine(actual, diff_index.?);

    std.debug.print("===========================\n", .{});
}

fn normalizeUserAtHost(
    allocator: std.mem.Allocator,
    haystack: []const u8,
) anyerror![]const u8 {
    if (haystack.len != 0) {
        const compiled_user_at_host_pattern = re.pcre2Compile(
            user_at_host_pattern,
        );
        defer re.pcre2Free(compiled_user_at_host_pattern.?);

        const match_indexes = try re.pcre2FindIndex(
            compiled_user_at_host_pattern.?,
            haystack,
        );
        if (!(match_indexes[0] == 0 and match_indexes[1] == 0)) {
            const replace = "user@host";

            const replace_size = std.mem.replacementSize(
                u8,
                haystack,
                haystack[match_indexes[0]..match_indexes[1]],
                replace,
            );

            const out = try allocator.alloc(u8, replace_size);

            _ = std.mem.replace(
                u8,
                haystack,
                haystack[match_indexes[0]..match_indexes[1]],
                replace,
                out,
            );

            return out;
        }
    }

    const out = try allocator.alloc(u8, haystack.len);
    @memcpy(out, haystack);

    return out;
}

fn normalizeBinTransportOutput(
    allocator: std.mem.Allocator,
    haystack: []const u8,
) anyerror![]const u8 {
    if (haystack.len != 0) {
        const compiled_known_hosts_pattern = re.pcre2Compile(
            known_hosts_pattern,
        );
        defer re.pcre2Free(compiled_known_hosts_pattern.?);

        const match_indexes = try re.pcre2FindIndex(
            compiled_known_hosts_pattern.?,
            haystack,
        );
        if (!(match_indexes[0] == 0 and match_indexes[1] == 0)) {
            const replace = "";

            const replace_size = std.mem.replacementSize(
                u8,
                haystack,
                haystack[match_indexes[0]..match_indexes[1]],
                replace,
            );

            const out = try allocator.alloc(u8, replace_size);

            _ = std.mem.replace(
                u8,
                haystack,
                haystack[match_indexes[0]..match_indexes[1]],
                replace,
                out,
            );

            return out;
        }
    }

    const out = try allocator.alloc(u8, haystack.len);
    @memcpy(out, haystack);

    return out;
}

fn normalizeTimestamps(
    allocator: std.mem.Allocator,
    haystack: []const u8,
) anyerror![]const u8 {
    if (haystack.len != 0) {
        var pattern: []const u8 = timestamp_pattern;

        if (std.mem.find(u8, haystack, "<rpc") != null) {
            pattern = netconf_timestamp_pattern;
        }

        const compiled_timestamp_pattern = re.pcre2Compile(pattern);
        defer re.pcre2Free(compiled_timestamp_pattern.?);

        const match_indexes = try re.pcre2FindIndex(
            compiled_timestamp_pattern.?,
            haystack,
        );
        if (!(match_indexes[0] == 0 and match_indexes[1] == 0)) {
            const replace = "Mon Jan 1 00:00:00 2025";

            const replace_size = std.mem.replacementSize(
                u8,
                haystack,
                haystack[match_indexes[0]..match_indexes[1]],
                replace,
            );

            const out = try allocator.alloc(u8, replace_size);

            _ = std.mem.replace(
                u8,
                haystack,
                haystack[match_indexes[0]..match_indexes[1]],
                replace,
                out,
            );

            return out;
        }
    }

    const out = try allocator.alloc(u8, haystack.len);
    @memcpy(out, haystack);

    return out;
}

fn normalizeLastLogin(
    allocator: std.mem.Allocator,
    haystack: []const u8,
) anyerror![]const u8 {
    if (haystack.len != 0) {
        const compiled_last_login_pattern = re.pcre2Compile(
            last_login_pattern,
        );
        defer re.pcre2Free(compiled_last_login_pattern.?);

        const match_indexes = try re.pcre2FindIndex(
            compiled_last_login_pattern.?,
            haystack,
        );
        if (!(match_indexes[0] == 0 and match_indexes[1] == 0)) {
            const replace_size = std.mem.replacementSize(
                u8,
                haystack,
                haystack[match_indexes[0]..match_indexes[1]],
                "",
            );

            const out = try allocator.alloc(u8, replace_size);

            _ = std.mem.replace(
                u8,
                haystack,
                haystack[match_indexes[0]..match_indexes[1]],
                "",
                out,
            );

            return out;
        }
    }

    const out = try allocator.alloc(u8, haystack.len);
    @memcpy(out, haystack);

    return out;
}

fn normalizeNetconfSessionId(
    allocator: std.mem.Allocator,
    haystack: []const u8,
) anyerror![]const u8 {
    if (haystack.len != 0 and std.mem.find(u8, haystack, "<session-id>") != null) {
        const compiled_netconf_session_id_pattern = re.pcre2Compile(
            netconf_session_id_pattern,
        );
        defer re.pcre2Free(compiled_netconf_session_id_pattern.?);

        const match_indexes = try re.pcre2FindIndex(
            compiled_netconf_session_id_pattern.?,
            haystack,
        );
        if (!(match_indexes[0] == 0 and match_indexes[1] == 0)) {
            const replace_size = std.mem.replacementSize(
                u8,
                haystack,
                haystack[match_indexes[0]..match_indexes[1]],
                "",
            );

            const out = try allocator.alloc(u8, replace_size);

            _ = std.mem.replace(
                u8,
                haystack,
                haystack[match_indexes[0]..match_indexes[1]],
                "",
                out,
            );

            return out;
        }
    }

    const out = try allocator.alloc(u8, haystack.len);
    @memcpy(out, haystack);

    return out;
}

fn normalizeNetconfYangLibraryId(
    allocator: std.mem.Allocator,
    haystack: []const u8,
) anyerror![]const u8 {
    if (haystack.len != 0 and
        (std.mem.find(u8, haystack, "content-id=") != null or
            std.mem.find(u8, haystack, "module-set-id=") != null))
    {
        const compiled_netconf_yang_library_id_pattern = re.pcre2Compile(
            netconf_yang_library_id_pattern,
        );
        defer re.pcre2Free(compiled_netconf_yang_library_id_pattern.?);

        const match_indexes = try re.pcre2FindIndex(
            compiled_netconf_yang_library_id_pattern.?,
            haystack,
        );
        if (!(match_indexes[0] == 0 and match_indexes[1] == 0)) {
            const replace_size = std.mem.replacementSize(
                u8,
                haystack,
                haystack[match_indexes[0]..match_indexes[1]],
                netconf_yang_library_id_replacement,
            );

            const out = try allocator.alloc(u8, replace_size);

            _ = std.mem.replace(
                u8,
                haystack,
                haystack[match_indexes[0]..match_indexes[1]],
                netconf_yang_library_id_replacement,
                out,
            );

            return out;
        }
    }

    const out = try allocator.alloc(u8, haystack.len);
    @memcpy(out, haystack);

    return out;
}

fn normalizeNetconfPassword(
    allocator: std.mem.Allocator,
    haystack: []const u8,
) anyerror![]const u8 {
    if (haystack.len != 0 and std.mem.find(u8, haystack, "<password>") != null) {
        const compiled_netconf_password_pattern = re.pcre2Compile(
            netconf_password_pattern,
        );
        defer re.pcre2Free(compiled_netconf_password_pattern.?);

        const match_indexes = try re.pcre2FindIndex(
            compiled_netconf_password_pattern.?,
            haystack,
        );
        if (!(match_indexes[0] == 0 and match_indexes[1] == 0)) {
            const replace_size = std.mem.replacementSize(
                u8,
                haystack,
                haystack[match_indexes[0]..match_indexes[1]],
                "",
            );

            const out = try allocator.alloc(u8, replace_size);

            _ = std.mem.replace(
                u8,
                haystack,
                haystack[match_indexes[0]..match_indexes[1]],
                "",
                out,
            );

            return out;
        }
    }

    const out = try allocator.alloc(u8, haystack.len);
    @memcpy(out, haystack);

    return out;
}

// taken from std lib
fn printWithVisibleNewlines(source: []const u8) void {
    var i: usize = 0;
    while (std.mem.findScalar(
        u8,
        source[i..],
        '\n',
    )) |nl| : (i += nl + 1) {
        printLine(source[i..][0..nl]);
    }
    std.debug.print("{s}␃\n", .{source[i..]}); // End of Text symbol (ETX)
}

// taken from std lib
fn printLine(line: []const u8) void {
    if (line.len != 0) switch (line[line.len - 1]) {
        ' ', '\t' => return std.debug.print("{s}⏎\n", .{line}), // Return symbol
        else => {},
    };
    std.debug.print("{s}\n", .{line});
}

// taken from std lib
fn printIndicatorLine(source: []const u8, indicator_index: usize) void {
    const line_begin_index = if (std.mem.findScalarLast(
        u8,
        source[0..indicator_index],
        '\n',
    )) |line_begin|
        line_begin + 1
    else
        0;
    const line_end_index = if (std.mem.findScalar(
        u8,
        source[indicator_index..],
        '\n',
    )) |line_end|
        (indicator_index + line_end)
    else
        source.len;

    printLine(source[line_begin_index..line_end_index]);
    for (line_begin_index..indicator_index) |_|
        std.debug.print(" ", .{});
    if (indicator_index >= source.len)
        std.debug.print("^ (end of string)\n", .{})
    else
        std.debug.print("^ ('\\x{x:0>2}')\n", .{source[indicator_index]});
}

/// Conveinence func for initializing arraylists for tests
pub fn inlineInitArrayList(
    allocator: std.mem.Allocator,
    T: type,
    items: []const T,
) !std.ArrayList(T) {
    var al: std.ArrayList(T) = .empty;
    errdefer al.deinit(allocator);

    for (items) |item| {
        try al.append(allocator, item);
    }

    return al;
}

/// returns true if the `record` flag has been passed for the test suite.
pub fn isRecording() bool {
    return parseCustomFlag("--record", false);
}

/// returns the fixture path for the given suite/test/case.
pub fn fixturePath(
    allocator: std.mem.Allocator,
    suite: []const u8,
    test_name: []const u8,
    case_name: ?[]const u8,
) ![]u8 {
    return testPath(
        allocator,
        "fixtures",
        suite,
        test_name,
        case_name,
    );
}

/// returns the golden path for the given suite/test/case.
pub fn goldenPath(
    allocator: std.mem.Allocator,
    suite: []const u8,
    test_name: []const u8,
    case_name: ?[]const u8,
) ![]u8 {
    return testPath(
        allocator,
        "golden",
        suite,
        test_name,
        case_name,
    );
}

/// closes the driver and deinits the result.
pub fn closeDriver(
    Driver: type,
    driver: *Driver,
    allocator: std.mem.Allocator,
) void {
    const r = driver.close(allocator, .{}) catch |err| {
        std.debug.panic("failed closing driver: {any}", .{err});
    };

    r.deinit();
}

/// A simple object holding cancel/cancelled pointers for use in testing cancellation in cases.
pub const CancelProbe = struct {
    cancel: *bool,
    cancelled: *bool,

    /// Initializes the test cancellation probe.
    pub fn init(allocator: std.mem.Allocator) !CancelProbe {
        const cancel = try allocator.create(bool);
        errdefer allocator.destroy(cancel);

        const cancelled = try allocator.create(bool);
        errdefer allocator.destroy(cancelled);

        cancel.* = false;
        cancelled.* = false;

        return .{
            .cancel = cancel,
            .cancelled = cancelled,
        };
    }

    /// Deinitializes the probe.
    pub fn deinit(self: CancelProbe, allocator: std.mem.Allocator) void {
        allocator.destroy(self.cancel);
        allocator.destroy(self.cancelled);
    }
};

/// helper to assert expected cancellations in test cases.
pub fn expectCancelled(
    comptime operation_fn: anytype,
    driver: anytype,
    allocator: std.mem.Allocator,
    probe: *CancelProbe,
    options: anytype,
) !void {
    var thread_options = options;
    thread_options.cancel = probe.cancel;

    const worker = struct {
        fn run(
            drv: @TypeOf(driver),
            cancelled: *bool,
            alloc: std.mem.Allocator,
            opts: @TypeOf(thread_options),
        ) !void {
            try std.testing.expectError(
                error.Cancelled,
                @call(.auto, operation_fn, .{ drv, alloc, opts }),
            );

            cancelled.* = true;
        }
    };

    var thread = try std.Thread.spawn(
        .{},
        worker.run,
        .{ driver, probe.cancelled, allocator, thread_options },
    );

    probe.cancel.* = true;
    thread.join();

    try std.testing.expect(probe.cancelled.*);
}

fn testPath(
    allocator: std.mem.Allocator,
    root: []const u8,
    suite: []const u8,
    test_name: []const u8,
    case_name: ?[]const u8,
) ![]u8 {
    const filename = if (case_name) |case|
        try allocator.print("{s}-{s}.txt", .{ test_name, case })
    else
        try allocator.print("{s}.txt", .{test_name});
    defer allocator.free(filename);

    return try std.Io.Dir.path.join(
        allocator,
        &.{
            "src",
            "tests",
            "integration",
            root,
            suite,
            filename,
        },
    );
}
