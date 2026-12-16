// 4.4. Кэширующий TCP-прокси (ODIN). Протокол (строки, конец — \n или \r\n):
//   клиент   -> прокси:   GET <ключ> | STATS | QUIT
//   прокси   -> upstream: GET <ключ>
//   upstream -> прокси:   VALUE <ключ> <данные> | MISS <ключ>
//   прокси   -> клиент:   VALUE <ключ> <данные> | MISS <ключ> | ERR <причина> | BYE
// Поток на клиента (не больше MAX_CLIENTS). Кэш и статистика под state.mu,
// записи живут TTL и вытесняются при обращении и фоновым уборщиком. Поход
// в upstream сериализован fetch_mu: ожидающие потоки после разблокировки
// заново проверяют кэш, поэтому запросы одного ключа не дублируются.
package main

import "base:runtime"
import "core:c/libc"
import "core:fmt"
import "core:net"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"

MAX_CLIENTS :: 8
MAX_LINE :: 1024
RECV_BUFFER :: 2048
DEFAULT_TTL_SECONDS :: 5

Options :: struct {
	listen_port:   int,
	upstream_port: int,
	ttl_seconds:   int,
	ttl:           time.Duration,
	upstream_host: string,
}

Entry :: struct {
	key:       string,
	line:      string,
	stored_at: time.Time,
}

State :: struct {
	mu:       sync.Mutex,
	entries:  map[string]Entry,
	hits:     int,
	misses:   int,
	requests: int,
	total_ms: f64,
}

options: Options
state: State
fetch_mu: sync.Mutex
log_mu: sync.Mutex
client_slots: sync.Sema
listener_socket: net.TCP_Socket
listener_ready: b32
shutdown_requested: b32
NEWLINE: [1]u8 = {'\n'}

// ----------------------------------------------------------------------------
// Аргументы командной строки
// ----------------------------------------------------------------------------

die :: proc(message: string) -> ! {
	fmt.eprintf("proxy: %s\n", message)
	fmt.eprintln("Использование: proxy <порт> <адрес upstream> <порт upstream> [--ttl секунды]")
	os.exit(2)
}

parse_port :: proc(text: string) -> (port: int, ok: bool) {
	value, parsed := strconv.parse_int(text, 10)
	if !parsed || value < 1 || value > 65535 { return 0, false }
	return value, true
}

parse_options :: proc() -> Options {
	args := os.args
	if len(args) < 4 { die("недостаточно аргументов") }
	listen_port, listen_ok := parse_port(args[1])
	if !listen_ok { die("некорректный порт прокси") }
	upstream_port, upstream_ok := parse_port(args[3])
	if !upstream_ok { die("некорректный порт upstream") }
	if len(args[2]) == 0 { die("пустой адрес upstream") }

	result := Options {
		listen_port   = listen_port,
		upstream_port = upstream_port,
		ttl_seconds   = DEFAULT_TTL_SECONDS,
		ttl           = DEFAULT_TTL_SECONDS * time.Second,
		upstream_host = args[2],
	}
	i := 4
	for i < len(args) {
		if args[i] != "--ttl" { die(fmt.tprintf("неизвестный аргумент %q", args[i])) }
		if i + 1 >= len(args) { die("для --ttl не указано значение") }
		seconds, parsed := strconv.parse_int(args[i + 1], 10)
		if !parsed || seconds <= 0 { die("--ttl должен быть положительным числом секунд") }
		result.ttl_seconds = seconds
		result.ttl = time.Duration(seconds) * time.Second
		i += 2
	}
	return result
}

// ----------------------------------------------------------------------------
// Остановка по сигналу: обработчик выполняется в отдельном потоке, печатать
// в нём нельзя — только ставим флаг и закрываем слушающий сокет, чтобы accept
// вернул ошибку. Итоговую статистику печатает main, поэтому она не теряется.
// ----------------------------------------------------------------------------

handle_signal :: proc "c" (signal: i32) {
	context = runtime.default_context()
	sync.atomic_store(&shutdown_requested, true)
	if sync.atomic_load(&listener_ready) { net.close(listener_socket) }
}

// ----------------------------------------------------------------------------
// Кэш: строка ответа + время записи; ключи и строки клонируются, память
// освобождается при вытеснении.
// ----------------------------------------------------------------------------

cache_lookup :: proc(key: string) -> (line: string, hit: bool) {
	sync.mutex_lock(&state.mu)
	defer sync.mutex_unlock(&state.mu)

	entry, exists := state.entries[key]
	if !exists { return "", false }
	if time.since(entry.stored_at) >= options.ttl {
		delete_key(&state.entries, key)
		delete(entry.key)
		delete(entry.line)
		return "", false
	}
	return strings.clone(entry.line), true
}

