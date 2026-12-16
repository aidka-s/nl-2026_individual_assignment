#!/usr/bin/env lua
-- convert.lua -- перекодировка текста UTF-8 <-> CP1251 на стандартной библиотеке Lua 5.4.
-- Запуск: lua convert.lua [--strict] <входной файл> <выходной файл> <utf8-to-cp1251|cp1251-to-utf8>

local BLOCK = 4096    -- размер блока чтения и записи, байт
local MAX_LIST = 32   -- сколько позиций печатать в списках

-- Таблица CP1251 задана в коде явно: байты 0x80..0xBF (false -- байт не определён).
local CP1251_HIGH = {
  0x0402, 0x0403, 0x201A, 0x0453, 0x201E, 0x2026, 0x2020, 0x2021, 0x20AC, 0x2030, 0x0409, 0x2039, 0x040A, 0x040C, 0x040B, 0x040F,
  0x0452, 0x2018, 0x2019, 0x201C, 0x201D, 0x2022, 0x2013, 0x2014, false,  0x2122, 0x0459, 0x203A, 0x045A, 0x045C, 0x045B, 0x045F,
  0x00A0, 0x040E, 0x045E, 0x0408, 0x00A4, 0x0490, 0x00A6, 0x00A7, 0x0401, 0x00A9, 0x0404, 0x00AB, 0x00AC, 0x00AD, 0x00AE, 0x0407,
  0x00B0, 0x00B1, 0x0406, 0x0456, 0x0491, 0x00B5, 0x00B6, 0x00B7, 0x0451, 0x2116, 0x0454, 0x00BB, 0x0458, 0x0405, 0x0455, 0x00BF,
}
-- Байты 0xC0..0xFF: буквы А..я (U+0410..U+044F).
local CP1251_CYRILLIC = {
  0x0410, 0x0411, 0x0412, 0x0413, 0x0414, 0x0415, 0x0416, 0x0417, 0x0418, 0x0419, 0x041A, 0x041B, 0x041C, 0x041D, 0x041E, 0x041F,
  0x0420, 0x0421, 0x0422, 0x0423, 0x0424, 0x0425, 0x0426, 0x0427, 0x0428, 0x0429, 0x042A, 0x042B, 0x042C, 0x042D, 0x042E, 0x042F,
  0x0430, 0x0431, 0x0432, 0x0433, 0x0434, 0x0435, 0x0436, 0x0437, 0x0438, 0x0439, 0x043A, 0x043B, 0x043C, 0x043D, 0x043E, 0x043F,
  0x0440, 0x0441, 0x0442, 0x0443, 0x0444, 0x0445, 0x0446, 0x0447, 0x0448, 0x0449, 0x044A, 0x044B, 0x044C, 0x044D, 0x044E, 0x044F,
}

local byte_to_cp, cp_to_byte = {}, {}
for b = 0, 0x7F do byte_to_cp[b], cp_to_byte[b] = b, b end
for i = 1, #CP1251_HIGH do
  local cp = CP1251_HIGH[i]
  if cp then byte_to_cp[0x7F + i], cp_to_byte[cp] = cp, 0x7F + i end
end
for i = 1, #CP1251_CYRILLIC do
  byte_to_cp[0xBF + i], cp_to_byte[CP1251_CYRILLIC[i]] = CP1251_CYRILLIC[i], 0xBF + i
end

local UTF8_MASK = { [2] = 0x1F, [3] = 0x0F, [4] = 0x07 }
local UTF8_MIN = { [2] = 0x80, [3] = 0x800, [4] = 0x10000 }
local UTF8_LEN = {}
for b = 0xC2, 0xDF do UTF8_LEN[b] = 2 end
for b = 0xE0, 0xEF do UTF8_LEN[b] = 3 end
for b = 0xF0, 0xF4 do UTF8_LEN[b] = 4 end

-- Русская форма числительного: plural(3, "замена", "замены", "замен") -> "замены".
local function plural(n, one, few, many)
  local d10, d100 = n % 10, n % 100
  if d10 == 1 and d100 ~= 11 then return one end
  if d10 >= 2 and d10 <= 4 and (d100 < 12 or d100 > 14) then return few end
  return many
end

