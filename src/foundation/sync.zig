//! 轻量并发原语：无 `Io` 依赖的互斥锁、CPU 核心探测与动态负载均衡 `parallelFor`。
//! 只依赖 `std`。

const std = @import("std");

/// 轻量自旋-让步互斥锁（短临界区零系统调用开销，争用时自动 `yield`）。
pub const Mutex = struct {
    state: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),

    pub fn lock(self: *Mutex) void {
        var spins: usize = 0;
        while (self.state.cmpxchgWeak(0, 1, .acquire, .monotonic) != null) {
            if (spins < 32) {
                std.atomic.spinLoopHint();
                spins += 1;
            } else {
                std.Thread.yield() catch std.atomic.spinLoopHint();
            }
        }
    }

    pub fn unlock(self: *Mutex) void {
        self.state.store(0, .release);
    }
};

/// 探测可用逻辑 CPU 核心数（失败回落 1，限制在 [1, 64]）。
pub fn cpuCount() usize {
    const raw = std.Thread.getCpuCount() catch 1;
    return std.math.clamp(raw, 1, 64);
}

/// 动态任务窃取并行循环：对 `0..total` 中的每个下标调用 `func(ctx, idx)`。
/// - `max_workers <= 1` 或 `total <= 1` 时在当前线程直接串行执行（零线程创建开销）。
/// - 调用线程作为第 0 个 worker 参与执行，仅额外派生 `workers - 1` 个线程并保证全部 `join` 后返回。
/// - 若任意项返回错误，记录首个错误并停止领取新任务，待所有在途任务完成后返回该错误。
pub fn parallelFor(
    total: usize,
    max_workers: usize,
    ctx: anytype,
    comptime func: fn (@TypeOf(ctx), usize) anyerror!void,
) anyerror!void {
    if (total == 0) return;
    const workers = @min(total, @max(@as(usize, 1), max_workers));
    if (workers <= 1) {
        for (0..total) |i| try func(ctx, i);
        return;
    }

    const State = struct {
        next: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),
        failed: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
        err_mu: Mutex = .{},
        first_err: ?anyerror = null,
        ctx: @TypeOf(ctx),
        total: usize,

        fn runWorker(self: *@This()) void {
            while (!self.failed.load(.acquire)) {
                const idx = self.next.fetchAdd(1, .monotonic);
                if (idx >= self.total) break;
                func(self.ctx, idx) catch |err| {
                    self.err_mu.lock();
                    if (self.first_err == null) self.first_err = err;
                    self.err_mu.unlock();
                    self.failed.store(true, .release);
                    break;
                };
            }
        }
    };

    var state = State{ .ctx = ctx, .total = total };
    var threads: [64]std.Thread = undefined;
    const spawn_count = @min(workers - 1, threads.len);
    var spawned: usize = 0;

    for (0..spawn_count) |ti| {
        threads[ti] = std.Thread.spawn(.{}, State.runWorker, .{&state}) catch break;
        spawned += 1;
    }

    // 主线程自身参与消费任务。
    state.runWorker();

    for (threads[0..spawned]) |t| t.join();
    if (state.first_err) |e| return e;
}

test "foundation.sync: Mutex 与 parallelFor 并发正确性及错误传播" {
    var mu = Mutex{};
    var sum: usize = 0;
    const Ctx = struct { mu: *Mutex, sum: *usize };
    const ctx = Ctx{ .mu = &mu, .sum = &sum };
    try parallelFor(200, 4, ctx, struct {
        fn work(c: Ctx, i: usize) !void {
            c.mu.lock();
            defer c.mu.unlock();
            c.sum.* += i;
        }
    }.work);
    try std.testing.expectEqual(@as(usize, 199 * 200 / 2), sum);

    const err_res = parallelFor(32, 4, {}, struct {
        fn work(_: void, i: usize) !void {
            if (i == 7) return error.Boom;
        }
    }.work);
    try std.testing.expectError(error.Boom, err_res);
}