cache_store :: proc(key: string, line: string) {
	key_copy := strings.clone(key)
	line_copy := strings.clone(line)

	sync.mutex_lock(&state.mu)
	defer sync.mutex_unlock(&state.mu)
	if old, exists := state.entries[key]; exists {
		delete(old.key)
		delete(old.line)
	}
	state.entries[key_copy] = Entry{key = key_copy, line = line_copy, stored_at = time.now()}
}

cache_sweep :: proc() -> (live: int) {
	expired := make([dynamic]string, 0, 8)
	defer delete(expired)

	sync.mutex_lock(&state.mu)
	defer sync.mutex_unlock(&state.mu)
	for key, entry in state.entries {
		if time.since(entry.stored_at) >= options.ttl { append(&expired, key) }
	}
	for key in expired {
		if entry, exists := state.entries[key]; exists {
			delete_key(&state.entries, key)
			delete(entry.key)
			delete(entry.line)
		}
	}
	return len(state.entries)
}

// ----------------------------------------------------------------------------
// Статистика и журнал
// ----------------------------------------------------------------------------

stats_line :: proc() -> string {
	live := cache_sweep()

	sync.mutex_lock(&state.mu)
	hits, misses := state.hits, state.misses
	requests, total := state.requests, state.total_ms
	sync.mutex_unlock(&state.mu)

	average := 0.0
	if requests > 0 { average = total / f64(requests) }
	return fmt.aprintf("STATS hits=%d misses=%d entries=%d avg=%.3fms", hits, misses, live, average)
}

stats_record :: proc(hit: bool, elapsed: time.Duration) {
	sync.mutex_lock(&state.mu)
	defer sync.mutex_unlock(&state.mu)
	if hit { state.hits += 1 } else { state.misses += 1 }
	state.requests += 1
	state.total_ms += time.duration_milliseconds(elapsed)
}

log_event :: proc(key, source: string, elapsed: time.Duration) {
	hour, minute, second, nanos := time.precise_clock(time.now())

	sync.mutex_lock(&log_mu)
	defer sync.mutex_unlock(&log_mu)
	fmt.printfln("[%02d:%02d:%02d.%03d] key=%s source=%s %.3fms", hour, minute, second,
		nanos / 1_000_000, key, source, time.duration_milliseconds(elapsed))
}

// ----------------------------------------------------------------------------
// Сеть
// ----------------------------------------------------------------------------

// net.send при необходимости досылает остаток буфера сам.
send_line :: proc(socket: net.TCP_Socket, line: string) -> bool {
	if _, err := net.send(socket, transmute([]byte)line); err != .None { return false }
	_, err := net.send(socket, NEWLINE[:])
	return err == .None
}

// Читает одну строку, обрезает пробелы и возвращает копию.
read_line :: proc(socket: net.TCP_Socket) -> (line: string, ok: bool) {
	sb := strings.builder_make()
	defer strings.builder_destroy(&sb)

	buffer: [RECV_BUFFER]u8
	for {
		bytes_read, err := net.recv(socket, buffer[:])
		for i in 0 ..< bytes_read {
			ch := buffer[i]
			if ch == '\n' { return strings.clone(strings.trim_space(strings.to_string(sb))), true }
			if ch != '\r' { strings.write_byte(&sb, ch) }
		}
		if err != .None || bytes_read <= 0 { return "", false }
	}
}

// Запрашивает ответ у upstream; ok == false — сервер недоступен или ответил
// не по протоколу.
fetch_upstream :: proc(key: string) -> (response: string, found: bool, ok: bool) {
	socket, dial_error := net.dial_tcp_from_hostname_with_port_override(options.upstream_host, options.upstream_port)
	if dial_error != nil { return "", false, false }
	defer net.close(socket)

	request := fmt.aprintf("GET %s", key)
	defer delete(request)
	if !send_line(socket, request) { return "", false, false }

	line, read_ok := read_line(socket)
	if !read_ok { return "", false, false }
	if strings.has_prefix(line, "VALUE ") { return line, true, true }
	if line == "MISS" || strings.has_prefix(line, "MISS ") { return line, false, true }
	delete(line)
	return "", false, false
}

// ----------------------------------------------------------------------------
// Обработка запросов
// ----------------------------------------------------------------------------

serve_hit :: proc(socket: net.TCP_Socket, key, line: string, start: time.Time) {
	elapsed := time.since(start)
	stats_record(true, elapsed)
	send_line(socket, line)
	delete(line)
	log_event(key, "cache", elapsed)
}

