//! 1.4. Пул воркеров с отменой и плавной остановкой.
//!
//! Очередь заданий (числа 2..count) защищена мьютексом, воркеры ждут задание
//! на условной переменной. Сигнал остановки только выставляет атомарный флаг:
//! начатые задания доводятся до конца, остальные считаются отменёнными.
//! Нужен Zig 0.17.x (std.Io, std.process.Init).

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;

/// Флаг остановки: пишет обработчик сигнала, читают воркеры.
var stop_requested = std.atomic.Value(bool).init(false);

/// Период пробуждения ожидающего воркера, мс. Сигнал не может разбудить
/// условную переменную, поэтому ожидание периодически перепроверяет флаг.
const wakeup_ms: i64 = 50;
const max_workers: usize = 1024;
/// У числа u64 не может быть больше 63 простых множителей с повторами (2^63).
const max_factors: usize = 64;
const line_cap: usize = 2048;

const Factors = struct {
    value: u64,
    len: usize = 0,
    items: [max_factors]u64 = undefined,

    fn push(self: *Factors, prime: u64) void {
        self.items[self.len] = prime;
        self.len += 1;
    }
};

/// Полное разложение на простые множители (с повторами) пробным делением.
fn factorize(n: u64) Factors {
    var factors: Factors = .{ .value = n };
    var rest = n;
    var divisor: u64 = 2;
    // divisor <= rest / divisor вместо divisor * divisor <= rest: без переполнения.
    while (divisor <= rest / divisor) : (divisor += if (divisor == 2) 1 else 2) {
        while (rest % divisor == 0) {
            factors.push(divisor);
            rest /= divisor;
        }
    }
    if (rest > 1) factors.push(rest);
    return factors;
}

const Pool = struct {
    io: Io,
    mutex: Io.Mutex = .init, // очередь и счётчики
    cond: Io.Condition = .init, // ожидание нового задания или остановки
    out_mutex: Io.Mutex = .init, // вывод: строки воркеров не перемешиваются

    next: u64,
    last: u64,
    /// Всего заданий: числа 2..count.
    total: u64,
    started: u64 = 0, // задания взяты воркерами
    completed: u64 = 0, // задания доведены до конца
};

/// Взять очередное задание. null — очередь исчерпана или запрошена остановка.
fn takeTask(pool: *Pool) ?u64 {
    const io = pool.io;
    pool.mutex.lockUncancelable(io);
    defer pool.mutex.unlock(io);

    while (true) {
        // Кооперативная отмена: флаг проверяется перед взятием задания.
        if (stop_requested.load(.acquire)) return null;

        if (pool.next <= pool.last) {
            const value = pool.next;
            pool.next += 1;
            pool.started += 1;
            return value;
        }

        // Очередь пуста: все задания либо в работе другими воркерами, либо уже сделаны.
        if (pool.completed == pool.total) {
            pool.cond.broadcast(io);
            return null;
        }

        pool.cond.waitTimeout(io, &pool.mutex, .{ .duration = .{
            .raw = Io.Duration.fromMilliseconds(wakeup_ms),
            .clock = .awake,
        } }) catch {};
    }
}

/// Учесть завершённое задание и разбудить ожидающих.
fn finishTask(pool: *Pool) void {
    const io = pool.io;
    pool.mutex.lockUncancelable(io);
    defer pool.mutex.unlock(io);
    pool.completed += 1;
    if (pool.completed == pool.total) pool.cond.broadcast(io) else pool.cond.signal(io);
}

/// Напечатать строку результата: "[worker w] n prime" или "[worker w] n = p * q".
fn reportResult(pool: *Pool, worker: usize, factors: Factors) void {
    var buf: [line_cap]u8 = undefined;
    var len = (std.fmt.bufPrint(&buf, "[worker {d}] {d}", .{ worker, factors.value }) catch return).len;

    // Число простое, если единственный множитель — само число.
    if (factors.len == 1 and factors.items[0] == factors.value) {
        len += (std.fmt.bufPrint(buf[len..], " prime\n", .{}) catch return).len;
    } else {
        for (factors.items[0..factors.len], 0..) |prime, index| {
            const separator: []const u8 = if (index == 0) " = " else " * ";
            len += (std.fmt.bufPrint(buf[len..], "{s}{d}", .{ separator, prime }) catch return).len;
        }
        len += (std.fmt.bufPrint(buf[len..], "\n", .{}) catch return).len;
    }

    const io = pool.io;
    pool.out_mutex.lockUncancelable(io);
    defer pool.out_mutex.unlock(io);
    Io.File.stdout().writeStreamingAll(io, buf[0..len]) catch {};
}

fn workerMain(pool: *Pool, worker: usize) void {
    while (takeTask(pool)) |value| {
        const factors = factorize(value);
        finishTask(pool);
        reportResult(pool, worker, factors);
    }
}

