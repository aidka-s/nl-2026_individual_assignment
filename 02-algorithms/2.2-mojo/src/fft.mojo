# 2.2. Рекурсивное БПФ Кули - Тьюки (прореживание по времени) с проверкой через наивное ДПФ.
# Комплексные отсчёты лежат в массиве Float64 парами [re0, im0, ...]; fft(x) и dft(x)
# возвращают новые массивы в том же формате. Вход - signal.txt, выход - spectrum.csv.
from math import atan2, cos, sin, sqrt
from pathlib import Path
from time import perf_counter_ns
alias TAU: Float64 = 6.283185307179586  # 2*pi
fn is_power_of_two(n: Int) -> Bool:
    if n < 1:
        return False
    var v = n
    while v > 1:
        if v % 2 != 0:
            return False
        v = v // 2
    return True
# Ручное форматирование с фиксированным числом знаков: printf-строк в Mojo нет.
fn fmt_fixed(value: Float64, digits: Int) -> String:
    var scale_i = 1
    var scale_f = 1.0
    for _i in range(digits):
        scale_i *= 10
        scale_f *= 10.0
    var v = value * scale_f
    var rounded = 0
    if v >= 0.0:
        rounded = Int(v + 0.5)
    else:
        rounded = -Int(-v + 0.5)
    var sign = ""
    if rounded < 0:
        sign = "-"
        rounded = -rounded
    var whole = rounded // scale_i
    var frac = rounded % scale_i
    var frac_str = str(frac)
    var missing = digits - len(frac_str)
    var pad = ""
    if missing > 0:
        for _i in range(missing):
            pad += "0"
    return sign + str(whole) + "." + pad + frac_str
# Экспоненциальная запись вида 1.2e-15.
fn fmt_sci(value: Float64, digits: Int) -> String:
    if value == 0.0:
        return "0.0e+00"
    var sign = ""
    var v = value
    if v < 0.0:
        sign = "-"
        v = -v
    var exp = 0
    while v >= 10.0:
        v = v / 10.0
        exp += 1
    while v < 1.0:
        v = v * 10.0
        exp -= 1
    var mantissa = fmt_fixed(v, digits)
    var esign = "+"
    var e = exp
    if e < 0:
        esign = "-"
        e = -e
    var edigits = str(e)
    if len(edigits) < 2:
        edigits = "0" + edigits
    return sign + mantissa + "e" + esign + edigits
# Рекурсивное БПФ: x = [re0, im0, ..., re(N-1), im(N-1)], N - степень двойки.
fn fft(x: List[Float64]) raises -> List[Float64]:
    if len(x) % 2 != 0:
        raise Error("fft: input length must be even (interleaved re/im pairs)")
    var n = len(x) // 2
    if n < 1:
        raise Error("fft: input must contain at least one sample")
    if not is_power_of_two(n):
        raise Error("fft: number of samples must be a power of two, got " + str(n))
    var out = List[Float64]()
    if n == 1:
        # База рекурсии: ДПФ одного отсчёта - сам отсчёт.
        out.append(x[0])
        out.append(x[1])
        return out
    # Чётные и нечётные отсчёты - в отдельные массивы половинной длины.
    var even = List[Float64]()
    var odd = List[Float64]()
    for i in range(0, n, 2):
        even.append(x[2 * i])
        even.append(x[2 * i + 1])
        odd.append(x[2 * (i + 1)])
        odd.append(x[2 * (i + 1) + 1])
    var fe = fft(even)
    var fo = fft(odd)
    var half = n // 2
    var t_re = List[Float64]()
    var t_im = List[Float64]()
    for k in range(half):
        # Поворотный множитель W_N^k = exp(-2*pi*i*k/N) считается через cos/sin.
        var angle = -TAU * Float64(k) / Float64(n)
        var wr = cos(angle)
        var wi = sin(angle)
        var tr = wr * fo[2 * k] - wi * fo[2 * k + 1]
        var ti = wr * fo[2 * k + 1] + wi * fo[2 * k]
        t_re.append(tr)
        t_im.append(ti)
        out.append(fe[2 * k] + tr)
        out.append(fe[2 * k + 1] + ti)
    for k in range(half):
        out.append(fe[2 * k] - t_re[k])
        out.append(fe[2 * k + 1] - t_im[k])
    return out
# Наивное ДПФ за O(N^2) - эталон точности для сравнения с БПФ.
fn dft(x: List[Float64]) -> List[Float64]:
    var n = len(x) // 2
    var out = List[Float64]()
    for k in range(n):
        var sum_re = 0.0
        var sum_im = 0.0
        for t in range(n):
            var angle = -TAU * Float64(k) * Float64(t) / Float64(n)
            var c = cos(angle)
            var s = sin(angle)
            var xr = x[2 * t]
            var xi = x[2 * t + 1]
            sum_re += xr * c - xi * s
            sum_im += xr * s + xi * c
        out.append(sum_re)
        out.append(sum_im)
    return out