serve_get :: proc(socket: net.TCP_Socket, key: string) {
	start := time.now()
	if line, hit := cache_lookup(key); hit {
		serve_hit(socket, key, line, start)
		return
	}

	sync.mutex_lock(&fetch_mu)
	defer sync.mutex_unlock(&fetch_mu)
	// Пока ждали доступа к upstream, кэш мог заполнить другой поток.
	if line, hit := cache_lookup(key); hit {
		serve_hit(socket, key, line, start)
		return
	}

	response, found, ok := fetch_upstream(key)
	elapsed := time.since(start)
	switch {
	case !ok:
		stats_record(false, elapsed)
		send_line(socket, "ERR upstream_unavailable")
		log_event(key, "upstream-error", elapsed)
	case found:
		cache_store(key, response)
		stats_record(false, elapsed)
		send_line(socket, response)
		log_event(key, "upstream", elapsed)
	case:
		stats_record(false, elapsed)
		send_line(socket, response)
		log_event(key, "upstream-miss", elapsed)
	}
	if len(response) > 0 { delete(response) }
}

// Возвращает false, если соединение пора закрыть (QUIT или ошибка записи).
handle_request :: proc(socket: net.TCP_Socket, line: string) -> bool {
	command, argument := line, ""
	if space := strings.index_byte(line, ' '); space >= 0 {
		command = line[:space]
		argument = strings.trim_space(line[space + 1:])
	}
	switch command {
	case "GET":
		if len(argument) == 0 { return send_line(socket, "ERR GET requires a key") }
		serve_get(socket, argument)
		return true
	case "STATS":
		report := stats_line()
		defer delete(report)
		return send_line(socket, report)
	case "QUIT":
		send_line(socket, "BYE")
		return false
	case:
		return send_line(socket, "ERR unknown command")
	}
}

// Цикл обслуживания клиента: принимаем байты и режем поток на строки.
handle_client :: proc(socket: net.TCP_Socket) {
	sb := strings.builder_make()
	defer strings.builder_destroy(&sb)

	buffer: [RECV_BUFFER]u8
	for {
		bytes_read, err := net.recv(socket, buffer[:])
		for i in 0 ..< bytes_read {
			ch := buffer[i]
			if ch == '\n' {
				line := strings.trim_space(strings.to_string(sb))
				if len(line) > 0 && !handle_request(socket, line) { return }
				strings.builder_reset(&sb)
			} else if ch != '\r' {
				if len(strings.to_string(sb)) >= MAX_LINE {
					send_line(socket, "ERR line too long")
					return
				}
				strings.write_byte(&sb, ch)
			}
		}
		if err != .None || bytes_read <= 0 { return }
	}
}

client_thread :: proc(socket: net.TCP_Socket) {
	handle_client(socket)
	net.close(socket)
	sync.sema_post(&client_slots)
}

// Периодически вытесняет просроченные записи, чтобы кэш не разрастался.
janitor_thread :: proc() {
	for {
		time.sleep(500 * time.Millisecond)
		if sync.atomic_load(&shutdown_requested) { return }
		cache_sweep()
	}
}

// ----------------------------------------------------------------------------
// main
// ----------------------------------------------------------------------------

main :: proc() {
	options = parse_options()
	state.entries = make(map[string]Entry)
	libc.signal(libc.SIGINT, handle_signal)
	libc.signal(libc.SIGTERM, handle_signal)
	sync.sema_post(&client_slots, MAX_CLIENTS)

	listener, listen_error := net.listen_tcp(net.Endpoint{address = net.IP4_Address{}, port = options.listen_port}, 128)
	if listen_error != nil {
		fmt.eprintf("proxy: не удалось открыть порт %d: %v\n", options.listen_port, listen_error)
		os.exit(1)
	}
	listener_socket = listener
	sync.atomic_store(&listener_ready, true)
	fmt.printfln("proxy: слушаю 0.0.0.0:%d -> upstream %s:%d (ttl=%ds, max клиентов=%d)",
		options.listen_port, options.upstream_host, options.upstream_port,
		options.ttl_seconds, MAX_CLIENTS)
	thread.create_and_start(janitor_thread, self_cleanup = true)

	for {
		sync.sema_wait(&client_slots)
		if sync.atomic_load(&shutdown_requested) {
			sync.sema_post(&client_slots)
			break
		}
		client, _, accept_error := net.accept_tcp(listener)
		if accept_error != .None {
			sync.sema_post(&client_slots)
			if sync.atomic_load(&shutdown_requested) { break }
			fmt.eprintf("proxy: accept завершился ошибкой: %v\n", accept_error)
			time.sleep(50 * time.Millisecond)
			continue
		}
		handle := thread.create_and_start_with_poly_data(client, client_thread, self_cleanup = true)
		if handle == nil {
			fmt.eprintln("proxy: не удалось создать поток клиента")
			net.close(client)
			sync.sema_post(&client_slots)
		}
	}

	fmt.printfln("proxy: остановка по сигналу")
	report := stats_line()
	fmt.printfln("%s", report)
	delete(report)
	net.close(listener)
}