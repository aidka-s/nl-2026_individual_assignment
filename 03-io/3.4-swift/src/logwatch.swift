// logwatch.swift — мониторинг растущего лог-файла (tail -f) с фильтрами.
// logwatch <файл> [--grep <подстрока>] [--level <ERROR|WARN|INFO|DEBUG>] [--follow] [--no-color]
import Foundation

#if canImport(Glibc)
import Glibc
#elseif canImport(Darwin)
import Darwin
#elseif canImport(ucrt)
import ucrt
#endif

let knownLevels = ["ERROR", "WARN", "INFO", "DEBUG"]
let levelColors: [String: String] = [
    "ERROR": "\u{001B}[31m", "WARN": "\u{001B}[33m",
    "INFO": "\u{001B}[32m", "DEBUG": "\u{001B}[36m",
]
let colorReset = "\u{001B}[0m"
let pollInterval: TimeInterval = 0.25
let readChunkSize = 64 * 1024
let usageText = """
Использование: logwatch <файл> [--grep <подстрока>] [--level <уровень>] [--follow] [--no-color]
  --grep <подстрока>  только строки, содержащие подстроку (регистр важен)
  --level <уровень>   только строки уровня ERROR, WARN, INFO или DEBUG
  --follow            ждать новых строк до Ctrl+C;  --no-color — без ANSI-подсветки
"""

func write(_ text: String, to stream: FileHandle = .standardOutput) {
    guard let data = text.data(using: .utf8) else { return }
    try? stream.write(contentsOf: data)
}

var interruptRequested: Int32 = 0
func handleSignal(_ number: Int32) { interruptRequested = 1 }

struct Options {
    var path: String
    var grep: String?
    var level: String?
    var follow: Bool
    var color: Bool
}
struct ArgumentError: Error { let message: String }

func parseArguments(_ arguments: [String]) throws -> Options {
    var options = Options(path: "", grep: nil, level: nil, follow: false, color: true)
    var index = 1
    while index < arguments.count {
        let argument = arguments[index]
        func value(for option: String) throws -> String {
            index += 1
            guard index < arguments.count else { throw ArgumentError(message: "для \(option) нужно значение") }
            return arguments[index]
        }
        switch argument {
        case "--grep", "-g":
            let pattern = try value(for: argument)
            guard !pattern.isEmpty else { throw ArgumentError(message: "пустая подстрока для --grep") }
            options.grep = pattern
        case "--level", "-l":
            let name = try value(for: argument).uppercased()
            guard knownLevels.contains(name) else { throw ArgumentError(message: "неизвестный уровень '\(name)'") }
            options.level = name
        case "--follow", "-f":
            options.follow = true
        case "--no-color":
            options.color = false
        default:
            guard !argument.hasPrefix("-") || argument == "-" else {
                throw ArgumentError(message: "неизвестный параметр '\(argument)'")
            }
            guard options.path.isEmpty else { throw ArgumentError(message: "лишний файл '\(argument)'") }
            options.path = argument
        }
        index += 1
    }
    guard !options.path.isEmpty else { throw ArgumentError(message: "не указан файл") }
    return options
}

/// Первое слово строки, совпадающее с названием уровня, и его диапазон.
func levelHit(in line: String) -> (level: String, range: Range<String.Index>)? {
    func isBoundary(_ character: Character) -> Bool {
        !(character.isLetter || character.isNumber || character == "_")
    }
    var index = line.startIndex
    while index < line.endIndex {
        if isBoundary(line[index]) {
            index = line.index(after: index)
            continue
        }
        var end = index
        while end < line.endIndex && !isBoundary(line[end]) {
            end = line.index(after: end)
        }
        let word = String(line[index..<end])
        if knownLevels.contains(word) { return (word, index..<end) }
        index = end
    }
    return nil
}
/// Готовая к печати строка или nil, если строку отсеяли фильтры.
func render(_ line: String, _ options: Options) -> String? {
    if let grep = options.grep, !line.contains(grep) { return nil }
    let hit = levelHit(in: line)
    if let level = options.level, hit?.level != level { return nil }
    guard options.color, let found = hit, let code = levelColors[found.level] else { return line }
    let prefix = String(line[line.startIndex..<found.range.lowerBound])
    let suffix = String(line[found.range.upperBound..<line.endIndex])
    return prefix + code + String(line[found.range]) + colorReset + suffix
}

