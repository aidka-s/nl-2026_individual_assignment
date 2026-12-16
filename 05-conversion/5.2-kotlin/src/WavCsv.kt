/*
 * 5.2. WAV (PCM) -> CSV и обратная сборка WAV.
 * RIFF разбирается вручную: сигнатура, чанки, размеры, выравнивание по 2 байта.
 * to-csv перечитывает записанный CSV, собирает WAV заново и сравнивает его с исходником побайтово.
 */
import java.io.File
import java.io.IOException
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.nio.charset.StandardCharsets
import java.util.Locale
import kotlin.system.exitProcess
private const val USAGE_ERR = 1
private const val DATA_ERR = 2
private const val DIFF_ERR = 3

private class Wav(val rate: Int, val channels: Int, val bits: Int, val samples: IntArray) {
    val frames: Int get() = samples.size / channels
}
private class Csv(val channels: Int, val samples: IntArray) {
    val frames: Int get() = samples.size / channels
}

fun main(args: Array<String>) {
    when (args.firstOrNull()) {
        "to-csv" -> toCsv(args.drop(1))
        "to-wav" -> toWav(args.drop(1))
        "-h", "--help", "help" -> usage()
        null -> { usage(); exitProcess(USAGE_ERR) }
        else -> fail(USAGE_ERR, "неизвестная команда '${args[0]}' (см. --help)")
    }
}
private fun usage() {
    println("wavcsv — конвертация WAV с несжатым PCM в CSV и обратно\n")
    println("  wavcsv to-csv <input.wav> <output.csv>")
    println("  wavcsv to-wav <input.csv> <output.wav> [--rate 44100] [--channels 2] [--bits 16] [--source ref.wav]\n")
    println("PCM: 8 или 16 бит, 1 или 2 канала. --rate по умолчанию 44100, каналы — из CSV, --bits 8|16 (16).")
    println("--source включает побайтовую сверку с эталоном. Коды возврата: 0 — успех, 1 — аргументы, " +
        "2 — файл/формат, 3 — расхождение round-trip.")
}
private fun fail(code: Int, message: String): Nothing {
    System.out.flush()
    System.err.println("error: $message")
    exitProcess(code)
}

private fun toCsv(args: List<String>) {
    if (args.size != 2) fail(USAGE_ERR, "to-csv принимает ровно два аргумента: <input.wav> <output.csv>")
    val input = File(args[0])
    val output = File(args[1])
    val original = readBytes(input)
    val wav = parseWav(original)
    writeCsv(wav, output)
    val duration = String.format(Locale.ROOT, "%.2f", wav.frames.toDouble() / wav.rate)
    println("${input.name}: rate=${wav.rate} channels=${wav.channels} bits=${wav.bits} duration=${duration}s samples=${wav.frames}")
    // Обратный проход идёт через записанный CSV-файл, а не через массив в памяти.
    val table = readCsv(output, wav.channels, wav.bits)
    println("csv: ${table.frames + 1} строк (с заголовком)")
    reportCompare(original, buildWav(table.samples, wav.channels, wav.rate, wav.bits))
}

private fun toWav(args: List<String>) {
    val opts = HashMap<String, String>()
    val pos = ArrayList<String>()
    var i = 0
    while (i < args.size) {
        val a = args[i]
        if (a.startsWith("--")) {
            opts[a] = args.getOrNull(i + 1) ?: fail(USAGE_ERR, "параметр $a требует значения")
            i += 2
        } else {
            pos.add(a)
            i += 1
        }
    }
    opts.keys.firstOrNull { it !in setOf("--rate", "--channels", "--bits", "--source") }
        ?.let { fail(USAGE_ERR, "неизвестный параметр '$it'") }
    val rate = opts["--rate"]?.let { intArg("--rate", it) } ?: 44100
    val bits = opts["--bits"]?.let { intArg("--bits", it) } ?: 16
    val channels = opts["--channels"]?.let { intArg("--channels", it) } ?: 0
    val source = opts["--source"]
    if (pos.size != 2) fail(USAGE_ERR, "to-wav: <input.csv> <output.wav> [--rate N] [--channels N] [--bits N]")
    if (rate !in 1..1_000_000) fail(USAGE_ERR, "--rate вне диапазона 1..1000000: $rate")
    if (bits != 8 && bits != 16) fail(USAGE_ERR, "--bits должен быть 8 или 16: $bits")
    if (channels != 0 && channels != 1 && channels != 2) fail(USAGE_ERR, "--channels должен быть 1 или 2: $channels")
    val table = readCsv(File(pos[0]), channels, bits)
    val bytes = buildWav(table.samples, table.channels, rate, bits)
    val output = File(pos[1])
    try {
        output.writeBytes(bytes)
    } catch (e: IOException) {
        fail(DATA_ERR, "не удалось записать '${output.path}': ${e.message}")
    }
    println("csv: ${table.frames + 1} строк (с заголовком)")
    println("wav: ${output.name} rate=$rate channels=${table.channels} bits=$bits " +
        "samples=${table.frames} bytes=${bytes.size}")
    if (source != null) reportCompare(readBytes(File(source)), bytes)
}

