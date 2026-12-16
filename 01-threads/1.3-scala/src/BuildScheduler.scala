/*
 * 1.3. Параллельная сборка проекта по зависимостям (Scala 2.13 / 3.x, только JDK).
 *   build <файл задач> <потоки> [--exec]
 *   строка: name: <имя>, deps: <список>, time: <мс>   (с --exec: cmd: <команда>)
 * Коды возврата: 0 — успех, 1 — цикл, 2 — ошибка входа, 3 — есть FAIL/SKIP.
 */
import java.nio.charset.StandardCharsets
import java.nio.file.{Files, Paths}
import java.util.ArrayDeque
import java.util.concurrent.{CompletableFuture, ExecutorService, Executors, ThreadFactory, TimeUnit}
import java.util.concurrent.atomic.AtomicInteger
import scala.collection.mutable
import scala.util.control.NonFatal

object BuildScheduler {
  private final val ExitOk = 0
  private final val ExitCycle = 1
  private final val ExitUsage = 2
  private final val ExitBuildFailed = 3
  private final val Pending = 0
  private final val OkState = 1
  private final val Failed = 2
  private final val Skipped = 3

  /** Задача: timeMs — длительность имитации, cmd — команда для режима --exec. */
  private final case class TaskSpec(name: String, deps: Vector[String], timeMs: Long, cmd: Option[String])
  /** Ошибка входных данных: печатается без стектрейса, код возврата 2. */
  private final class UsageError(message: String) extends Exception(message)
  /** Запятая делит поля, только если дальше идёт следующий ключ (в cmd запятые разрешены). */
  private val FieldSeparator = """,\s*(?=(?:name|deps|time|cmd)\s*:)""".r

  def main(args: Array[String]): Unit = {
    val code = try run(args) catch {
      case e: UsageError => Console.err.println("error: " + e.getMessage); ExitUsage
      case e: java.io.IOException => Console.err.println("error: " + e.getMessage); ExitUsage
      case e: java.nio.file.InvalidPathException => Console.err.println("error: bad path: " + e.getInput); ExitUsage
      case _: InterruptedException => Console.err.println("error: interrupted"); ExitBuildFailed
    }
    System.out.flush(); System.err.flush()
    System.exit(code)
  }
  private def usage(): Unit =
    Console.err.println("usage: build <tasks-file> <threads> [--exec]\n" +
      "  <tasks-file>  tasks: name:, deps:, time: (or cmd: with --exec)\n" +
      "  <threads>     worker threads, 1..1024\n" +
      "  --exec        run task commands via ProcessBuilder instead of sleeping")

  private def run(args: Array[String]): Int = {
    if (args.isEmpty || args.head != "build") { usage(); return ExitUsage }
    if (args.length < 3 || args.length > 4) { usage(); return ExitUsage }
    val exec = args.length == 4
    if (exec && args(3) != "--exec") {
      Console.err.println("error: unknown option '" + args(3) + "'"); usage(); return ExitUsage
    }
    val threads = try args(2).toInt catch {
      case _: NumberFormatException =>
        throw new UsageError("threads must be a positive integer, got '" + args(2) + "'")
    }
    if (threads < 1 || threads > 1024) throw new UsageError("threads must be in 1..1024, got " + threads)
    val path = Paths.get(args(1))
    if (!Files.isRegularFile(path)) throw new UsageError("task file not found: " + args(1))
    val tasks = parseTasks(new String(Files.readAllBytes(path), StandardCharsets.UTF_8), exec)
    validateDeps(tasks)
    val index = tasks.zipWithIndex.map { case (t, i) => t.name -> i }.toMap
    analyzeGraph(tasks, index) match {
      case Left(cycle) => println("cycle: " + cycle.mkString(" -> ")); ExitCycle
      case Right(order) => new Build(tasks, index, order, threads, exec).run()
    }
  }

