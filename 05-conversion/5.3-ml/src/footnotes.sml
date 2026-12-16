(* ==================================================================== *)
(*  5.3. Сноски Markdown -> TSV                                         *)
(*  Standard ML (SML/NJ 110.79+ / MLton 2021+), только Basis Library.   *)
(*                                                                      *)
(*  Запуск: footnotes <article.md> <footnotes.tsv>                      *)
(*  Коды возврата: 0 — успех, 1 — есть неопределённые ссылки,           *)
(*                 2 — ошибка аргументов, ввода-вывода или разбора.     *)
(* ==================================================================== *)

exception Parse of string       (* текст исключения содержит номер строки *)

type def = { id : string, text : string, line : int }

fun atLine n msg = raise Parse ("line " ^ Int.toString n ^ ": " ^ msg)

(* -------------------------- строковые утилиты ------------------------ *)

fun member (x, xs) = List.exists (fn y => y = x) xs

(* индекс первого вхождения sub в s, начиная с i *)
fun findFrom (s, sub, i) =
  if i + size sub > size s then NONE
  else if String.substring (s, i, size sub) = sub then SOME i
  else findFrom (s, sub, i + 1)

fun dropWhile p [] = []
  | dropWhile p (x :: xs) = if p x then dropWhile p xs else x :: xs

fun trimLeft s = String.implode (dropWhile Char.isSpace (String.explode s))

fun trimRight s =
  String.implode (List.rev (dropWhile Char.isSpace (List.rev (String.explode s))))

fun trim s = trimLeft (trimRight s)

(* продолжение определения: отступ в 4 пробела или табуляция *)
fun isContinuation ln = String.isPrefix "    " ln orelse String.isPrefix "\t" ln

(* убирает перевод строки/возврат каретки от TextIO.inputLine *)
fun chomp s =
  let val t = if String.isSuffix "\n" s
              then String.substring (s, 0, size s - 1) else s
  in if String.isSuffix "\r" t
     then String.substring (t, 0, size t - 1) else t end

(* ---------------------------- чтение файла --------------------------- *)

fun readLines path =
  let
    val ins = TextIO.openIn path
    fun loop acc =
      case TextIO.inputLine ins of
        NONE => List.rev acc
      | SOME ln => loop (chomp ln :: acc)
    val lines = loop [] handle e => (TextIO.closeIn ins; raise e)
  in (TextIO.closeIn ins; lines) end

(* ------------------------- разбор Markdown --------------------------- *)

(* Заголовок определения "[^id]: текст" (допускается ведущий отступ). *)
fun defStart (n, ln) =
  if String.isPrefix "[^" ln then
    (case findFrom (ln, "]:", 2) of
       NONE => NONE
     | SOME i =>
         let val id = String.substring (ln, 2, i - 2)
             val text = trim (String.substring (ln, i + 2, size ln - (i + 2)))
         in if id = "" then atLine n "empty footnote id" else SOME (id, text) end)
  else NONE

(* Ссылки [^id] в строке; код в обратных кавычках пропускается. *)
fun refsIn (n, line) =
  let
    val len = size line
    fun ticks i =
      if i < len andalso String.sub (line, i) = #"`" then 1 + ticks (i + 1)
      else 0
    fun closingTicks k i =
      if i >= len then NONE
      else if String.sub (line, i) = #"`" then
        let val m = ticks i in
          if m = k then SOME (i + m) else closingTicks k (i + m)
        end
      else closingTicks k (i + 1)
    fun loop (i, acc) =
      if i >= len then List.rev acc
      else if String.sub (line, i) = #"`" then
        let val k = ticks i in
          case closingTicks k (i + k) of
            NONE => atLine n "unterminated code span"
          | SOME j => loop (j, acc)
        end
      else if String.sub (line, i) = #"["
              andalso i + 1 < len
              andalso String.sub (line, i + 1) = #"^" then
        (case findFrom (line, "]", i + 2) of
           NONE => loop (i + 2, acc)
         | SOME j =>
             let val id = String.substring (line, i + 2, j - (i + 2)) in
               if id = "" then atLine n "empty footnote id"
               else loop (j + 1, id :: acc)
             end)
      else loop (i + 1, acc)
  in loop (0, []) end

