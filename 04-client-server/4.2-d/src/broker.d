/// Брокер сообщений pub/sub по темам (задача 4.2, язык D).
/// Протокол — по одной команде в строке, разделитель '\n' (можно '\r\n'):
///   SUB <topic>          -> OK subscribed <topic>
///   UNSUB <topic>        -> OK unsubscribed <topic>
///   PUB <topic> <текст>  -> OK delivered <n>
///   LIST                 -> <topic> <подписчиков> ... OK
///   QUIT                 -> BYE;   подписчику доставляется: MSG <topic> <текст>
/// Ошибки ввода: "ERR usage: ...", "ERR invalid topic", "ERR unknown command";
/// строка длиннее 4096 байт -> "ERR line too long", соединение закрывается.
///
/// Каждого клиента обслуживают два потока: читатель команд и писатель.
/// PUB не пишет в чужие сокеты, а только раскладывает строки по очередям
/// подписчиков, поэтому медленный клиент не блокирует остальных. Очередь
/// ограничена (--queue-limit, по умолчанию 100): при переполнении клиент
/// отключается с "ERR slow consumer ...". Очередь FIFO сохраняет порядок
/// сообщений в пределах темы.
module broker;

import core.stdc.signal : SIGINT, signal;
import core.sync.condition : Condition;
import core.sync.mutex : Mutex;
import core.thread : Thread;
import core.time : msecs;
import std.algorithm.sorting : sort;
import std.conv : ConvException, text, to;
import std.socket;
import std.stdio : stderr, writeln;
import std.string : strip;

version (Windows)
    pragma(lib, "ws2_32.lib"); // winsock; на других платформах не нужен

shared bool g_stop = false; /// выставляется обработчиком Ctrl+C
private Mutex logMutex;     /// строки в консоль не переплетаются

shared static this() { logMutex = new Mutex; }

/// Печатает строку целиком (вызывается из разных потоков).
private void logLine(string s) {
    logMutex.lock();
    try writeln(s);
    finally logMutex.unlock();
}

private void onInterrupt(int) nothrow @nogc { g_stop = true; }
private extern (C) void onInterruptC(int) nothrow @nogc { g_stop = true; }

private void installInterruptHandler() {
    // druntime объявляет тип обработчика то с C-, то с D-соглашением вызова;
    // выбираем тот вариант, который принимает компилятор.
    static if (__traits(compiles, signal(SIGINT, &onInterrupt)))
        signal(SIGINT, &onInterrupt);
    else
        signal(SIGINT, &onInterruptC);
}

/// Построчное чтение из сокета с буфером.
final class LineReader {
    private Socket sock;
    private char[4096] buf;
    private size_t start, end;
    private bool eof;
    bool lineTooLong; /// строка не влезла в буфер — соединение надо закрыть

    this(Socket sock) { this.sock = sock; }

    /// true — строка прочитана (без '\n'); false — конец потока, ошибка или
    /// переполнение буфера (см. lineTooLong).
    bool readLine(out string line) {
        line = null;
        for (;;) {
            foreach (i; start .. end) {
                if (buf[i] != '\n') continue;
                size_t last = i;
                if (last > start && buf[last - 1] == '\r') --last;
                line = buf[start .. last].idup;
                start = i + 1;
                if (start == end) { start = 0; end = 0; }
                return true;
            }
            if (eof) {
                if (start == end) return false;
                line = buf[start .. end].idup;
                start = 0; end = 0;
                return true;
            }
            if (end == buf.length) {
                if (start > 0) { // сдвигаем непрочитанный остаток к началу
                    foreach (k; 0 .. end - start) buf[k] = buf[start + k];
                    end -= start; start = 0;
                    continue;
                }
                lineTooLong = true;
                return false;
            }
            ptrdiff_t n;
            try n = sock.receive(cast(void[]) buf[end .. $], SocketFlags.NONE);
            catch (Exception) return false;
            if (n <= 0) { eof = true; continue; }
            end += cast(size_t) n;
        }
    }
}

/// Состояние подключённого клиента.
final class Client {
    Socket sock;
    size_t id;
    string[] pending; /// очередь исходящих строк (без '\n')
    size_t head;      /// индекс первой неотправленной строки
    string[] topics;  /// подписки клиента
    bool closed;      /// новые строки больше не принимаются
    bool removed;     /// клиент уже удалён из таблиц брокера
    bool slow;        /// отключён из-за переполнения очереди
    bool quit;        /// клиент сам попрощался (QUIT)

    this(Socket sock, size_t id) { this.sock = sock; this.id = id; }
}