# Максимум |БПФ - ДПФ|, отнесённый к максимальной амплитуде эталонного спектра:
# так ошибка не взрывается на компонентах, где само ДПФ даёт только шум округления.
fn max_relative_error(fast: List[Float64], naive: List[Float64]) -> Float64:
    var peak = 0.0
    for i in range(len(naive)):
        var a = naive[i]
        if a < 0.0:
            a = -a
        if a > peak:
            peak = a
    if peak == 0.0:
        peak = 1.0
    var worst = 0.0
    for i in range(len(fast)):
        var diff = fast[i] - naive[i]
        if diff < 0.0:
            diff = -diff
        if diff > worst:
            worst = diff
    return worst / peak
# Воспроизводимый псевдослучайный сигнал для замеров (LCG Парка - Мюллера).
fn make_bench_signal(n: Int) -> List[Float64]:
    var x = List[Float64]()
    var seed = 12345.0
    for _i in range(n):
        var nxt = seed * 16807.0
        seed = nxt - Float64(Int(nxt / 2147483647.0)) * 2147483647.0
        x.append(seed / 2147483647.0 - 0.5)
        x.append(0.0)
    return x
# Чтение и проверка файла: N в первой непустой строке, затем ровно N пар чисел.
fn read_signal(filename: String) raises -> List[Float64]:
    var path = Path(filename)
    if not path.exists():
        raise Error("input file not found: " + filename)
    var lines = path.read_text().split("\n")
    var idx = 0
    while idx < len(lines) and len(lines[idx].strip(" \t\r")) == 0:
        idx += 1
    if idx >= len(lines):
        raise Error("input file is empty: " + filename)
    var n = 0
    var tokens = 0
    for piece in lines[idx].split(" "):
        if len(piece) == 0:
            continue
        tokens += 1
        if tokens > 1:
            raise Error("line 1: expected exactly one integer N")
        n = Int(piece)
    if tokens == 0:
        raise Error("line 1: missing N")
    if n <= 0:
        raise Error("N must be positive, got " + str(n))
    if not is_power_of_two(n):
        raise Error("N must be a power of two, got " + str(n))
    var samples = List[Float64]()
    var lineno = idx + 1
    while lineno < len(lines):
        var line = lines[lineno].strip(" \t\r")
        if len(line) > 0:
            var values = List[Float64]()
            for piece in line.split(" "):
                if len(piece) > 0:
                    values.append(Float64(piece))
            if len(values) != 2:
                raise Error("line " + str(lineno + 1) + ": expected two numbers re im")
            samples.append(values[0])
            samples.append(values[1])
        lineno += 1
    if len(samples) != 2 * n:
        raise Error("expected " + str(n) + " sample lines, got " + str(len(samples) // 2))
    return samples
# spectrum.csv: заголовок и строки k,re,im,amplitude,phase.
fn write_spectrum(filename: String, spectrum: List[Float64], n: Int) raises:
    var csv = "k,re,im,amplitude,phase\n"
    for k in range(n):
        var re = spectrum[2 * k]
        var im = spectrum[2 * k + 1]
        var amplitude = sqrt(re * re + im * im)
        var phase = atan2(im, re)
        csv += str(k) + "," + fmt_fixed(re, 6) + "," + fmt_fixed(im, 6) + "," + fmt_fixed(amplitude, 6) + "," + fmt_fixed(phase, 6) + "\n"
    Path(filename).write_text(csv)
fn run() raises:
    var signal = read_signal("signal.txt")
    var n = len(signal) // 2
    var fast = fft(signal)
    var naive = dft(signal)
    var error = max_relative_error(fast, naive)
    write_spectrum("spectrum.csv", fast, n)
    print("N=" + str(n))
    for k in range(n):
        var re = fast[2 * k]
        var im = fast[2 * k + 1]
        var amplitude = sqrt(re * re + im * im)
        var phase = atan2(im, re)
        print("k=" + str(k) + " re=" + fmt_fixed(re, 6) + " im=" + fmt_fixed(im, 6) + " amp=" + fmt_fixed(amplitude, 6) + " phase=" + fmt_fixed(phase, 6))
    print("max_rel_error=" + fmt_sci(error, 1))
    # Замеры времени БПФ и наивного ДПФ для N = 1024, 4096, 16384.
    var sizes = List[Int]()
    sizes.append(1024)
    sizes.append(4096)
    sizes.append(16384)
    for i in range(len(sizes)):
        var m = sizes[i]
        var bench = make_bench_signal(m)
        var t0 = perf_counter_ns()
        var fast_bench = fft(bench)
        var t1 = perf_counter_ns()
        var t2 = perf_counter_ns()
        var naive_bench = dft(bench)
        var t3 = perf_counter_ns()
        if max_relative_error(fast_bench, naive_bench) > 1e-9:
            raise Error("consistency check failed for N=" + str(m) + ": fft and dft disagree")
        var fft_seconds = Float64(t1 - t0) / 1000000000.0
        var dft_seconds = Float64(t3 - t2) / 1000000000.0
        print("N=" + str(m) + " fft=" + fmt_fixed(fft_seconds, 6) + "s dft=" + fmt_fixed(dft_seconds, 6) + "s")
fn main() raises:
    run()