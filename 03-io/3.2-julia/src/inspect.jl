#!/usr/bin/env julia
# 3.2. Инвентаризация каталога и поиск дубликатов (только стандартная библиотека Julia).
# Запуск: julia inspect.jl <каталог> <минимальный размер, байт> <файл отчёта>
# Коды возврата: 0 — успех; 1 — неверные аргументы; 2 — каталог недоступен; 3 — отчёт не записан.
using SHA, Printf, Dates

const NO_EXT = "(без расширения)"
const CONSOLE_EXT_LIMIT = 15
const DEFAULT_TOP = 10
const REPORT_TOP = 20

struct FileEntry; path::String; rel::String; size::Int64; mtime::Float64; ext::String; end
struct DupGroup; size::Int64; digest::String; files::Vector{FileEntry}; end
mutable struct ScanResult
    dirs::Int; files::Int; skipped_small::Int; skipped_links::Int
    total_bytes::Int128
    entries::Vector{FileEntry}
    errors::Vector{Tuple{String,String}}
end
ScanResult() = ScanResult(0, 0, 0, 0, Int128(0), FileEntry[], Tuple{String,String}[])
wasted(g::DupGroup) = Int128(g.size) * (length(g.files) - 1)
total_wasted(groups) = isempty(groups) ? Int128(0) : sum(wasted, groups)

function human_size(bytes::Integer)
    units = ("B", "KiB", "MiB", "GiB", "TiB", "PiB")
    value, idx = Float64(bytes), 1
    while value >= 1024.0 && idx < length(units)
        value /= 1024.0; idx += 1
    end
    idx == 1 && return string(bytes, " B")
    return @sprintf("%.1f %s", value, units[idx])
end
function plural_ru(n::Integer, one::String, few::String, many::String)
    n10, n1 = mod(n, 100), mod(n, 10)
    (11 <= n10 <= 14) && return many
    return n1 == 1 ? one : (2 <= n1 <= 4 ? few : many)
end
ext_of(name::AbstractString) = (ext = splitext(name)[2]; isempty(ext) ? NO_EXT : lowercase(ext))
display_path(rel::AbstractString) = replace(rel, '\\' => '/')
stamp(mtime::Float64) = Dates.format(Dates.unix2datetime(mtime), "yyyy-mm-dd HH:MM:SS") * " UTC"

# Потоковый SHA-256: файл не читается в память целиком.
function file_hash(path::String)
    digest = open(path, "r") do io
        bytes2hex(sha256(io))
    end
    return digest
end

# Рекурсивный обход. Символьные ссылки не обходятся вовсе — это и есть защита от
# циклов; ошибки доступа к отдельным файлам/каталогам копятся в res.errors.
function scan_dir!(res::ScanResult, dir::String, rel::String, min_size::Int64)
    names = try
        readdir(dir)
    catch err
        loc = isempty(rel) ? "." : display_path(rel)
        push!(res.errors, (loc, "не удалось прочитать каталог: " * sprint(showerror, err)))
        return
    end
    res.dirs += 1
    for name in names
        full = joinpath(dir, name)
        child = isempty(rel) ? name : joinpath(rel, name)
        if islink(full)
            res.skipped_links += 1
            continue
        elseif isdir(full)
            scan_dir!(res, full, child, min_size)
            continue
        end
        isfile(full) || continue
        st = try
            stat(full)
        catch err
            push!(res.errors, (display_path(child), "не удалось прочитать метаданные: " * sprint(showerror, err)))
            continue
        end
        size = Int64(st.size)
        if size < min_size; res.skipped_small += 1; continue; end
        res.files += 1
        res.total_bytes += size
        push!(res.entries, FileEntry(full, child, size, Float64(st.mtime), ext_of(name)))
    end
end

function find_duplicates(entries::Vector{FileEntry}, errors::Vector{Tuple{String,String}})
    by_size = Dict{Int64,Vector{FileEntry}}()
    for e in entries
        push!(get!(by_size, e.size, FileEntry[]), e)
    end
    groups = DupGroup[]
    for (size, same_size) in by_size
        length(same_size) < 2 && continue
        by_hash = Dict{String,Vector{FileEntry}}()
        for e in same_size
            digest = try
                file_hash(e.path)
            catch err
                push!(errors, (display_path(e.rel), "не удалось вычислить хеш: " * sprint(showerror, err)))
                continue
            end
            push!(get!(by_hash, digest, FileEntry[]), e)
        end
        for (digest, same) in by_hash
            length(same) < 2 && continue
            sort!(same, by = f -> f.rel)
            push!(groups, DupGroup(size, digest, same))
        end
    end
    sort!(groups, by = g -> (-wasted(g), g.size, g.digest))
    return groups
end

function summarize_extensions(entries::Vector{FileEntry})
    stats = Dict{String,Tuple{Int,Int128}}()
    for e in entries
        n, bytes = get(stats, e.ext, (0, Int128(0)))
        stats[e.ext] = (n + 1, bytes + e.size)
    end
    result = Vector{Tuple{String,Int,Int128}}()
    for (ext, val) in stats
        push!(result, (ext, val[1], val[2]))
    end
    sort!(result, by = x -> (-x[3], -x[2], x[1]))
    return result
end
function ext_line(ext::String, n::Int, bytes::Integer)
    word = plural_ru(n, "файл", "файла", "файлов")
    return rpad(ext, 12) * lpad(string(n), 6) * " " * rpad(word, 7) * lpad(human_size(bytes), 11)
end

