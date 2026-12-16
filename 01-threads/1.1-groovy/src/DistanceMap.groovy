#!/usr/bin/env groovy
/* 1.1. Параллельная карта расстояний до ближайшей станции (Groovy + JDK).
   Строка сетки — единица работы для пула потоков (ExecutorService + Callable/Future);
   сравнение по квадрату расстояния, при равенстве побеждает станция с меньшим номером.
   Запуск: groovy src/DistanceMap.groovy <params.txt> <stations.txt> <map.pgm> [--csv] */
import java.nio.charset.StandardCharsets
import java.util.concurrent.Callable
import java.util.concurrent.ExecutionException
import java.util.concurrent.ExecutorService
import java.util.concurrent.Executors
import java.util.concurrent.Future
/** Итог: номер ближайшей станции и квадрат расстояния для каждой клетки. */
class Grid {
    final int width
    final int height
    final int[] stationIds
    final double[] dist2
    Grid(int width, int height, int[] stationIds, double[] dist2) {
        this.width = width
        this.height = height
        this.stationIds = stationIds
        this.dist2 = dist2
    }
}

class DistanceMapApp {
    private static final long MAX_CELLS = 40000000L
    private static final long HASH_MULT = 1099511628211L
    private static final List<String> PARAM_KEYS = ['width', 'height', 'x_min', 'x_max', 'y_min', 'y_max']
    private static final String USAGE = '''Usage: groovy src/DistanceMap.groovy <params.txt> <stations.txt> <map.pgm> [--csv]
  params.txt    width, height, x_min, x_max, y_min, y_max: one "<key> <value>" per line
  stations.txt  one station per line: "<id> <x> <y>"
  --csv         also write nearest.csv next to map.pgm
Prints timings for 1, 2, 4 and 8 threads, speedup and a checksum.'''

    static void main(String[] rawArgs) {
        String[] argv = rawArgs == null ? new String[0] : rawArgs
        for (String arg : argv) if (arg.startsWith('-') && !(arg in ['--csv'])) usage('unknown option: ' + arg)
        List<String> args = argv.findAll { !it.startsWith('-') }
        if (args.size() != 3) usage('expected 3 arguments, got ' + args.size())
        try {
            Map cfg = readParams(new File(args[0]))
            Map stations = readStations(new File(args[1]))
            File mapFile = new File(args[2])
            [1, 2, 4, 8].each { int n -> buildGrid(cfg, stations, n) } // прогрев JIT, в замеры не входит
            int[] counts = [1, 2, 4, 8] as int[]
            double[] times = new double[counts.length]
            Grid reference = null
            long expected = 0L
            for (int i = 0; i < counts.length; i++) {
                long start = System.nanoTime()
                Grid grid = buildGrid(cfg, stations, counts[i])
                times[i] = (System.nanoTime() - start) / 1000000000.0d
                long actual = checksum(grid)
                if (i == 0) expected = actual
                else if (actual != expected) throw new IllegalStateException('checksum mismatch for ' + counts[i] + ' threads')
                if (counts[i] == 4) reference = grid
            }
            writePgm(mapFile, reference)
            if (argv.contains('--csv')) writeCsv(new File(mapFile.getAbsoluteFile().getParentFile(), 'nearest.csv'), reference, cfg)
            println "stations=${((int[]) stations.ids).length} grid=${cfg.width}x${cfg.height} threads=4"
            String check = String.format(Locale.ROOT, '%08x', expected & 0xFFFFFFFFL)
            for (int i = 0; i < counts.length; i++) {
                double speedup = times[i] > 0.0d ? times[0] / times[i] : 0.0d
                println 'threads=' + counts[i] + ' time=' + String.format(Locale.ROOT, '%.2f', times[i]) + 's' +
                        ' speedup=' + String.format(Locale.ROOT, '%.2f', speedup) + ' checksum=' + check
            }
        } catch (Exception e) {
            System.err.println('error: ' + (e.message != null ? e.message : e.class.name))
            System.exit(1)
        }
    }