  private def parseTasks(source: String, exec: Boolean): Vector[TaskSpec] = {
    val text = if (source.startsWith("\uFEFF")) source.substring(1) else source
    val seen = mutable.HashSet.empty[String]
    val tasks = text.split("\n", -1).zipWithIndex.iterator
      .filter { case (raw, _) => raw.trim.nonEmpty && !raw.trim.startsWith("#") }
      .map { case (raw, i) => parseLine(raw.trim, i + 1, exec, seen) }.toVector
    if (tasks.isEmpty) throw new UsageError("task file contains no tasks")
    tasks
  }
  private def parseLine(raw: String, line: Int, exec: Boolean, seen: mutable.HashSet[String]): TaskSpec = {
    var name: Option[String] = None
    var deps = Vector.empty[String]
    var timeMs = 0L
    var hasTime = false
    var cmd: Option[String] = None
    FieldSeparator.split(raw).foreach { piece =>
      val part = piece.trim
      if (part.nonEmpty) {
        val colon = part.indexOf(':')
        if (colon <= 0) fail(line, "expected 'key: value', got '" + part + "'")
        val key = part.substring(0, colon).trim.toLowerCase
        val value = part.substring(colon + 1).trim
        key match {
          case "name" => if (value.isEmpty) fail(line, "empty task name") else name = Some(value)
          case "deps" => deps = value.split(",").toVector.map(_.trim).filter(_.nonEmpty).distinct
          case "time" => timeMs = parseMillis(value, line); hasTime = true
          case "cmd" => if (value.isEmpty) fail(line, "empty command") else cmd = Some(value)
          case other => fail(line, "unknown field '" + other + "'")
        }
      }
    }
    val taskName = name.getOrElse(fail(line, "missing 'name' field"))
    if (seen.contains(taskName)) fail(line, "duplicate task name '" + taskName + "'")
    seen += taskName
    if (exec && cmd.isEmpty) fail(line, "task '" + taskName + "' has no 'cmd' (required with --exec)")
    if (!exec && !hasTime) fail(line, "task '" + taskName + "' has no 'time'")
    TaskSpec(taskName, deps, timeMs, cmd)
  }
  private def parseMillis(value: String, line: Int): Long =
    try {
      val ms = value.toLong
      if (ms < 0) fail(line, "'time' must be a non-negative ms value, got '" + value + "'")
      ms
    } catch {
      case _: NumberFormatException => fail(line, "'time' must be a non-negative ms value, got '" + value + "'")
    }
  private def fail(line: Int, message: String): Nothing =
    throw new UsageError("line " + line + ": " + message)
  private def validateDeps(tasks: Vector[TaskSpec]): Unit = {
    val known = tasks.map(_.name).toSet
    tasks.foreach(t => t.deps.foreach(d =>
      if (!known.contains(d)) throw new UsageError("task '" + t.name + "' depends on unknown task '" + d + "'")))
  }

  /** Итеративный DFS (без рекурсии): Left — найденный цикл, Right — порядок, где зависимости раньше. */
  private def analyzeGraph(tasks: Vector[TaskSpec], index: Map[String, Int]): Either[Vector[String], Vector[Int]] = {
    val n = tasks.size
    val color = Array.fill(n)(0) // 0 — не посещена, 1 — в стеке, 2 — обработана
    val nextDep = Array.fill(n)(0)
    val stack = new ArrayDeque[Int]()
    val order = mutable.ArrayBuffer.empty[Int]
    var root = 0
    while (root < n) {
      if (color(root) == 0) {
        color(root) = 1
        stack.push(root)
        while (!stack.isEmpty) {
          val v = stack.peek()
          val deps = tasks(v).deps
          if (nextDep(v) < deps.size) {
            val w = index(deps(nextDep(v)))
            nextDep(v) += 1
            if (color(w) == 0) { color(w) = 1; stack.push(w) }
            else if (color(w) == 1) {
              val path = mutable.ArrayBuffer.empty[String]
              val it = stack.iterator()
              var hit = false
              while (it.hasNext && !hit) { val x = it.next(); path += tasks(x).name; hit = x == w }
              return Left((path.reverse :+ tasks(w).name).toVector)
            }
          } else { color(v) = 2; order += v; stack.pop() }
        }
      }
      root += 1
    }
    Right(order.toVector)
  }
  private def isWindows: Boolean = System.getProperty("os.name", "").toLowerCase.contains("win")

