# 1.1. Параллельная карта расстояний до ближайшей точки

**Раздел:** 1. Многопоточность · **Язык:** Groovy · **Рекурсия:** нет

## Постановка

На плоскости задан набор точек («станций») с номерами. Нужно для каждой клетки сетки `W × H` найти расстояние до ближайшей станции и её номер, то есть построить карту расстояний. Работа распределяется по строкам сетки: каждая строка — независимая единица работы, пул потоков разбирает строки и для каждой клетки перебирает станции.

## Входные данные

```
run.sh <параметры> <станции> <выход>
```

`params.txt`:

```
width 640
height 480
x_min 0
x_max 100
y_min 0
y_max 100
```

`stations.txt` — по строке на станцию: `id x y`.

```
1 12.5 40.0
2 77.0 15.5
3 50.0 50.0
```

## Выходные данные

- `map.pgm` — карта в градациях серого: близкие клетки светлее, далёкие темнее (P5);
- `nearest.csv` — по строке на клетку: `x y station_id distance` (только с флагом `--csv`, иначе не пишется);
- в консоль — время работы для 1, 2, 4 и 8 потоков, ускорение и контрольная сумма результата.

## Пример

```
stations=3 grid=640x480 threads=4
threads=1 time=1.82s speedup=1.00 checksum=3ac71d02
threads=2 time=0.95s speedup=1.92 checksum=3ac71d02
threads=4 time=0.51s speedup=3.57 checksum=3ac71d02
threads=8 time=0.34s speedup=5.35 checksum=3ac71d02
```

## Требования

- только стандартная библиотека Groovy и JDK: `java.util.concurrent` (`ExecutorService`, `Callable`/`Future`), без GPars, Akka и внешних зависимостей;
- результат не зависит от числа потоков: при равном расстоянии до двух станций выбирается станция с меньшим номером, проверка — контрольной суммой;
- перебор станций оптимизирован: если квадрат расстояния до станции уже больше текущего минимума, расстояние не вычисляется;
- координаты и параметры проверяются, пустой список станций — понятная ошибка;
- расчёт ведётся в `double`, без потери точности при переводе в градации PGM.

## Что демонстрирует

Декомпозицию по данным, пул потоков и сбор результатов, детерминированность при параллельных вычислениях, отсечение вариантов в горячем цикле.

## Сборка и запуск

Требования: Groovy 2.4+ (код совместим с Groovy 3.x и 4.x) и JDK 8+; сторонние
библиотеки и GPars не нужны. Проверка установки: `groovy --version`.

Интерпретация — основной способ (интерфейс `run.sh <параметры> <станции> <выход>`):

```powershell
groovy .\src\DistanceMap.groovy .\src\params.txt .\src\stations.txt "$env:TEMP\map.pgm"
```

С флагом `--csv` рядом с картой появится `nearest.csv` — по строке на клетку:
`x y station_id distance`, где `x`, `y` — координаты центра клетки:

```powershell
groovy .\src\DistanceMap.groovy .\src\params.txt .\src\stations.txt "$env:TEMP\map.pgm" --csv
```

Компиляция и запуск скомпилированного скрипта:

```powershell
groovyc -d "$env:TEMP\nl-1.1-classes" .\src\DistanceMap.groovy
java -cp "$env:TEMP\nl-1.1-classes;$env:GROOVY_HOME\lib\*" DistanceMap .\src\params.txt .\src\stations.txt "$env:TEMP\map.pgm"
```

Переменная `GROOVY_HOME` должна указывать на каталог установки Groovy; если она не
задана, добавьте в classpath путь к `groovy-*.jar` (или `groovy-all-*.jar`).
В Linux/macOS команды те же, но пути разделяются `/`, вместо `$env:TEMP` используется
`/tmp`, а разделитель classpath — `:` (и вместо `.\src\...` — `./src/...`).

Коды возврата: 0 — успех, 2 — ошибка аргументов, 1 — некорректные входные данные
или ошибка ввода-вывода.

## Пример запуска

```powershell
groovy .\src\DistanceMap.groovy .\src\params.txt .\src\stations.txt "$env:TEMP\map.pgm"
```

Groovy в PATH отсутствует, поэтому фактический запуск выполнен уже установленным
Groovy 4.0.33 (`groovy-eclipse-batch` из расширения Gradle для VS Code) на JDK 21:

```powershell
java -cp groovy-eclipse-batch-4.0.33-02.jar groovy.ui.GroovyMain .\src\DistanceMap.groovy .\src\params.txt .\src\stations.txt "$env:TEMP\map.pgm" --csv
```

Фактический вывод (времена зависят от машины; контрольная сумма и CSV стабильны):

```
stations=3 grid=640x480 threads=4
threads=1 time=0.15s speedup=1.00 checksum=b77c335f
threads=2 time=0.07s speedup=2.02 checksum=b77c335f
threads=4 time=0.05s speedup=3.08 checksum=b77c335f
threads=8 time=0.05s speedup=2.93 checksum=b77c335f
```

`map.pgm` — 640×480 в формате P5 (307215 байт: 15-байтный заголовок и 307200 пикселей).
С флагом `--csv` файл `nearest.csv` содержит 307200 строк и начинается строками:

```
0.078125 0.104167 1 41.784931
0.234375 0.104167 1 41.738748
0.390625 0.104167 1 41.693099
```