-- Код Unicode -> байты UTF-8 (кодирование вручную).
local function utf8_encode(cp)
  if cp < 0x80 then return string.char(cp) end
  if cp < 0x800 then return string.char(0xC0 | (cp >> 6), 0x80 | (cp & 0x3F)) end
  if cp < 0x10000 then
    return string.char(0xE0 | (cp >> 12), 0x80 | ((cp >> 6) & 0x3F), 0x80 | (cp & 0x3F))
  end
  return string.char(0xF0 | (cp >> 18), 0x80 | ((cp >> 12) & 0x3F),
                     0x80 | ((cp >> 6) & 0x3F), 0x80 | (cp & 0x3F))
end

-- Поток байт из файла: файл читается блоками по BLOCK байт.
local function byte_stream(file)
  local buf, pos = "", 1
  return function()
    if pos > #buf then
      buf = file:read(BLOCK)
      if not buf then return nil end
      pos = 1
    end
    local b = buf:byte(pos)
    pos = pos + 1
    return b
  end
end

-- Читатель UTF-8: последовательности разбираются побайтово вручную.
local function utf8_reader(file)
  local nextb, offset = byte_stream(file), 0
  local function bad(pos, what)
    return nil, string.format("некорректная последовательность UTF-8 (байт %d): %s", pos, what)
  end
  return function()
    local b1 = nextb()
    if not b1 then return nil end
    offset = offset + 1
    if b1 < 0x80 then return b1 end
    local len = UTF8_LEN[b1]
    if not len then return bad(offset, string.format("недопустимый ведущий байт 0x%02X", b1)) end
    local start, cp = offset, b1 & UTF8_MASK[len]
    for _ = 2, len do
      local b = nextb()
      if not b then return bad(start, "файл обрывается на неполной последовательности") end
      offset = offset + 1
      if b < 0x80 or b > 0xBF then return bad(start, string.format("неверный байт продолжения 0x%02X", b)) end
      cp = (cp << 6) | (b & 0x3F)
    end
    if cp < UTF8_MIN[len] then return bad(start, string.format("overlong-последовательность U+%04X", cp)) end
    if cp >= 0xD800 and cp <= 0xDFFF then return bad(start, string.format("суррогат U+%04X", cp)) end
    if cp > 0x10FFFF then return bad(start, string.format("код U+%04X вне Unicode", cp)) end
    return cp
  end
end

-- Читатель CP1251: один байт -- один символ.
local function cp1251_reader(file)
  local nextb, offset = byte_stream(file), 0
  return function()
    local b = nextb()
    if not b then return nil end
    offset = offset + 1
    local cp = byte_to_cp[b]
    if not cp then return nil, string.format("неопределённый байт CP1251 0x%02X (байт %d)", b, offset) end
    return cp
  end
end

