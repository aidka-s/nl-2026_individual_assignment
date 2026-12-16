# frozen_string_literal: true

# 2.4. Расстановка знаков между цифрами.
#
# Между цифрами строки можно вставить '+', '-', '*' или ничего не вставлять
# (склейка соседних цифр в одно число). Требуется найти все выражения,
# значение которых равно целевому, с обычным приоритетом операций.
#
# Выражение вычисляется вручную, без eval. Состояние рекурсии:
#   value   — сумма уже закрытых слагаемых;
#   term    — произведение уже набранных множителей текущего слагаемого;
#   operand — текущее число, набираемое цифра за цифрой (склейка);
#   sign    — знак текущего слагаемого (+1 или -1).
# Значение выражения на конце строки: value + sign * term * operand.

MAX_PRINTED = 200
USAGE = 'usage: ruby src/main.rb <digits> <target> [--no-concat]'

# Ошибка в аргументах командной строки (код возврата 2).
class UsageError < StandardError; end

# Ошибка во входных данных (код возврата 1).
class InputError < StandardError; end

# Перебор всех расстановок знаков.
class ExpressionSearch
  attr_reader :found, :nodes

  def initialize(digits, target, allow_concat)
    @digits = digits
    @target = target
    @allow_concat = allow_concat
    @found = []
    @nodes = 0
  end

  # Запускает перебор с первой цифры и возвращает найденные выражения
  # в лексикографическом порядке.
  def run
    dfs(1, 0, 1, digit_at(0), +1, @digits[0])
    @found.sort
  end

  private

  def digit_at(pos)
    @digits[pos].ord - '0'.ord
  end

  # pos     — номер ещё не обработанной цифры;
  # value   — сумма закрытых слагаемых;
  # term    — произведение набранных множителей текущего слагаемого;
  # operand — текущее (склеиваемое) число;
  # sign    — знак текущего слагаемого;
  # expr    — накопленная строка выражения.
  def dfs(pos, value, term, operand, sign, expr)
    @nodes += 1

    if pos == @digits.length
      # Текущее слагаемое закрывается: value + sign * term * operand.
      @found << expr if value + (sign * term * operand) == @target
      return
    end

    digit = digit_at(pos)
    digit_str = @digits[pos]

    # Вариант 1: ничего не вставляем, продолжаем текущее число.
    # Ведущий ноль в склеенном числе запрещён: operand == 0 означает,
    # что число начинается с нуля, и дописывать к нему цифры нельзя.
    if @allow_concat && operand != 0
      dfs(pos + 1, value, term, (operand * 10) + digit, sign, expr + digit_str)
    end

    # Вариант 2: '+', текущее слагаемое закрывается.
    dfs(pos + 1, value + (sign * term * operand), 1, digit, +1, "#{expr}+#{digit_str}")

    # Вариант 3: '-', текущее слагаемое закрывается.
    dfs(pos + 1, value + (sign * term * operand), 1, digit, -1, "#{expr}-#{digit_str}")

    # Вариант 4: '*', текущее число становится ещё одним множителем.
    dfs(pos + 1, value, term * operand, digit, sign, "#{expr}*#{digit_str}")
  end
end

# Разбирает аргументы командной строки.
def parse_args(argv)
  allow_concat = true
  positional = []

  argv.each do |arg|
    case arg
    when '--no-concat'
      allow_concat = false
    else
      if arg.start_with?('--')
        raise UsageError, "unknown option: #{arg}\n#{USAGE}"
      end
      positional << arg
    end
  end

  raise UsageError, "missing arguments\n#{USAGE}" if positional.empty?
  if positional.length != 2
    raise UsageError, "expected 2 arguments, got #{positional.length}\n#{USAGE}"
  end

  digits = positional[0]
  target_str = positional[1]

  raise InputError, 'digits string is empty' if digits.empty?

  digits.each_char.with_index(1) do |char, index|
    next if char >= '0' && char <= '9'

    raise InputError, "non-digit character #{char.inspect} at position #{index} in #{digits.inspect}"
  end

  unless target_str.match?(/\A[+-]?\d+\z/)
    raise InputError, "target is not an integer: #{target_str.inspect}"
  end

  [digits, Integer(target_str, 10), allow_concat]
end

# Печатает результат перебора.
def print_result(digits, target, allow_concat, found, nodes, elapsed)
  puts "digits=#{digits} target=#{target}"
  puts 'mode=no-concat' unless allow_concat
  puts "found=#{found.length}"

  found.first(MAX_PRINTED).each { |expr| puts expr }
  if found.length > MAX_PRINTED
    puts "omitted=#{found.length - MAX_PRINTED}"
  end

  puts format('time_ms=%.1f', elapsed * 1000.0)
  puts "nodes=#{nodes}"
end

def main(argv)
  if argv.include?('--help') || argv.include?('-h')
    puts USAGE
    return 0
  end

  digits, target, allow_concat = parse_args(argv)

  started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
  search = ExpressionSearch.new(digits, target, allow_concat)
  found = search.run
  elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started

  print_result(digits, target, allow_concat, found, search.nodes, elapsed)
  0
rescue UsageError => e
  warn e.message
  2
rescue InputError => e
  warn "error: #{e.message}"
  1
end

exit(main(ARGV))