# 1.3. Параллельная сборка проекта по зависимостям

**Раздел:** 1. Многопоточность · **Язык:** Scala · **Рекурсия:** нет

## Постановка

Дан список задач сборки с зависимостями (ориентированный ациклический граф). Нужно выполнить их в пуле потоков так, чтобы задача стартовала сразу, как только готовы все её зависимости, а независимые задачи шли параллельно. Перед запуском граф проверяется на циклы; при наличии цикла сборка не начинается и печатается сам цикл.

По умолчанию задача — имитация работы (`sleep` на заданное время). С флагом `--exec` команда задачи действительно запускается через `ProcessBuilder`, а её код возврата считается результатом.

## Входные данные

```
build <файл задач> <потоки> [--exec]
```

`tasks.txt`:

```
name: compile-core, deps: , time: 200
name: compile-ui, deps: compile-core, time: 300
name: test, deps: compile-core, time: 150
name: package, deps: compile-ui, test, time: 100
```

Для `--exec` вместо `time` указывается `cmd: <команда>`.

## Выходные данные

- журнал: время старта и финиша каждой задачи, номер потока, статус (`OK`/`FAIL`);
- общее время сборки, время последовательного выполнения и ускорение;
- при ошибке — список задач, не запущенных из-за упавшей зависимости;
- при цикле — `cycle: a -> b -> c -> a` и код возврата 1.

## Пример

```
threads=2 total_time=500ms sequential=750ms speedup=1.50
[  0ms] start compile-core  (worker 1)
[200ms] done  compile-core  OK
[200ms] start compile-ui    (worker 1)
[200ms] start test          (worker 2)
...
```

## Требования

- только стандартная библиотека Scala и JDK: `ExecutorService`, `CountDownLatch`/`CompletableFuture`, `synchronized`; без sbt, gradle, Akka и сторонних библиотек;
- задача запускается ровно один раз; при падении зависимости зависимые задачи помечаются пропущенными, а не зависают;
- число одновременно работающих задач не превышает заданного числа потоков;
- цикл обнаруживается до запуска (топологическая проверка), а не по таймауту;
- после завершения пул корректно останавливается, программа не висит.

## Что демонстрирует

Планирование по графу зависимостей, пул потоков, синхронизацию готовности, обработку отказов и отсутствие взаимных блокировок.

## Сборка и запуск

Требования:

- JDK 11 или новее (`java`, `javac` в `PATH`);
- Scala 2.13 или 3.x — достаточно штатных `scalac` и `scala`; sbt, gradle и сторонние библиотеки не нужны;
- единственный исходник — `src/BuildScheduler.scala` (рядом лежат только текстовые примеры `tasks*.txt`).

Классы компиляции пишутся во временный каталог **вне** репозитория, чтобы не засорять его артефактами. Команды выполняются из каталога `01-threads/1.3-scala`.

Windows (PowerShell):

```powershell
$out = Join-Path $env:TEMP "scala-build-1.3"
New-Item -ItemType Directory -Force -Path $out | Out-Null
scalac -d "$out" src\BuildScheduler.scala

# запуск (первый аргумент — всегда слово build)
scala -cp "$out" BuildScheduler build src\tasks.txt 2
scala -cp "$out" BuildScheduler build src\tasks_exec.txt 2 --exec
scala -cp "$out" BuildScheduler build src\tasks_cycle.txt 2
```

Linux/macOS:

```bash
out=/tmp/scala-build-1.3
mkdir -p "$out"
scalac -d "$out" src/BuildScheduler.scala

scala -cp "$out" BuildScheduler build src/tasks.txt 2
scala -cp "$out" BuildScheduler build src/tasks_exec.txt 2 --exec
scala -cp "$out" BuildScheduler build src/tasks_cycle.txt 2
```

Интерфейс: `build <файл задач> <потоки> [--exec]`, где `потоки` — целое от 1 до 1024.
В режиме `--exec` команда задачи выполняется через `cmd /c` (Windows) или `/bin/sh -c` (Linux/macOS), успех — код возврата 0; каждая задача обязана иметь поле `cmd:`.

Коды возврата: `0` — все задачи успешны; `1` — найден цикл (сборка не начиналась); `2` — ошибка аргументов, файла или формата задачи; `3` — сборка прошла, но есть упавшие (`FAIL`) или пропущенные (`SKIP`) задачи.

## Пример запуска

**Статус проверки:** в среде, где готовилась задача, установлен только JDK, а Scala/scalac отсутствуют (`Get-Command scala` не находит команду), установка же запрещена условиями задания. Поэтому компиляция и запуск не выполнялись, вывод ниже — ожидаемый (рассчитан по коду), а не снятый с прогона.

Исходные данные — `src/tasks.txt` (совпадает с постановкой):

```text
name: compile-core, deps: , time: 200
name: compile-ui, deps: compile-core, time: 300
name: test, deps: compile-core, time: 150
name: package, deps: compile-ui, test, time: 100
```

Команда (из того же сеанса PowerShell, где задан `$out`; в bash — `scala -cp "$out" ...`):

```powershell
scala -cp "$out" BuildScheduler build src\tasks.txt 2
```

Ожидаемый вывод:

```text
threads=2 total_time=601ms sequential=750ms speedup=1.25
[  0ms] start compile-core  (worker 1)
[200ms] done  compile-core  OK
[200ms] start compile-ui    (worker 1)
[200ms] start test          (worker 2)
[350ms] done  test          OK
[500ms] done  compile-ui    OK
[500ms] start package       (worker 2)
[601ms] done  package       OK
```

`sequential = 200+300+150+100 = 750ms` — время при одном потоке; при двух потоках `test` идёт параллельно с `compile-ui`, `package` стартует после `compile-ui`, поэтому `total_time` около 600ms, а `speedup = 750/601 ≈ 1.25`. Точные миллисекунды (600–620ms) и то, какой именно поток возьмёт задачу, могут отличаться от строки к строке — это нормально для параллельного запуска. В иллюстративном примере постановки указано `total_time=500ms`, но для приведённого графа критический путь равен `200+300+100 = 600ms`.

Цикл (код возврата 1, задачи не запускаются):

```powershell
scala -cp "$out" BuildScheduler build src\tasks_cycle.txt 2
```

```text
cycle: a -> c -> b -> a
```

Режим `--exec` (код возврата 3, потому что `fail-demo` завершилась с кодом 1, а `after-fail` пропущена). Вывод самих команд идёт в общий stdout раньше журнала, так как журнал печатается после окончания сборки; значения времени здесь примерные и зависят от машины:

```powershell
scala -cp "$out" BuildScheduler build src\tasks_exec.txt 2 --exec
```

```text
task-a
task-b
threads=2 total_time=122ms sequential=176ms speedup=1.44
[  0ms] start echo-a        (worker 1)
[  0ms] start echo-b        (worker 2)
[ 58ms] done  echo-a        OK
[ 58ms] start fail-demo     (worker 1)
[ 61ms] done  echo-b        OK
[115ms] done  fail-demo     FAIL
[115ms] skip  after-fail    SKIP (dependency fail-demo failed)
failed: fail-demo
skipped: after-fail
```
