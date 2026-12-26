const std = @import("std");

const mode = @import("cli-mode.zig");
const netconf_operation = @import("netconf-operation.zig");
const operation = @import("cli-operation.zig");
const result = @import("cli-result.zig");
const result_netconf = @import("netconf-result.zig");

/// Result is a tagged union of cli and netconf result types.
pub const Result = union(enum) {
    cli: ?*result.Result,
    netconf: ?*result_netconf.Result,
};

/// OperationResult is a simple struct holding information about the result of an operation.
pub const OperationResult = struct {
    done: bool,
    result: Result,
    err: ?anyerror,
    last_error: []const u8 = "",

    pub fn deinit(self: OperationResult, allocator: std.mem.Allocator) void {
        allocator.free(self.last_error);

        switch (self.result) {
            .cli => |cli_result| {
                if (cli_result) |r| {
                    r.deinit();
                }
            },
            .netconf => |netconf_result| {
                if (netconf_result) |r| {
                    r.deinit();
                }
            },
        }
    }
};

/// OperationOptions is a struct holding tagged unions which in turn hold available options for all
/// cli or netconf operations.
pub const OperationOptions = struct {
    id: u32,
    operation: union(enum) {
        cli: union(enum) {
            open: operation.OpenOptions,
            close: operation.CloseOptions,
            enter_mode: operation.EnterModeOptions,
            get_prompt: operation.GetPromptOptions,
            send_input: operation.SendInputOptions,
            send_inputs: operation.SendInputsOptions,
            send_prompted_input: operation.SendPromptedInputOptions,
            read_any: operation.ReadAnyOptions,
            send_file: operation.SendFileOptions,
            execute_on_open_callback: operation.OpenOptions,
        },
        netconf: union(enum) {
            open: netconf_operation.OpenOptions,
            close: netconf_operation.CloseOptions,
            raw_rpc: netconf_operation.RawRpcOptions,
            get_config: netconf_operation.GetConfigOptions,
            edit_config: netconf_operation.EditConfigOptions,
            copy_config: netconf_operation.CopyConfigOptions,
            delete_config: netconf_operation.DeleteConfigOptions,
            lock: netconf_operation.LockUnlockOptions,
            unlock: netconf_operation.LockUnlockOptions,
            get: netconf_operation.GetOptions,
            close_session: netconf_operation.CloseSessionOptions,
            kill_session: netconf_operation.KillSessionOptions,
            commit: netconf_operation.CommitOptions,
            discard: netconf_operation.DiscardOptions,
            cancel_commit: netconf_operation.CancelCommitOptions,
            validate: netconf_operation.ValidateOptions,
            get_schema: netconf_operation.GetSchemaOptions,
            get_data: netconf_operation.GetDataOptions,
            edit_data: netconf_operation.EditDataOptions,
            action: netconf_operation.ActionOptions,
        },
    },
};

/// CliOperationSizes holds operation sizes for an operation, returned from ffi driver to the ffi
/// layer. Doesn't contain error size as that would be processed in a different branch before this
/// would ever be used.
pub const CliOperationSizes = struct {
    operation_count: usize,
    operation_input_size: usize,
    operation_result_raw_size: usize,
    operation_result_size: usize,
    operation_failure_indicator_size: usize,
};

/// Frees every owned string field ([]const u8 / non-null ?[]const u8) on the given options
/// struct -- the ffi layer dupes every string into the options it owns so gotta clean at some
/// point.
pub fn freeOwnedStrings(allocator: std.mem.Allocator, s: anytype) void {
    const Info = @typeInfo(@TypeOf(s)).@"struct";

    inline for (0.., Info.field_types) |idx, field_type| {
        if (field_type == []const u8) {
            const value = @field(s, Info.field_names[idx]);

            if (value.ptr == mode.default_mode.ptr) {
                // borrowed default, nothing to free
            } else {
                allocator.free(value);
            }
        } else if (field_type == ?[]const u8) {
            const value = @field(s, Info.field_names[idx]);

            if (value) |v| {
                allocator.free(v);
            }
        } else if (field_type == []const []const u8) {
            const value = @field(s, Info.field_names[idx]);

            if (value.len > 0) {
                for (value) |v| {
                    allocator.free(v);
                }

                allocator.free(value);
            }
        } else if (field_type == ?[]const [2][]const u8) {
            const value = @field(s, Info.field_names[idx]);

            if (value) |v| {
                for (v) |pair| {
                    allocator.free(pair[0]);
                    allocator.free(pair[1]);
                }

                allocator.free(v);
            }
        }
    }
}

/// Frees every owned string on an operation's options, whichever driver/op kind it is --
/// fancy inline else to not duplicate a zillion arms.
pub fn freeOperationOwnedStrings(
    allocator: std.mem.Allocator,
    op: OperationOptions,
) void {
    switch (op.operation) {
        .cli => |cli_op| switch (cli_op) {
            inline else => |o| freeOwnedStrings(allocator, o),
        },
        .netconf => |netconf_op| switch (netconf_op) {
            inline else => |o| freeOwnedStrings(allocator, o),
        },
    }
}