    /** Пул потоков: одна задача на строку, затем ожидание всех результатов. */
    static Grid buildGrid(Map cfg, Map stations, int threads) {
        int width = cfg.width
        int height = cfg.height
        int[] stationIds = new int[width * height]
        double[] dist2 = new double[width * height]
        ExecutorService pool = Executors.newFixedThreadPool(threads)
        List<Future> futures = new ArrayList<Future>(height)
        try {
            for (int row = 0; row < height; row++) {
                futures.add(pool.submit({ int r -> computeRow(r, cfg, stations, stationIds, dist2); return null }.curry(row) as Callable))
            }
            for (Future future : futures) future.get()
            return new Grid(width, height, stationIds, dist2)
        } catch (InterruptedException e) {
            Thread.currentThread().interrupt()
            throw new IllegalStateException('interrupted while computing the distance map')
        } catch (ExecutionException e) {
            throw new IllegalStateException('worker thread failed: ' + e.getCause(), e)
        } finally {
            pool.shutdownNow()
        }
    }
    /** Одна строка сетки: перебор станций с отсечением по квадрату расстояния. */
    private static void computeRow(int row, Map cfg, Map stations, int[] outIds, double[] outDist2) {
        int width = cfg.width
        double dx = (cfg.xMax - cfg.xMin) / width
        double py = cfg.yMin + (row + 0.5d) * ((cfg.yMax - cfg.yMin) / cfg.height)
        int[] ids = (int[]) stations.ids
        double[] xs = (double[]) stations.xs
        double[] ys = (double[]) stations.ys
        int base = row * width
        for (int col = 0; col < width; col++) {
            double px = cfg.xMin + (col + 0.5d) * dx
            double bestD2 = Double.POSITIVE_INFINITY
            int bestId = 0
            for (int k = 0; k < ids.length; k++) {
                double offsetX = px - xs[k]
                double d2 = offsetX * offsetX
                if (d2 > bestD2) continue // полный квадрат уже больше текущего минимума
                double offsetY = py - ys[k]
                d2 += offsetY * offsetY
                if (d2 < bestD2 || (d2 == bestD2 && ids[k] < bestId)) {
                    bestD2 = d2
                    bestId = ids[k]
                }
            }
            outIds[base + col] = bestId
            outDist2[base + col] = bestD2
        }
    }
    /** Контрольная сумма не зависит от числа потоков и порядка вычислений. */
    static long checksum(Grid grid) {
        long hash = 0L
        for (int i = 0; i < grid.dist2.length; i++) {
            hash = hash * HASH_MULT + grid.stationIds[i]
            hash = hash * HASH_MULT + Double.doubleToLongBits(grid.dist2[i])
        }
        return hash
    }
    /** PGM P5: близкие клетки светлее, далёкие темнее. */
    static void writePgm(File file, Grid grid) {
        File parent = file.getAbsoluteFile().getParentFile()
        if (parent != null && !parent.isDirectory() && !parent.mkdirs()) throw new IOException('cannot create output directory: ' + parent)
        double maxD2 = 0.0d
        for (double value : grid.dist2) if (value > maxD2) maxD2 = value
        double maxDistance = Math.sqrt(maxD2)
        byte[] rowBytes = new byte[grid.width]
        OutputStream out = new BufferedOutputStream(new FileOutputStream(file), 1 << 16)
        try {
            out.write(('P5\n' + grid.width + ' ' + grid.height + '\n255\n').getBytes(StandardCharsets.US_ASCII))
            for (int row = 0; row < grid.height; row++) {
                int base = row * grid.width
                for (int col = 0; col < grid.width; col++) {
                    int gray = maxDistance > 0.0d ? (int) Math.round(255.0d - 255.0d * Math.sqrt(grid.dist2[base + col]) / maxDistance) : 255
                    rowBytes[col] = (byte) (gray < 0 ? 0 : (gray > 255 ? 255 : gray))
                }
                out.write(rowBytes)
            }
        } finally {
            out.close()
        }
    }
    /** nearest.csv: координаты центра клетки, номер станции, расстояние. */
    static void writeCsv(File file, Grid grid, Map cfg) {
        double dx = (cfg.xMax - cfg.xMin) / grid.width
        double dy = (cfg.yMax - cfg.yMin) / grid.height
        PrintWriter writer = new PrintWriter(new BufferedWriter(new OutputStreamWriter(new FileOutputStream(file), StandardCharsets.UTF_8), 1 << 16))
        try {
            for (int row = 0; row < grid.height; row++) {
                int base = row * grid.width
                double y = cfg.yMin + (row + 0.5d) * dy
                for (int col = 0; col < grid.width; col++) {
                    double x = cfg.xMin + (col + 0.5d) * dx
                    writer.println(String.format(Locale.ROOT, '%.6f %.6f %d %.6f', x, y, grid.stationIds[base + col], Math.sqrt(grid.dist2[base + col])))
                }
            }
        } finally {
            writer.close()
        }
    }
    static Map readParams(File file) {
        if (!file.isFile()) throw new IllegalArgumentException('params file not found: ' + file)
        Map<String, String> raw = [:]
        int lineNo = 0
        for (String line : file.getText('UTF-8').readLines()) {
            lineNo++
            String text = line.trim()
            if (!text || text.startsWith('#')) continue
            String[] parts = text.split(/\s+/)
            if (parts.length != 2 || !(parts[0] in PARAM_KEYS)) throw new IllegalArgumentException("params: line ${lineNo}: bad line '${text}'")
            if (raw.containsKey(parts[0])) throw new IllegalArgumentException("params: duplicate key '${parts[0]}'")
            raw[parts[0]] = parts[1]
        }
        PARAM_KEYS.each { String key -> if (!raw.containsKey(key)) throw new IllegalArgumentException("params: missing key '${key}'") }
        int width = parseIntValue(raw['width'], 'params: width')
        int height = parseIntValue(raw['height'], 'params: height')
        if (width <= 0 || height <= 0) throw new IllegalArgumentException('params: width and height must be positive')
        if ((long) width * (long) height > MAX_CELLS) throw new IllegalArgumentException("params: grid ${width}x${height} is too large (limit ${MAX_CELLS} cells)")
        double xMin = parseFinite(raw['x_min'], 'params: x_min')
        double xMax = parseFinite(raw['x_max'], 'params: x_max')
        double yMin = parseFinite(raw['y_min'], 'params: y_min')
        double yMax = parseFinite(raw['y_max'], 'params: y_max')
        if (!(xMax > xMin) || !(yMax > yMin)) throw new IllegalArgumentException('params: x_min < x_max and y_min < y_max required')
        [width: width, height: height, xMin: xMin, xMax: xMax, yMin: yMin, yMax: yMax]
    }
    static Map readStations(File file) {
        if (!file.isFile()) throw new IllegalArgumentException('stations file not found: ' + file)
        List<Integer> ids = []
        List<Double> xs = []
        List<Double> ys = []
        Set<Integer> seen = new HashSet<Integer>()
        int lineNo = 0
        for (String line : file.getText('UTF-8').readLines()) {
            lineNo++
            String text = line.trim()
            if (!text || text.startsWith('#')) continue
            String[] parts = text.split(/\s+/)
            if (parts.length != 3) throw new IllegalArgumentException("stations: line ${lineNo}: expected '<id> <x> <y>'")
            String where = "stations: line ${lineNo}: "
            int id = parseIntValue(parts[0], where + 'id')
            if (id < 0) throw new IllegalArgumentException(where + 'id must be non-negative')
            if (!seen.add(id)) throw new IllegalArgumentException(where + 'duplicate id ' + id)
            ids.add(id)
            xs.add(parseFinite(parts[1], where + 'x'))
            ys.add(parseFinite(parts[2], where + 'y'))
        }
        if (ids.isEmpty()) throw new IllegalArgumentException("stations: file '${file}' contains no stations")
        [ids: ids as int[], xs: xs as double[], ys: ys as double[]]
    }
    static int parseIntValue(String text, String name) {
        try {
            return Integer.parseInt(text)
        } catch (NumberFormatException ignored) {
            throw new IllegalArgumentException(name + " must be an integer, got '" + text + "'")
        }
    }
    static double parseFinite(String text, String name) {
        double value
        try {
            value = Double.parseDouble(text)
        } catch (NumberFormatException ignored) {
            throw new IllegalArgumentException(name + " must be a number, got '" + text + "'")
        }
        if (Double.isNaN(value) || Double.isInfinite(value)) throw new IllegalArgumentException(name + ' must be finite, got ' + text)
        return value
    }
    static void usage(String message) {
        System.err.println('error: ' + message)
        System.err.println()
        System.err.println(USAGE)
        System.exit(2)
    }
}
// Точка входа при запуске скриптом.
DistanceMapApp.main(args as String[])