private fun parseWav(b: ByteArray): Wav {
    if (b.size < 12) fail(DATA_ERR, "файл короче 12 байт: нет RIFF-заголовка")
    if (fourcc(b, 0) != "RIFF") fail(DATA_ERR, "не RIFF-файл: сигнатура '${fourcc(b, 0)}'")
    if (fourcc(b, 8) != "WAVE") fail(DATA_ERR, "не WAVE-файл: тип '${fourcc(b, 8)}'")
    val bb = ByteBuffer.wrap(b).order(ByteOrder.LITTLE_ENDIAN)
    fun i16(o: Int) = bb.getShort(o).toInt() and 0xFFFF
    fun i32(o: Int) = bb.getInt(o).toLong() and 0xFFFFFFFFL

    var fmtAt = -1
    var dataAt = -1
    var dataSize = 0L
    var pos = 12L
    while (pos + 8 <= b.size) {
        val at = pos.toInt()
        val id = fourcc(b, at)
        val size = i32(at + 4)
        val body = pos + 8
        if (body + size > b.size) fail(DATA_ERR, "чанк '$id' выходит за границы файла")
        if (id == "fmt ") {
            if (size < 16) fail(DATA_ERR, "чанк 'fmt ' короче 16 байт: $size")
            fmtAt = body.toInt()
        }
        if (id == "data") { dataAt = body.toInt(); dataSize = size }
        pos = body + size + (size % 2L)   // чанки дополнены до чётного размера
    }
    if (fmtAt < 0) fail(DATA_ERR, "в файле нет чанка 'fmt '")

    val format = i16(fmtAt)
    val channels = i16(fmtAt + 2)
    val rate = i32(fmtAt + 4)
    val byteRate = i32(fmtAt + 8)
    val blockAlign = i16(fmtAt + 12)
    val bits = i16(fmtAt + 14)
    if (format != 1) fail(DATA_ERR, "нужен несжатый PCM (audioFormat=1), а в файле $format")
    if (channels != 1 && channels != 2) fail(DATA_ERR, "поддерживается 1 или 2 канала, а в файле $channels")
    if (bits != 8 && bits != 16) fail(DATA_ERR, "поддерживается 8 или 16 бит, а в файле $bits")
    if (rate <= 0 || rate > 1_000_000) fail(DATA_ERR, "недопустимая частота дискретизации: $rate")
    val frameBytes = channels * bits / 8
    if (blockAlign != frameBytes) {
        fail(DATA_ERR, "blockAlign=$blockAlign не согласован с $channels каналами и $bits битами (ожидается $frameBytes)")
    }
    if (byteRate != rate * frameBytes) fail(DATA_ERR, "byteRate=$byteRate не согласован (ожидается ${rate * frameBytes})")
    if (dataAt < 0) fail(DATA_ERR, "в файле нет чанка 'data'")
    if (dataSize % frameBytes != 0L) fail(DATA_ERR, "размер data ($dataSize байт) не кратен кадру ($frameBytes байт)")

    val frames = (dataSize / frameBytes).toInt()
    val samples = IntArray(frames * channels)
    var p = dataAt
    for (k in samples.indices) {
        samples[k] = if (bits == 8) b[p].toInt() and 0xFF else (b[p].toInt() and 0xFF) or (b[p + 1].toInt() shl 8)
        p += bits / 8
    }
    return Wav(rate.toInt(), channels, bits, samples)
}

private fun writeCsv(wav: Wav, out: File) {
    try {
        out.bufferedWriter().use { w ->
            w.write(if (wav.channels == 1) "index,time,ch0\n" else "index,time,ch0,ch1\n")
            for (i in 0 until wav.frames) {
                val time = String.format(Locale.ROOT, "%.6f", i.toDouble() / wav.rate)
                val tail = (0 until wav.channels).joinToString(",") { wav.samples[i * wav.channels + it].toString() }
                w.write("$i,$time,$tail\n")
            }
        }
    } catch (e: IOException) {
        fail(DATA_ERR, "не удалось записать '${out.path}': ${e.message}")
    }
}