  private final class Build(tasks: Vector[TaskSpec], index: Map[String, Int], order: Vector[Int],
                            threads: Int, exec: Boolean) {
    private val n = tasks.size
    private val status = Array.fill(n)(Pending)
    private val durationMs = Array.fill(n)(0L)
    private val futures = new Array[CompletableFuture[Void]](n)
    private val lock = new Object
    private val journal = mutable.ArrayBuffer.empty[String]
    private val startNanos = System.nanoTime()
    private val pool: ExecutorService = Executors.newFixedThreadPool(threads, new ThreadFactory {
      private val counter = new AtomicInteger(0)
      def newThread(r: Runnable): Thread = new Thread(r, "worker-" + counter.incrementAndGet())
    })
    private def elapsed(): Long = (System.nanoTime() - startNanos) / 1000000L

    /** Вызывается только под lock, поэтому строки журнала идут по возрастанию времени. */
    private def log(line: String): Unit = journal += "[%3dms] %s".format(elapsed(), line)
    private def workerNo(): Int = {
      val digits = Thread.currentThread().getName.stripPrefix("worker-")
      try digits.toInt catch { case _: NumberFormatException => 0 }
    }

    def run(): Int = {
      order.foreach(submit)
      futures.foreach(_.join())
      pool.shutdown()
      pool.awaitTermination(5L, TimeUnit.SECONDS)

      val totalMs = elapsed()
      val sequentialMs = if (exec) durationMs.sum else tasks.map(_.timeMs).sum
      val speedup = if (totalMs > 0) sequentialMs.toDouble / totalMs else 0.0
      println("threads=%d total_time=%dms sequential=%dms speedup=%.2f".format(threads, totalMs, sequentialMs, speedup))
      journal.foreach(line => println(line))
      val failed = namesWith(Failed)
      val skipped = namesWith(Skipped)
      if (failed.nonEmpty) println("failed: " + failed.mkString(", "))
      if (skipped.nonEmpty) println("skipped: " + skipped.mkString(", "))
      if (failed.nonEmpty || skipped.nonEmpty) ExitBuildFailed else ExitOk
    }
    /** Ставит задачу в пул: она стартует сразу, как только завершатся все её зависимости. */
    private def submit(i: Int): Unit = {
      val deps = tasks(i).deps.map(d => futures(index(d)))
      val gate =
        if (deps.isEmpty) CompletableFuture.completedFuture[Void](null)
        else CompletableFuture.allOf(deps: _*)
      futures(i) = gate.thenRunAsync(new Runnable { def run(): Unit = runTask(i) }, pool)
    }

    private def runTask(i: Int): Unit = {
      tasks(i).deps.find(d => status(index(d)) != OkState) match {
        case Some(depName) =>
          lock.synchronized {
            status(i) = Skipped
            log("skip  %-14sSKIP (dependency %s failed)".format(tasks(i).name, depName))
          }
        case None =>
          lock.synchronized { log("start %-14s(worker %d)".format(tasks(i).name, workerNo())) }
          val began = System.nanoTime()
          val ok = try perform(i) catch {
            case _: InterruptedException => false
            case NonFatal(e) =>
              Console.err.println("error: task '" + tasks(i).name + "': " + e.getMessage)
              false
          }
          val spent = (System.nanoTime() - began) / 1000000L
          lock.synchronized {
            durationMs(i) = spent
            status(i) = if (ok) OkState else Failed
            log("done  %-14s%s".format(tasks(i).name, if (ok) "OK" else "FAIL"))
          }
      }
    }

    private def perform(i: Int): Boolean = {
      val task = tasks(i)
      if (!exec) {
        if (task.timeMs > 0) Thread.sleep(task.timeMs)
        true
      } else {
        val command = task.cmd.getOrElse("")
        val pb =
          if (isWindows) new ProcessBuilder("cmd", "/c", command)
          else new ProcessBuilder("/bin/sh", "-c", command)
        pb.inheritIO()
        pb.start().waitFor() == 0
      }
    }
    private def namesWith(s: Int): Vector[String] =
      tasks.indices.filter(i => status(i) == s).map(i => tasks(i).name).toVector
  }
}