/// Общее состояние сервера; изменяется только под mutex.
final class Broker {
    private Mutex mutex;
    private Condition cond;
    private Client[] clients;
    private Client[][string] subscribers;
    private Thread[] workers; /// держим ссылки, чтобы потоки не собрал GC
    private size_t queueLimit, nextId = 1, published, delivered, slowDropped;
    private Socket listener;

    this(size_t queueLimit, Socket listener) {
        this.queueLimit = queueLimit;
        this.listener = listener;
        mutex = new Mutex;
        cond = new Condition(mutex);
    }

    /// Регистрирует соединение и запускает потоки чтения и записи.
    void serve(Socket conn) {
        Client c;
        size_t online;
        mutex.lock();
        c = new Client(conn, nextId++);
        clients ~= c;
        online = clients.length;
        mutex.unlock();

        string peer = "?";
        try peer = conn.remoteAddress().toString(); catch (Exception) {}
        logLine(text("client #", c.id, " connected from ", peer, " (", online, " online)"));

        auto reader = new Thread({ readerLoop(c); });
        auto writer = new Thread({ writerLoop(c); });
        reader.isDaemon = true;
        writer.isDaemon = true;
        mutex.lock();
        workers ~= reader;
        workers ~= writer;
        mutex.unlock();
        reader.start();
        writer.start();
    }

    private void readerLoop(Client c) {
        auto reader = new LineReader(c.sock);
        for (;;) {
            string line;
            if (!reader.readLine(line)) {
                if (reader.lineTooLong) { sendError(c, "ERR line too long"); return; }
                closeClient(c, "connection closed by peer");
                return;
            }
            if (!handleCommand(c, line)) return; // QUIT: сокет закроет писатель
        }
    }

    /// Писатель — единственный, кто пишет в сокет этого клиента.
    private void writerLoop(Client c) {
        for (;;) {
            string line;
            bool finish = false;
            mutex.lock();
            for (;;) {
                if (c.pending.length > c.head) {
                    line = c.pending[c.head++];
                    if (c.head >= 64 || c.head == c.pending.length) {
                        c.pending = c.pending[c.head .. $];
                        c.head = 0;
                    }
                    break;
                }
                if (c.closed) { finish = true; break; }
                cond.wait();
            }
            mutex.unlock();
            if (finish) break;
            if (!sendLine(c.sock, line)) { closeClient(c, "send failed"); return; }
        }
        closeClient(c, c.slow ? "queue limit exceeded" : (c.quit ? "client quit" : "closed"));
    }

    private bool handleCommand(Client c, string line) {
        string s = strip(line);
        if (s.length == 0) return true; // пустые строки игнорируем
        size_t i = 0;
        while (i < s.length && s[i] != ' ' && s[i] != '\t') ++i;
        string cmd = asciiUpper(s[0 .. i]);
        string rest = strip(s[i .. $]);

        if (cmd == "SUB" || cmd == "UNSUB") {
            string topic;
            if (!oneTopic(rest, topic)) {
                reply(c, text("ERR usage: ", cmd, " <topic>"));
                return true;
            }
            if (!validTopic(topic)) { reply(c, "ERR invalid topic"); return true; }
            mutex.lock();
            bool changed = (cmd == "SUB") ? subscribeLocked(c, topic)
                                          : unsubscribeLocked(c, topic);
            enqueueLocked(c, text((cmd == "SUB" ? "OK subscribed " : "OK unsubscribed "), topic));
            mutex.unlock();
            logLine(text("client #", c.id, (cmd == "SUB" ? " subscribed " : " unsubscribed "),
                    topic, (changed ? "" : " (no change)")));
            return true;
        }

        if (cmd == "PUB") {
            size_t sp = 0;
            while (sp < rest.length && rest[sp] != ' ' && rest[sp] != '\t') ++sp;
            string topic = rest[0 .. sp];
            string message = strip(rest[sp .. $]);
            if (topic.length == 0 || message.length == 0) {
                reply(c, "ERR usage: PUB <topic> <text>");
                return true;
            }
            if (!validTopic(topic)) { reply(c, "ERR invalid topic"); return true; }
            size_t n = 0;
            mutex.lock();
            if (auto p = topic in subscribers)
                foreach (Client sub; *p)
                    if (enqueueLocked(sub, text("MSG ", topic, " ", message))) ++n;
            ++published;
            delivered += n;
            enqueueLocked(c, text("OK delivered ", n));
            mutex.unlock();
            logLine(text("client #", c.id, " published to ", topic, ", delivered ", n));
            return true;
        }

        if (cmd == "LIST") {
            if (rest.length != 0) { reply(c, "ERR usage: LIST"); return true; }
            string acc = "";
            mutex.lock();
            string[] topics;
            foreach (t, subs; subscribers)
                if (subs.length > 0) topics ~= t;
            sort(topics);
            foreach (t; topics) acc = text(acc, t, " ", subscribers[t].length, " ");
            enqueueLocked(c, text(acc, "OK"));
            mutex.unlock();
            return true;
        }

        if (cmd == "QUIT") {
            if (rest.length != 0) { reply(c, "ERR usage: QUIT"); return true; }
            mutex.lock();
            c.quit = true;
            enqueueLocked(c, "BYE");
            c.closed = true; // писатель дошлёт очередь (BYE) и закроет сокет
            cond.notifyAll();
            mutex.unlock();
            return false;
        }

        reply(c, "ERR unknown command");
        return true;
    }