func fileIdentity(_ path: String) -> (size: Int64, inode: UInt64)? {
    guard let attributes = try? FileManager.default.attributesOfItem(atPath: path) else { return nil }
    return ((attributes[.size] as? NSNumber)?.int64Value ?? 0,
            (attributes[.systemFileNumber] as? NSNumber)?.uint64Value ?? 0)
}
/// Читает файл с сохранением позиции и отдаёт только завершённые строки.
final class GrowingFileReader {
    private let path: String
    private var handle: FileHandle?
    private var partialLine = Data()
    private(set) var position: UInt64 = 0
    private(set) var identity: (size: Int64, inode: UInt64)?

    init(path: String) { self.path = path }
    deinit { handle?.closeFile() }
    var isOpen: Bool { handle != nil }

    func openAtStart() -> Bool {
        close()
        handle = FileHandle(forReadingAtPath: path)
        position = 0
        partialLine.removeAll()
        identity = fileIdentity(path)
        return handle != nil
    }
    func close() {
        handle?.closeFile()
        handle = nil
        identity = nil
    }
    func readAvailableLines() -> [String] {
        guard let handle = handle else { return [] }
        var lines: [String] = []
        while interruptRequested == 0 {
            do { try handle.seek(toOffset: position) } catch { break }
            let chunk = (try? handle.read(upToCount: readChunkSize)) ?? Data()
            if chunk.isEmpty { break }
            position += UInt64(chunk.count)
            lines += consumeLines(chunk)
        }
        return lines
    }
    private func consumeLines(_ chunk: Data) -> [String] {
        partialLine.append(chunk)
        var lines: [String] = []
        var start = partialLine.startIndex
        for end in partialLine.indices where partialLine[end] == 0x0A {
            var line = partialLine[start..<end]
            if line.last == 0x0D { line = line.dropLast() }
            lines.append(String(decoding: line, as: UTF8.self))
            start = end + 1
        }
        if start > partialLine.startIndex { partialLine = Data(partialLine[start...]) }
        return lines
    }
    /// Незавершённая последняя строка (нужна в режиме без --follow).
    func takePartialLine() -> String? {
        guard !partialLine.isEmpty else { return nil }
        var data = partialLine
        if data.last == 0x0D { data = data.dropLast() }
        partialLine.removeAll()
        return String(decoding: data, as: UTF8.self)
    }
}

func run() -> Int32 {
    signal(SIGINT, handleSignal)
    signal(SIGTERM, handleSignal)
    #if canImport(Glibc) || canImport(Darwin)
    signal(SIGPIPE, SIG_IGN)   // закрытый поток вывода не должен убивать процесс
    #endif

    let options: Options
    do {
        options = try parseArguments(CommandLine.arguments)
    } catch {
        let message = (error as? ArgumentError)?.message ?? "ошибка в аргументах"
        write("logwatch: \(message)\n\n\(usageText)", to: .standardError)
        return 1
    }

    let manager = FileManager.default
    var isDirectory: ObjCBool = false
    guard manager.fileExists(atPath: options.path, isDirectory: &isDirectory), !isDirectory.boolValue,
          manager.isReadableFile(atPath: options.path) else {
        write("logwatch: файл не найден или недоступен: \(options.path)\n", to: .standardError)
        return 2
    }
    let reader = GrowingFileReader(path: options.path)
    guard reader.openAtStart() else {
        write("logwatch: не удалось открыть файл: \(options.path)\n", to: .standardError)
        return 2
    }

    var total = 0, shown = 0, reopened = 0
    func emit(_ line: String) {
        total += 1
        guard let text = render(line, options) else { return }
        shown += 1
        write(text + "\n")
    }
    func report() {
        write("lines=\(total) shown=\(shown) hidden=\(total - shown) reopened=\(reopened)\n")
    }

    for line in reader.readAvailableLines() {
        emit(line)
        if interruptRequested != 0 { break }
    }
    if !options.follow {
        if let tail = reader.takePartialLine() { emit(tail) }
        report()
        return 0
    }

    while interruptRequested == 0 {
        if let current = fileIdentity(options.path) {
            let previous = reader.identity
            let rotated = previous == nil || previous!.inode != current.inode
            let truncated = previous != nil && current.size < Int64(reader.position)
            if (rotated || truncated) && reader.openAtStart() { reopened += 1 }
            if reader.isOpen {
                for line in reader.readAvailableLines() {
                    emit(line)
                    if interruptRequested != 0 { break }
                }
            }
        } else if reader.isOpen {
            reader.close()   // идёт ротация: файла временно нет, ждём новый
        }
        if interruptRequested == 0 { Thread.sleep(forTimeInterval: pollInterval) }
    }

    report()
    return 0
}

exit(run())