function print_console(res::ScanResult, groups::Vector{DupGroup}, exts, min_size::Int64, report_path::String)
    println("files=", res.files, " dirs=", res.dirs, " total=", human_size(res.total_bytes))
    shown = min(CONSOLE_EXT_LIMIT, length(exts))
    for i in 1:shown
        ext, n, bytes = exts[i]
        println(ext_line(ext, n, bytes))
    end
    length(exts) > shown && println("… ещё ", length(exts) - shown, " расширений — см. отчёт")
    top = sort(res.entries, by = e -> (-e.size, e.rel))[1:min(DEFAULT_TOP, length(res.entries))]
    println("топ-", DEFAULT_TOP, ":")
    isempty(top) && println("  (нет файлов, прошедших фильтр)")
    for e in top
        println("  ", rpad(human_size(e.size), 9), display_path(e.rel))
    end
    println("дубликаты:")
    isempty(groups) && println("  (не найдено)")
    for (i, g) in enumerate(groups)
        n = length(g.files)
        println("  группа ", i, " (", n, " ", plural_ru(n, "файл", "файла", "файлов"), ", ",
                human_size(g.size), "):")
        for e in g.files
            println("    ", display_path(e.rel))
        end
    end
    println("дубликатов: ", length(groups), " ",
            plural_ru(length(groups), "группа", "группы", "групп"),
            ", можно освободить ", human_size(total_wasted(groups)))
    res.skipped_small > 0 && println("пропущено (меньше ", min_size, " B): ", res.skipped_small, " ",
                                     plural_ru(res.skipped_small, "файл", "файла", "файлов"))
    res.skipped_links > 0 && println("символьных ссылок пропущено: ", res.skipped_links)
    isempty(res.errors) || println("ошибок доступа: ", length(res.errors), " (подробности в отчёте)")
    println("отчёт записан: ", report_path)
end

function write_report(io::IO, root::String, min_size::Int64, res::ScanResult,
                      groups::Vector{DupGroup}, exts)
    println(io, "ОТЧЁТ: инвентаризация каталога и поиск дубликатов")
    println(io, "каталог:            ", display_path(root))
    println(io, "минимальный размер: ", min_size, " B")
    println(io, "сформирован:        ", Dates.format(now(), "yyyy-mm-dd HH:MM:SS"))
    println(io, "\n== СВОДКА ==",
            "\nфайлов проанализировано:  ", res.files,
            "\nкаталогов:                ", res.dirs,
            "\nсуммарный размер:         ", human_size(res.total_bytes),
            "\nсимвольных ссылок:        ", res.skipped_links, " (не обходятся)",
            "\nпропущено (< ", min_size, " B):  ", res.skipped_small)
    println(io, "\n== РАСШИРЕНИЯ ==")
    isempty(exts) && println(io, "нет данных")
    for (ext, n, bytes) in exts
        println(io, ext_line(ext, n, bytes))
    end
    println(io, "\n== КРУПНЕЙШИЕ ФАЙЛЫ (топ-", REPORT_TOP, ") ==")
    top = sort(res.entries, by = e -> (-e.size, e.rel))[1:min(REPORT_TOP, length(res.entries))]
    isempty(top) && println(io, "нет данных")
    for (i, e) in enumerate(top)
        println(io, lpad(string(i), 3), ". ", rpad(human_size(e.size), 9), display_path(e.rel),
                "   изменён ", stamp(e.mtime))
    end
    println(io, "\n== ДУБЛИКАТЫ ==")
    isempty(groups) && println(io, "не найдено")
    for (i, g) in enumerate(groups)
        n = length(g.files)
        println(io, "группа ", i, ": ", n, " ", plural_ru(n, "файл", "файла", "файлов"),
                ", размер ", human_size(g.size), ", можно освободить ", human_size(wasted(g)))
        println(io, "  sha256: ", g.digest)
        for e in g.files
            println(io, "  ", display_path(e.rel), "   ", human_size(e.size), "   изменён ", stamp(e.mtime))
        end
    end
    println(io, "\n== ОШИБКИ ДОСТУПА ==")
    isempty(res.errors) && println(io, "нет")
    for (loc, msg) in res.errors
        println(io, display_path(loc), ": ", msg)
    end
    println(io, "\n== ИТОГ ==",
            "\nвсего файлов: ", res.files, ", каталогов: ", res.dirs,
            ", суммарный размер: ", human_size(res.total_bytes),
            "\nгрупп дубликатов: ", length(groups), ", можно освободить: ", human_size(total_wasted(groups)))
end

function usage_error(msg::String)
    println(stderr, "Ошибка: ", msg)
    println(stderr, "Использование: julia inspect.jl <каталог> <минимальный размер, байт> <файл отчёта>")
    return 1
end

function main(args::Vector{String})
    length(args) == 3 || return usage_error("нужно ровно три аргумента, получено " * string(length(args)))
    raw_dir, raw_min, raw_report = args
    min_size = tryparse(Int64, raw_min)
    (min_size === nothing || min_size < 0) &&
        return usage_error("минимальный размер должен быть целым числом >= 0 (получено: " * raw_min * ")")
    root = String(Base.Filesystem.expanduser(raw_dir))
    if !isdir(root)
        println(stderr, "Ошибка: каталог не найден или не является каталогом: ", root)
        return 2
    end
    root_display = abspath(root)
    res = ScanResult()
    scan_dir!(res, root, "", min_size)
    if res.dirs == 0
        println(stderr, "Ошибка: не удалось прочитать каталог: ", root_display)
        return 2
    end
    groups = find_duplicates(res.entries, res.errors)
    exts = summarize_extensions(res.entries)
    report_path = abspath(raw_report)
    try
        open(report_path, "w") do io
            write_report(io, root_display, min_size, res, groups, exts)
        end
    catch err
        println(stderr, "Ошибка: не удалось записать отчёт ", report_path, ": ", sprint(showerror, err))
        return 3
    end
    print_console(res, groups, exts, min_size, report_path)
    return 0
end
exit(main(ARGS))