    /// Кладёт строку в очередь клиента, не закрывая соединение.
    private void reply(Client c, string msg) {
        mutex.lock();
        enqueueLocked(c, msg);
        cond.notifyAll();
        mutex.unlock();
    }

    /// Кладёт строку и запрещает дальнейшие вставки (используется для ERR).
    private void sendError(Client c, string msg) {
        mutex.lock();
        enqueueLocked(c, msg);
        c.closed = true;
        cond.notifyAll();
        mutex.unlock();
    }

    /// Кладёт строку в очередь клиента; false — очередь переполнена, клиент
    /// помечен медленным и будет отключён. Вызывается под mutex.
    private bool enqueueLocked(Client c, string line) {
        if (c.closed || c.removed) return false;
        if (c.pending.length - c.head >= queueLimit) { markSlowLocked(c); return false; }
        c.pending ~= line;
        cond.notifyAll();
        return true;
    }

    /// Переполнение: оставляем только сообщение об отключении, остальное
    /// (уже не нужное клиенту) отбрасываем.
    private void markSlowLocked(Client c) {
        ++slowDropped;
        c.slow = true;
        c.closed = true;
        c.head = 0;
        c.pending = [text("ERR slow consumer: queue limit ", queueLimit, " exceeded")];
        cond.notifyAll();
        logLine(text("client #", c.id, " is slow: queue limit ", queueLimit,
                " exceeded, disconnecting"));
    }

    private bool subscribeLocked(Client c, string topic) {
        foreach (t; c.topics)
            if (t == topic) return false;
        c.topics ~= topic;
        if (auto p = topic in subscribers) *p ~= c;
        else subscribers[topic] = [c];
        return true;
    }

    private bool unsubscribeLocked(Client c, string topic) {
        bool had = false;
        string[] keep;
        foreach (t; c.topics) {
            if (t == topic) had = true;
            else keep ~= t;
        }
        c.topics = keep;
        auto p = topic in subscribers;
        if (!had || p is null) return had;
        Client[] left;
        foreach (x; *p)
            if (x !is c) left ~= x;
        if (left.length == 0) subscribers.remove(topic);
        else *p = left;
        return true;
    }

    /// Убирает клиента из таблиц и закрывает сокет ровно один раз.
    private void closeClient(Client c, string reason) {
        size_t online;
        mutex.lock();
        if (c.removed) { mutex.unlock(); return; }
        c.removed = true;
        c.closed = true;

        Client[] keep;
        foreach (x; clients)
            if (x !is c) keep ~= x;
        clients = keep;
        online = clients.length;

        foreach (t; c.topics) {
            auto p = t in subscribers;
            if (p is null) continue;
            Client[] left;
            foreach (x; *p)
                if (x !is c) left ~= x;
            if (left.length == 0) subscribers.remove(t);
            else *p = left;
        }
        c.topics = null;
        cond.notifyAll();
        mutex.unlock();

        try c.sock.shutdown(SocketShutdown.BOTH); catch (Exception) {}
        c.sock.close();
        logLine(text("client #", c.id, " disconnected: ", reason, " (", online, " online)"));
    }

    /// Останавливает сервер: закрывает все сокеты и будит потоки.
    void shutdownAll() {
        Client[] all;
        mutex.lock();
        all = clients;
        clients = null;
        string[] keys = subscribers.keys;
        foreach (t; keys) subscribers.remove(t);
        foreach (c; all) { c.removed = true; c.closed = true; }
        cond.notifyAll();
        mutex.unlock();
        foreach (c; all) {
            try c.sock.shutdown(SocketShutdown.BOTH); catch (Exception) {}
            c.sock.close();
        }
    }

    /// Каждые 5 секунд печатает статистику; по Ctrl+C будит accept().
    void monitorLoop() {
        int ticks = 0;
        while (!g_stop) {
            Thread.sleep(msecs(100));
            if (++ticks >= 50) { ticks = 0; printStats("stats"); }
        }
        try listener.shutdown(SocketShutdown.BOTH); catch (Exception) {}
        listener.close();
    }

