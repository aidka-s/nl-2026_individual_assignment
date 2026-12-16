# 3.3. Препроцессор конфигурационных файлов

**Раздел:** 3. Ввод и вывод в консоль и файл · **Язык:** OCaml · **Рекурсия:** да (вложенные include)

## Постановка

Нужно прочитать главный конфигурационный файл, развернуть в нём директивы `include "путь"` (с вложенностью), подставить значения переменных окружения вида `${VAR}` и вывести итоговый конфигурационный файл. Строки, начинающиеся с `#`, считаются комментариями и удаляются. Ошибки сопровождаются именем файла и номером строки.

## Входные данные

`maketest.conf`:

```
# основной конфиг
port = 8080
host = ${HOST}
include "logging.conf"
include "paths.conf"
```

Файлы `logging.conf` и `paths.conf` лежат в том же каталоге и тоже могут содержать `include` и `${VAR}`.

## Выходные данные

- итоговый конфигурационный файл в stdout (или в файл, если передан `-o`);
- в stderr — предупреждения: необъявленные переменные окружения, пустые значения;
- при ошибке — сообщение `файл:строка: текст ошибки` и код возврата 1.

## Пример

```
$ HOST=example.org ./preprocess maketest.conf
port = 8080
host = example.org
log_level = info
log_path = /var/log/app.log
```

Ошибки:

```
maketest.conf:3: неизвестная переменная окружения HOST
paths.conf:2: циклический include: maketest.conf
```

## Требования

- только стандартная библиотека OCaml: `Stdlib`, `String`, `List`, `Sys`; без `Str`, `Re` и сторонних пакетов — разбор строки пишется вручную;
- include обрабатывается рекурсивно, глубина ограничена (например, 20), циклы обнаруживаются по стеку путей;
- подстановка `${VAR}` — один проход, без рекурсивной подстановки значений;
- результат детерминирован, порядок строк сохраняется;
- обработка ошибок — через тип `result`, а не исключения (исключения допустимы только на границе `main`).

## Что демонстрирует

Чтение и запись файлов, рекурсивную обработку вложенности, ручной разбор строк, аккуратную обработку ошибок с контекстом.

## Сборка и запуск

Требования: OCaml **4.05 или новее** — используются только модули стандартной библиотеки (`String`, `List`, `Buffer`, `Sys`, `Filename`, `Printf`), в частности `Sys.getenv_opt` и `String.index_from_opt`, появившиеся в 4.05. Сторонние пакеты, `opam`, `dune` и `Str` не нужны: достаточно `ocamlc` из стандартной поставки. Исходник — один файл `src/preprocess.ml`.

Сборка (Windows PowerShell, из каталога `3.3-ocaml`); чтобы не засорять репозиторий, бинарник кладётся во временный каталог:

```powershell
ocamlc -o "$env:TEMP\preprocess.exe" src\preprocess.ml
```

Для POSIX-оболочки:

```sh
ocamlc -o /tmp/preprocess src/preprocess.ml
```

Запуск:

```powershell
& "$env:TEMP\preprocess.exe" --help
& "$env:TEMP\preprocess.exe" maketest.conf
& "$env:TEMP\preprocess.exe" -o "$env:TEMP\result.conf" maketest.conf
```

Коды возврата: `0` — успех; `1` — ошибка обработки конфигурации (нет файла, битая директива `include`, цикл или превышение глубины вложенности, незакрытая `${...}`; с `--strict` — ещё и неизвестная или пустая переменная окружения); `2` — ошибка аргументов командной строки.

Сообщения программы содержат кириллицу, поэтому в старой консоли Windows имеет смысл заранее выполнить `chcp 65001` (в PowerShell 7 и Windows Terminal кодировка UTF-8 уже используется по умолчанию).

> Примечание о проверке: в среде, где готовился ответ, OCaml не установлен (`Get-Command ocaml` ничего не находит), поэтому сборка и запуск не выполнялись. Вывод в разделе «Пример запуска» — ожидаемый, восстановленный по коду, а не снятый с запуска.

## Пример запуска

Готовим во временном каталоге файлы из постановки (репозиторий при этом не засоряется). Одинарные кавычки в here-string нужны, чтобы `${HOST}` не подставил сам PowerShell:

```powershell
$demo = Join-Path $env:TEMP 'nl-conf-demo'
New-Item -ItemType Directory -Force $demo | Out-Null
@'
# основной конфиг
port = 8080
host = ${HOST}
include "logging.conf"
include "paths.conf"
'@ | Set-Content -Path (Join-Path $demo 'maketest.conf') -Encoding utf8
@'
# уровень логирования
log_level = info
'@ | Set-Content -Path (Join-Path $demo 'logging.conf') -Encoding utf8
@'
# путь к журналу
log_path = /var/log/app.log
'@ | Set-Content -Path (Join-Path $demo 'paths.conf') -Encoding utf8

Push-Location $demo
$env:HOST = 'example.org'
& "$env:TEMP\preprocess.exe" maketest.conf
Pop-Location
```

Ожидаемый stdout (код возврата 0; stderr пуст):

```
port = 8080
host = example.org
log_level = info
log_path = /var/log/app.log
```

BOM в начале файла, который добавляет `Set-Content -Encoding utf8` в PowerShell 5.1, программа отбрасывает, поэтому первая строка разбирается корректно. Если `HOST` не задана, по умолчанию выдаётся предупреждение и подставляется пустое значение (код возврата 0):

```powershell
Push-Location $demo
Remove-Item Env:HOST
& "$env:TEMP\preprocess.exe" maketest.conf
Pop-Location
```

Ожидаемый stderr:

```
maketest.conf:3: предупреждение: неизвестная переменная окружения HOST
```

С флагом `--strict` та же ситуация становится ошибкой (код возврата 1):

```powershell
Push-Location $demo
& "$env:TEMP\preprocess.exe" --strict maketest.conf
Pop-Location
```

```
maketest.conf:3: неизвестная переменная окружения HOST
```

Цикл include обнаруживается по стеку уже открытых файлов. Положим в тот же каталог `main.conf`, где `include "sub.conf"` стоит в первой строке, и `sub.conf`, где `include "main.conf"` стоит во второй:

```powershell
@'
include "sub.conf"
port = 8080
'@ | Set-Content -Path (Join-Path $demo 'main.conf') -Encoding utf8
@'
log_level = info
include "main.conf"
'@ | Set-Content -Path (Join-Path $demo 'sub.conf') -Encoding utf8

Push-Location $demo
& "$env:TEMP\preprocess.exe" main.conf
Pop-Location
```

Ожидаемый stderr (код возврата 1):

```
sub.conf:2: циклический include: main.conf
```

Если `HOST` пуста (`$env:HOST = ''`), выводится `maketest.conf:3: предупреждение: пустое значение переменной HOST`, а результат содержит `host = `. Глубина вложенности `include` ограничена 20 уровнями: при превышении выводится `файл:строка: превышена максимальная глубина вложенности include (20)` и код возврата 1.