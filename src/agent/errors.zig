//! Request-phase retry policy and the retry state machine (W10).
//!
//! Replaces the nested catch tree around provider calls: a single loop that
//! classifies each failure once, retries retryable errors with exponential
//! backoff, and returns everything else immediately.

const std = @import("std");
const std_compat = @import("compat");
const error_classify = @import("../providers/error_classify.zig");
const providers = @import("../providers/root.zig");

pub const RetryPolicy = struct {
    enabled: bool = true,
    max_retries: u32 = 3,
    base_delay_ms: u64 = 2000,
    max_delay_ms: u64 = 60000,

    /// Delay before retry number `retry_number` (1-based): base * 2^(n-1), capped.
    pub fn delayMs(self: RetryPolicy, retry_number: u32) u64 {
        if (retry_number == 0) return 0;
        const shift: u6 = @intCast(@min(retry_number - 1, 20));
        const raw = self.base_delay_ms *| (@as(u64, 1) << shift);
        return @min(raw, self.max_delay_ms);
    }
};

pub fn isRetryable(err: anyerror) bool {
    return error_classify.isRetryableErrorName(@errorName(err));
}

pub fn sleepMs(ms: u64) void {
    if (ms == 0) return;
    std_compat.thread.sleep(ms * std.time.ns_per_ms);
}

pub const AttemptLog = struct {
    attempt: u32,
    err_name: []const u8,
    delay_ms: u64,
};

const CallFn = *const fn (ctx: *anyopaque, allocator: std.mem.Allocator) anyerror!providers.ChatResponse;
const LogFn = *const fn (ctx: *anyopaque, entry: AttemptLog) void;
const SleepFn = *const fn (ms: u64) void;

pub const RequestCall = struct {
    ctx: *anyopaque,
    call: CallFn,
};

/// Run `call` with retry-on-classified-failure. Returns the first success or
/// the last error after `policy.max_retries` retries.
pub fn requestWithRetry(
    allocator: std.mem.Allocator,
    policy: RetryPolicy,
    request: RequestCall,
    log_ctx: ?*anyopaque,
    log_fn: ?LogFn,
    sleep_fn: ?SleepFn,
) !providers.ChatResponse {
    var retries_used: u32 = 0;
    while (true) {
        if (request.call(request.ctx, allocator)) |response| {
            return response;
        } else |err| {
            const retryable = policy.enabled and isRetryable(err);
            const can_retry = retryable and retries_used < policy.max_retries;
            if (can_retry) retries_used += 1;
            const delay_ms: u64 = if (can_retry) policy.delayMs(retries_used) else 0;
            if (log_fn) |lf| {
                if (log_ctx) |lc| lf(lc, .{
                    .attempt = retries_used + 1,
                    .err_name = @errorName(err),
                    .delay_ms = delay_ms,
                });
            }
            if (!can_retry) return err;
            if (sleep_fn) |sf| sf(delay_ms) else sleepMs(delay_ms);
        }
    }
}

test "retry: 429 retries with backoff, 400 does not" {
    const allocator = std.testing.allocator;

    const Ctx = struct {
        fail_with_rate_limit: bool,
        calls: u32 = 0,
        delays: [8]u64 = undefined,
        delay_count: usize = 0,

        fn call(ctx: *anyopaque, _: std.mem.Allocator) anyerror!providers.ChatResponse {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.calls += 1;
            if (self.fail_with_rate_limit) return error.RateLimited;
            return error.ApiError;
        }

        fn onLog(ctx: *anyopaque, entry: AttemptLog) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (entry.delay_ms > 0 and self.delay_count < self.delays.len) {
                self.delays[self.delay_count] = entry.delay_ms;
                self.delay_count += 1;
            }
        }

        fn noSleep(_: u64) void {}
    };

    const policy = RetryPolicy{ .enabled = true, .max_retries = 3, .base_delay_ms = 2000, .max_delay_ms = 60000 };

    var rate_ctx = Ctx{ .fail_with_rate_limit = true };
    try std.testing.expectError(error.RateLimited, requestWithRetry(
        allocator,
        policy,
        .{ .ctx = @ptrCast(&rate_ctx), .call = Ctx.call },
        @ptrCast(&rate_ctx),
        Ctx.onLog,
        Ctx.noSleep,
    ));
    try std.testing.expectEqual(@as(u32, 4), rate_ctx.calls);
    try std.testing.expectEqual(@as(usize, 3), rate_ctx.delay_count);
    try std.testing.expectEqual(@as(u64, 2000), rate_ctx.delays[0]);
    try std.testing.expectEqual(@as(u64, 4000), rate_ctx.delays[1]);
    try std.testing.expectEqual(@as(u64, 8000), rate_ctx.delays[2]);

    var bad_request_ctx = Ctx{ .fail_with_rate_limit = false };
    try std.testing.expectError(error.ApiError, requestWithRetry(
        allocator,
        policy,
        .{ .ctx = @ptrCast(&bad_request_ctx), .call = Ctx.call },
        @ptrCast(&bad_request_ctx),
        Ctx.onLog,
        Ctx.noSleep,
    ));
    try std.testing.expectEqual(@as(u32, 1), bad_request_ctx.calls);
    try std.testing.expectEqual(@as(usize, 0), bad_request_ctx.delay_count);
}