local READERS = { utf8 = utf8_reader, cp1251 = cp1251_reader }
-- Буферизованная запись блоками.
local function make_writer(file)
  local parts, size = {}, 0
  local function flush()
    if #parts == 0 then return true end
    local ok, err = file:write(table.concat(parts))
    parts, size = {}, 0
    if not ok then return nil, err end
    return true
  end
  return function(s)
    parts[#parts + 1] = s
    size = size + #s
    if size >= BLOCK then return flush() end
    return true
  end, flush
end

local function die(code, fmt, ...)
  io.stderr:write("ошибка: " .. string.format(fmt, ...) .. "\n")
  os.exit(code)
end

local function usage()
  io.stderr:write("использование: lua convert.lua [--strict] <вход> <выход> <utf8-to-cp1251|cp1251-to-utf8>\n")
end

-- Посимвольное сравнение двух потоков (проверка обратимости).
local function compare_streams(next_a, next_b)
  local pos, diffs, details = 0, 0, {}
  while true do
    local ca, ea = next_a()
    if ea then return nil, nil, ea end
    local cb, eb = next_b()
    if eb then return nil, nil, eb end
    if ca == nil and cb == nil then return diffs, details end
    pos = pos + 1
    if ca ~= cb then
      diffs = diffs + 1
      if #details < MAX_LIST then details[#details + 1] = pos end
      if ca == nil or cb == nil then return nil, nil, string.format("разная длина данных (позиция %d)", pos) end
    end
  end
end

local function main()
  local strict, files = false, {}
  for i = 1, #arg do
    local a = arg[i]
    if a == "--strict" then strict = true
    elseif a == "--help" or a == "-h" then usage(); os.exit(0)
    elseif a:sub(1, 1) == "-" and a ~= "-" then usage(); die(2, "неизвестный параметр %q", a)
    else files[#files + 1] = a end
  end
  if #files ~= 3 then usage(); die(2, "нужно ровно 3 аргумента, получено %d", #files) end
  local in_path, out_path, mode = files[1], files[2], files[3]
  if mode ~= "utf8-to-cp1251" and mode ~= "cp1251-to-utf8" then
    usage(); die(2, "неизвестное направление %q", mode)
  end
  if in_path == out_path then die(2, "входной и выходной файлы совпадают: %s", in_path) end

  local in_f, in_err = io.open(in_path, "rb")
  if not in_f then die(2, "не удалось открыть входной файл %q: %s", in_path, tostring(in_err)) end
  local size = in_f:seek("end")
  if not size then in_f:close(); die(2, "не удалось определить размер файла %q", in_path) end
  in_f:seek("set", 0)
  local out_f, out_err = io.open(out_path, "wb")
  if not out_f then
    in_f:close(); die(2, "не удалось открыть выходной файл %q: %s", out_path, tostring(out_err))
  end
  local function abort(fmt, ...)
    out_f:close(); os.remove(out_path); in_f:close(); die(2, fmt, ...)
  end

  local src_enc = (mode == "utf8-to-cp1251") and "utf8" or "cp1251"
  local dst_enc = (src_enc == "utf8") and "cp1251" or "utf8"
  local next_cp = READERS[src_enc](in_f)
  local emit, flush = make_writer(out_f)
  local function put(s)
    local ok, werr = emit(s)
    if not ok then abort("ошибка записи в %q: %s", out_path, tostring(werr)) end
  end

  local chars, replaced = 0, {}
  while true do
    local cp, cp_err = next_cp()
    if cp_err then abort("%s", cp_err) end
    if not cp then break end
    chars = chars + 1
    if src_enc == "cp1251" then
      put(utf8_encode(cp))
    elseif cp_to_byte[cp] then
      put(string.char(cp_to_byte[cp]))
    elseif strict then
      abort("символ «%s» (U+%04X, позиция %d) не представим в CP1251 (--strict)", utf8_encode(cp), cp, chars)
    else
      replaced[#replaced + 1] = { pos = chars, cp = cp }
      put("?")
    end
  end

  local wok, werr = flush(); if not wok then abort("ошибка записи в %q: %s", out_path, tostring(werr)) end
  local cok, cerr = out_f:close()
  if not cok then in_f:close(); die(2, "не удалось закрыть выходной файл %q: %s", out_path, tostring(cerr)) end
  in_f:close()

  -- Обратная перекодировка: перечитываем оба файла и сверяем посимвольно.
  local orig = assert(io.open(in_path, "rb"), "не удалось перечитать входной файл")
  local conv = assert(io.open(out_path, "rb"), "не удалось перечитать выходной файл")
  local diffs, details, rt_err = compare_streams(READERS[src_enc](orig), READERS[dst_enc](conv))
  orig:close(); conv:close()
  if rt_err then die(2, "ошибка проверки round-trip: %s", rt_err) end

  -- Отчёт.
  print(string.format("%s: %d %s %s", in_path, size, plural(size, "байт", "байта", "байтов"),
                      (src_enc == "utf8") and "UTF-8" or "CP1251"))
  print(string.format("символов: %d, замен: %d", chars, #replaced))
  if #replaced > 0 then
    local items = {}
    for i = 1, math.min(#replaced, MAX_LIST) do
      items[i] = string.format("поз. %d «%s»", replaced[i].pos, utf8_encode(replaced[i].cp))
    end
    if #replaced > MAX_LIST then items[#items + 1] = string.format("… ещё %d", #replaced - MAX_LIST) end
    print("непредставимые: " .. table.concat(items, ", "))
  end
  if diffs == 0 then print("round-trip: OK"); os.exit(0) end
  print(string.format("round-trip: FAIL (%d %s)", diffs, plural(diffs, "замена", "замены", "замен")))
  if diffs > #replaced then
    local items = {}
    for i = 1, math.min(#details, MAX_LIST) do items[i] = "поз. " .. details[i] end
    print("расхождения: " .. table.concat(items, ", "))
  end
  os.exit(1)
end
main()