(* Маркер ограды блока кода: ``` или ~~~. *)
fun fenceMarker ln =
  let val t = trimLeft ln in
    if String.isPrefix "```" t then SOME "```"
    else if String.isPrefix "~~~" t then SOME "~~~"
    else NONE
  end

(* Проход по файлу: определения + строки обычного текста с номерами. *)
fun parse lines =
  let
    fun gather (m, parts, rest) =
      case rest of
        [] => (List.rev parts, m, [])
      | l :: tl =>
          if isContinuation l then gather (m + 1, trim l :: parts, tl)
          else (List.rev parts, m, rest)

    fun scan (n, fence, defs, body, rest) =
      case rest of
        [] => (List.rev defs, List.rev body)
      | ln :: tl =>
          (case fence of
             SOME mk =>
               if String.isPrefix mk (trimLeft ln) then
                 scan (n + 1, NONE, defs, body, tl)
               else scan (n + 1, fence, defs, body, tl)
           | NONE =>
               (case fenceMarker ln of
                  SOME mk => scan (n + 1, SOME mk, defs, body, tl)
                | NONE =>
                    (case defStart (n, trimLeft ln) of
                       SOME (id, first) =>
                         let
                           val (cont, m, rest') = gather (n + 1, [], tl)
                           val parts =
                             List.filter (fn s => s <> "") (first :: cont)
                           val d = { id = id
                                   , text = String.concatWith " " parts
                                   , line = n }
                         in scan (m, NONE, d :: defs, body, rest') end
                     | NONE => scan (n + 1, NONE, defs, (n, ln) :: body, tl))))
  in scan (1, NONE, [], [], lines) end

(* Повторное определение того же id — ошибка разбора. *)
fun checkDuplicates (defs : def list) =
  let
    fun loop [] = ()
      | loop ((d : def) :: ds) =
          (case List.find (fn e => #id e = #id d) ds of
             NONE => loop ds
           | SOME e =>
               atLine (#line e) ("footnote '" ^ #id e
                                 ^ "' already defined at line "
                                 ^ Int.toString (#line d)))
  in loop defs end

(* ------------------------------- вывод ------------------------------- *)

fun countUses (refs : string list, id : string) =
  List.length (List.filter (fn r => r = id) refs)

fun uniq xs =
  let
    fun loop (seen, acc) [] = List.rev acc
      | loop (seen, acc) (y :: ys) =
          if member (y, seen) then loop (seen, acc) ys
          else loop (y :: seen, y :: acc) ys
  in loop ([], []) xs end

(* TSV-экранирование: табуляция, перевод строки и CR -> \t, \n, \r. *)
fun escapeTsv s =
  String.concat (List.map
    (fn #"\t" => "\\t" | #"\n" => "\\n" | #"\r" => "\\r" | c => String.str c)
    (String.explode s))

fun closeQuietly outs = (TextIO.closeOut outs; ()) handle _ => ()

fun writeTsv (path : string, defs : def list, refs : string list) =
  let
    val outs = TextIO.openOut path
    fun put s = TextIO.output (outs, s)
    fun row (d : def) =
      put (#id d ^ "\t" ^ escapeTsv (#text d) ^ "\t" ^ Int.toString (#line d)
           ^ "\t" ^ Int.toString (countUses (refs, #id d)) ^ "\n")
  in
    ( put "id\ttext\tline\tuses\n"
    ; List.app row defs
    ; TextIO.closeOut outs )
    handle e => (closeQuietly outs; raise e)
  end

(* ----------------------------- программа ----------------------------- *)

fun fail msg =
  ( TextIO.output (TextIO.stdErr, "footnotes: " ^ msg ^ "\n")
  ; TextIO.flushOut TextIO.stdErr
  ; 2 )

fun run (inPath, outPath) =
  let
    val lines = readLines inPath
    val (defs, body) = parse lines
    val () = checkDuplicates defs
    val refs = List.concat (List.map refsIn body)
    val undefined =
      List.filter (fn r => not (List.exists (fn d => #id d = r) defs)) refs
    val unused = List.filter (fn d => countUses (refs, #id d) = 0) defs
    fun say s = TextIO.output (TextIO.stdOut, s)
  in
    writeTsv (outPath, defs, refs);
    say ("definitions=" ^ Int.toString (List.length defs)
         ^ " references=" ^ Int.toString (List.length refs)
         ^ " undefined=" ^ Int.toString (List.length undefined)
         ^ " unused=" ^ Int.toString (List.length unused) ^ "\n");
    if null undefined then ()
    else say ("undefined refs: " ^ String.concatWith " " (uniq undefined) ^ "\n");
    if null unused then ()
    else say ("unused defs: "
              ^ String.concatWith " " (List.map (fn d => #id d) unused) ^ "\n");
    TextIO.flushOut TextIO.stdOut;
    if null undefined then OS.Process.success else OS.Process.failure
  end

(* SML/NJ кладёт имя загруженного скрипта (и @SML-аргументы) в argv;
   отбрасываем их, чтобы программа одинаково работала в SML/NJ и MLton. *)
fun realArgs args =
  List.filter
    (fn a => not (String.isSuffix ".sml" a)
              andalso not (String.isPrefix "@SML" a)
              andalso a <> "sml")
    args

fun main () =
  let
    val args = realArgs (CommandLine.arguments ())
    val status =
      case args of
        [src, dst] =>
          (run (src, dst)
             handle Parse msg => fail msg
                  | e => fail (General.exnMessage e))
      | _ => fail "usage: footnotes <article.md> <footnotes.tsv>"
  in OS.Process.exit status end

val () = main ()