    void printStats(string label) {
        size_t online, topics, pub, del, drop;
        mutex.lock();
        online = clients.length;
        foreach (t, subs; subscribers)
            if (subs.length > 0) ++topics;
        pub = published;
        del = delivered;
        drop = slowDropped;
        mutex.unlock();
        logLine(text(label, ": clients=", online, " topics=", topics,
                " published=", pub, " delivered=", del, " slow=", drop));
    }
}

// ---------------------------------------------------------------- утилиты

private bool sendLine(Socket sock, string line) {
    const(char)[] data = line ~ "\n";
    size_t off = 0;
    while (off < data.length) {
        size_t n;
        try n = sock.send(cast(const(void)[]) data[off .. $], SocketFlags.NONE);
        catch (Exception) return false;
        if (n == 0) return false;
        off += n;
    }
    return true;
}

private string asciiUpper(string s) {
    char[] r = new char[s.length];
    foreach (i, ch; s) r[i] = (ch >= 'a' && ch <= 'z') ? cast(char) (ch - 32) : ch;
    return cast(string) r;
}

private bool validTopic(string t) {
    if (t.length == 0 || t.length > 64) return false;
    foreach (ch; t) {
        bool ok = (ch >= 'a' && ch <= 'z') || (ch >= 'A' && ch <= 'Z')
                || (ch >= '0' && ch <= '9')
                || ch == '_' || ch == '-' || ch == '.' || ch == '/';
        if (!ok) return false;
    }
    return true;
}

/// Ровно одно слово в строке; оно возвращается в topic.
private bool oneTopic(string rest, out string topic) {
    size_t sp = 0;
    while (sp < rest.length && rest[sp] != ' ' && rest[sp] != '\t') ++sp;
    topic = rest[0 .. sp];
    return topic.length > 0 && strip(rest[sp .. $]).length == 0;
}

// ------------------------------------------------------------- разбор CLI

/// broker <port> [--queue-limit N | --queue-limit=N]
private bool parseArgs(string[] args, out ushort port, out size_t queueLimit, out string err) {
    port = 0;
    queueLimit = 100;
    err = null;
    if (args.length < 2) { err = "missing port"; return false; }
    try port = to!ushort(args[1]);
    catch (ConvException) {
        err = text("port must be a number in 1..65535, got '", args[1], "'");
        return false;
    }
    if (port == 0) { err = "port must be in 1..65535"; return false; }

    size_t i = 2;
    while (i < args.length) {
        string value;
        if (args[i] == "--queue-limit") {
            if (i + 1 >= args.length) { err = "missing value for --queue-limit"; return false; }
            value = args[i + 1];
            i += 2;
        } else if (args[i].length > 14 && args[i][0 .. 14] == "--queue-limit=") {
            value = args[i][14 .. $];
            i += 1;
        } else {
            err = text("unknown argument '", args[i], "'");
            return false;
        }
        try queueLimit = to!size_t(value);
        catch (ConvException) {
            err = text("--queue-limit must be a positive number, got '", value, "'");
            return false;
        }
        if (queueLimit < 1 || queueLimit > 1_000_000) {
            err = "--queue-limit must be in 1..1000000";
            return false;
        }
    }
    return true;
}

// ------------------------------------------------------------------- main

int main(string[] args) {
    ushort port;
    size_t queueLimit;
    string err;
    if (!parseArgs(args, port, queueLimit, err)) {
        stderr.writeln(text("error: ", err));
        stderr.writeln("usage: broker <port> [--queue-limit N]");
        return 2;
    }

    installInterruptHandler();

    Socket listener;
    try {
        listener = new Socket(AddressFamily.INET, SocketType.STREAM);
        listener.setOption(SocketOptionLevel.SOCKET, SocketOption.REUSEADDR, 1);
        listener.bind(new InternetAddress(port));
        listener.listen(64);
    } catch (Exception e) {
        stderr.writeln(text("error: cannot listen on port ", port, ": ", e.msg));
        return 1;
    }

    auto broker = new Broker(queueLimit, listener);
    logLine(text("broker listening on port ", port, ", queue limit ", queueLimit,
            " (Ctrl+C to stop)"));

    auto monitor = new Thread(&broker.monitorLoop);
    monitor.isDaemon = true;
    monitor.start();

    int failures = 0;
    for (;;) {
        Socket conn;
        try conn = listener.accept();
        catch (Exception e) {
            if (g_stop) break;
            stderr.writeln(text("error: accept failed: ", e.msg));
            if (++failures >= 10) { stderr.writeln("error: too many accept failures"); break; }
            Thread.sleep(msecs(50));
            continue;
        }
        failures = 0;
        broker.serve(conn);
    }

    broker.shutdownAll();
    broker.printStats("final");
    logLine("broker stopped");
    return 0;
}