fn posixSignalHandler(_: std.posix.SIG) callconv(.c) void {
    stop_requested.store(true, .release);
}

fn consoleCtrlHandler(ctrl_type: std.os.windows.DWORD) callconv(.winapi) std.os.windows.BOOL {
    switch (ctrl_type) {
        0, 1 => { // CTRL_C_EVENT, CTRL_BREAK_EVENT
            stop_requested.store(true, .release);
            return .TRUE;
        },
        else => return .FALSE,
    }
}

extern "kernel32" fn SetConsoleCtrlHandler(
    handler: ?*const fn (std.os.windows.DWORD) callconv(.winapi) std.os.windows.BOOL,
    add: std.os.windows.BOOL,
) callconv(.winapi) std.os.windows.BOOL;

/// Обработчик делает минимум работы: выставляет атомарный флаг.
fn installStopHandler() void {
    if (builtin.os.tag == .windows) {
        _ = SetConsoleCtrlHandler(consoleCtrlHandler, .TRUE);
    } else {
        const action: std.posix.Sigaction = .{
            .handler = .{ .handler = posixSignalHandler },
            .mask = std.posix.sigemptyset(),
            .flags = 0,
        };
        std.posix.sigaction(std.posix.SIG.INT, &action, null);
        std.posix.sigaction(std.posix.SIG.TERM, &action, null);
    }
}

fn usage(io: Io, problem: []const u8) u8 {
    var buf: [512]u8 = undefined;
    const message = std.fmt.bufPrint(&buf, "error: {s}\nusage: pool <workers> <count>\n" ++
        "  workers - число воркеров, 1..1024\n" ++
        "  count   - верхняя граница диапазона 2..count, не меньше 2\n", .{problem}) catch problem;
    Io.File.stderr().writeStreamingAll(io, message) catch {};
    return 2;
}

pub fn main(init: std.process.Init) !u8 {
    const io = init.io;

    var debug_allocator: std.heap.DebugAllocator(.{}) = .init;
    defer _ = debug_allocator.deinit();
    const allocator = debug_allocator.allocator();

    var args = try init.minimal.args.iterateAllocator(allocator);
    defer args.deinit();
    _ = args.skip(); // имя исполняемого файла

    const workers_arg = args.next() orelse return usage(io, "не указано число воркеров");
    const count_arg = args.next() orelse return usage(io, "не указан верхний предел диапазона");
    if (args.next() != null) return usage(io, "лишние аргументы");

    const workers = std.fmt.parseInt(usize, workers_arg, 10) catch
        return usage(io, "workers должен быть целым числом");
    if (workers == 0 or workers > max_workers) return usage(io, "workers должен быть в диапазоне 1..1024");

    const count = std.fmt.parseInt(u64, count_arg, 10) catch
        return usage(io, "count должен быть целым числом");
    if (count < 2) return usage(io, "count должен быть не меньше 2");

    var pool: Pool = .{ .io = io, .next = 2, .last = count, .total = count - 1 };

    var header_buf: [64]u8 = undefined;
    const header = try std.fmt.bufPrint(&header_buf, "workers={d} tasks={d}\n", .{ workers, pool.total });
    try Io.File.stdout().writeStreamingAll(io, header);

    const start_ns = Io.Clock.now(.awake, io).nanoseconds;
    installStopHandler();

    const threads = try allocator.alloc(std.Thread, workers);
    defer allocator.free(threads);

    var spawned: usize = 0;
    while (spawned < workers) : (spawned += 1) {
        threads[spawned] = std.Thread.spawn(.{}, workerMain, .{ &pool, spawned }) catch {
            stop_requested.store(true, .release);
            break;
        };
    }
    if (spawned == 0) {
        Io.File.stderr().writeStreamingAll(io, "error: не удалось создать ни одного воркера\n") catch {};
        return 1;
    }

    var joined: usize = 0;
    for (threads[0..spawned]) |thread| {
        thread.join();
        joined += 1;
    }

    pool.mutex.lockUncancelable(io);
    const done = pool.completed;
    const started = pool.started;
    pool.mutex.unlock(io);
    const cancelled = pool.total - started;

    const elapsed_ns = Io.Clock.now(.awake, io).nanoseconds - start_ns;
    const seconds = @as(f64, @floatFromInt(elapsed_ns)) / 1_000_000_000.0;

    var summary_buf: [256]u8 = undefined;
    const summary = try std.fmt.bufPrint(
        &summary_buf,
        "done={d} cancelled={d} joined={d}\ntime={d:.2}s exit=0\n",
        .{ done, cancelled, joined, seconds },
    );
    try Io.File.stdout().writeStreamingAll(io, summary);
    return 0;
}