/// Демонстрационный клиент к брокеру из broker.d.
///
/// Проигрывает сценарий из постановки на двух соединениях (A — подписчик,
/// B — издатель), печатает обе стороны диалога и завершается.
///
/// Запуск: demo <port>
module demo;

import std.conv : ConvException, text, to;
import std.socket;
import std.stdio : stderr, writeln;

version (Windows)
    pragma(lib, "ws2_32.lib");

/// Одно TCP-соединение с построчным вводом-выводом.
final class Conn
{
    private Socket sock;
    private string name;

    this(string name, ushort port)
    {
        this.name = name;
        sock = new Socket(AddressFamily.INET, SocketType.STREAM);
        sock.connect(new InternetAddress("127.0.0.1", port));
    }

    /// Отправляет команду и печатает ответ сервера.
    string ask(string cmd)
    {
        writeln(text(name, "> ", cmd));
        sendLine(cmd);
        return next();
    }

    /// Читает и печатает очередную строку сервера (ответ или MSG).
    string next()
    {
        auto line = recvLine();
        writeln(text(name, "< ", (line is null ? "<eof>" : line)));
        return line;
    }

    void close()
    {
        try
        {
            sock.shutdown(SocketShutdown.BOTH);
        }
        catch (Exception)
        {
        }
        sock.close();
    }

    private void sendLine(string line)
    {
        const(char)[] data = line ~ "\n";
        size_t off;
        while (off < data.length)
        {
            size_t n;
            try
                n = sock.send(cast(const(void)[]) data[off .. $], SocketFlags.NONE);
            catch (Exception)
                return;
            if (n == 0)
                return;
            off += n;
        }
    }

    private string recvLine()
    {
        char[1024] buf;
        size_t len;
        for (;;)
        {
            ubyte[1] ch;
            ptrdiff_t n;
            try
                n = sock.receive(cast(void[]) ch[], SocketFlags.NONE);
            catch (Exception)
                return null;
            if (n <= 0)
                return len ? buf[0 .. len].idup : null;
            if (ch[0] == '\n')
            {
                if (len > 0 && buf[len - 1] == '\r')
                    --len;
                return buf[0 .. len].idup;
            }
            if (len < buf.length)
                buf[len++] = cast(char) ch[0];
        }
    }
}

int main(string[] args)
{
    if (args.length != 2)
    {
        stderr.writeln("usage: demo <port>");
        return 2;
    }

    ushort port;
    try
        port = to!ushort(args[1]);
    catch (ConvException)
    {
        stderr.writeln("error: port must be a number in 1..65535");
        return 2;
    }
    if (port == 0)
    {
        stderr.writeln("error: port must be in 1..65535");
        return 2;
    }

    Conn a, b;
    try
    {
        a = new Conn("A", port);
        b = new Conn("B", port);
    }
    catch (Exception e)
    {
        stderr.writeln(text("error: cannot connect to 127.0.0.1:", port, ": ", e.msg));
        return 1;
    }

    // Сценарий из постановки: A подписывается, B публикует, A получает MSG.
    a.ask("SUB news");
    b.ask("PUB news hello");
    a.next();

    // Отписка и LIST.
    a.ask("SUB sports");
    b.ask("LIST");
    a.ask("UNSUB sports");
    b.ask("PUB sports hi");

    // Корректное завершение: BYE и закрытие соединений.
    b.ask("QUIT");
    a.ask("QUIT");

    a.close();
    b.close();
    return 0;
}