private fun readCsv(file: File, channelsOpt: Int, bits: Int): Csv {
    val lines = try {
        file.readLines()
    } catch (e: IOException) {
        fail(DATA_ERR, "не удалось прочитать '${file.path}': ${e.message}")
    }
    val rows = lines.filter { it.isNotBlank() }
    if (rows.isEmpty()) fail(DATA_ERR, "CSV пуст: нет строки заголовка")
    if (rows.size == 1) fail(DATA_ERR, "CSV не содержит отсчётов")
    val header = rows[0].trim().split(',').map { it.trim() }
    if (header.size !in 3..4 || header[0] != "index" || header[1] != "time" || header[2] != "ch0") {
        fail(DATA_ERR, "неверный заголовок: '${rows[0]}' (ожидается index,time,ch0[,ch1])")
    }
    if (header.size == 4 && header[3] != "ch1") fail(DATA_ERR, "четвёртая колонка должна называться ch1: '${header[3]}'")
    val channels = header.size - 2
    if (channelsOpt != 0 && channelsOpt != channels) {
        fail(DATA_ERR, "--channels $channelsOpt не совпадает с числом каналов в CSV ($channels)")
    }
    val (lo, hi) = if (bits == 8) 0 to 255 else -32768 to 32767
    val samples = ArrayList<Int>(rows.size * channels)
    for ((i, row) in rows.withIndex().drop(1)) {
        val f = row.trim().split(',')
        if (f.size != header.size) fail(DATA_ERR, "строка ${i + 1}: ${f.size} колонок вместо ${header.size}")
        val index = f[0].trim().toIntOrNull() ?: fail(DATA_ERR, "строка ${i + 1}: индекс '${f[0]}' — не число")
        if (index != i - 1) fail(DATA_ERR, "строка ${i + 1}: ожидался индекс ${i - 1}, получен $index")
        if (f[1].trim().toDoubleOrNull() == null) fail(DATA_ERR, "строка ${i + 1}: время '${f[1]}' — не число")
        for (c in 0 until channels) {
            val raw = f[c + 2].trim()
            val value = raw.toIntOrNull() ?: fail(DATA_ERR, "строка ${i + 1}: отсчёт '$raw' — не число")
            if (value < lo || value > hi) {
                fail(DATA_ERR, "строка ${i + 1}: отсчёт $value вне диапазона $lo..$hi для $bits бит")
            }
            samples.add(value)
        }
    }
    return Csv(channels, samples.toIntArray())
}

private fun buildWav(samples: IntArray, channels: Int, rate: Int, bits: Int): ByteArray {
    val frameBytes = channels * bits / 8
    val dataSize = samples.size * (bits / 8)
    val pad = dataSize % 2
    val buf = ByteBuffer.wrap(ByteArray(44 + dataSize + pad)).order(ByteOrder.LITTLE_ENDIAN)
    buf.put("RIFF".toByteArray()).putInt(36 + dataSize + pad).put("WAVE".toByteArray())
    buf.put("fmt ".toByteArray()).putInt(16).putShort(1.toShort()).putShort(channels.toShort())
    buf.putInt(rate).putInt(rate * frameBytes).putShort(frameBytes.toShort()).putShort(bits.toShort())
    buf.put("data".toByteArray()).putInt(dataSize)
    for (s in samples) {
        if (bits == 8) buf.put(s.toByte()) else buf.putShort(s.toShort())
    }
    if (pad == 1) buf.put(0.toByte())
    return buf.array()
}

private fun reportCompare(original: ByteArray, rebuilt: ByteArray) {
    val common = minOf(original.size, rebuilt.size)
    var i = 0
    while (i < common && original[i] == rebuilt[i]) i++
    if (i == common && original.size == rebuilt.size) {
        println("round-trip: OK (байты совпадают)")
        return
    }
    val where = if (i < common) {
        "первое расхождение в байте $i: 0x${hex(original[i])} != 0x${hex(rebuilt[i])}"
    } else {
        "первое расхождение в байте $common: длины разные (${original.size} и ${rebuilt.size} байт)"
    }
    println("round-trip: FAIL ($where)")
    System.out.flush()
    exitProcess(DIFF_ERR)
}
private fun intArg(name: String, raw: String): Int =
    raw.toIntOrNull() ?: fail(USAGE_ERR, "параметр $name: ожидается целое число, получено '$raw'")
private fun readBytes(file: File): ByteArray = try {
    file.readBytes()
} catch (e: IOException) {
    fail(DATA_ERR, "не удалось прочитать '${file.path}': ${e.message}")
}
private fun fourcc(b: ByteArray, offset: Int) = String(b, offset, 4, StandardCharsets.US_ASCII)
private fun hex(b: Byte) = String.format(Locale.ROOT, "%02X", b.toInt() and 0xFF)
