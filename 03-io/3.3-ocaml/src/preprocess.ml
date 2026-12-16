(* 3.3. Препроцессор конфигурационных файлов.
   Рекурсивно разворачивает include "путь", подставляет ${VAR}, удаляет
   строки-комментарии и пишет результат в stdout или в файл (-o).
   Только Stdlib; ошибки — через result, исключения ловятся в main. *)

let max_include_depth = 20

(* ---------- текстовые утилиты ---------- *)

let strip_cr s =
  let n = String.length s in
  if n > 0 && s.[n - 1] = '\r' then String.sub s 0 (n - 1) else s

let strip_bom s =
  if String.length s >= 3 && s.[0] = '\xEF' && s.[1] = '\xBB' && s.[2] = '\xBF'
  then String.sub s 3 (String.length s - 3)
  else s

let to_slashes s = String.map (fun c -> if c = '\\' then '/' else c) s

(* Путь абсолютен, если начинается с '/' или содержит диск "C:". *)
let is_absolute path =
  let path = to_slashes path in
  let n = String.length path in
  (n >= 1 && path.[0] = '/') || (n >= 2 && path.[1] = ':')

(* Абсолютный канонический ключ пути — только для поиска циклов include. *)
let normalize_key path =
  let path = to_slashes path in
  let path =
    if is_absolute path then path else Filename.concat (Sys.getcwd ()) path
  in
  let parts = String.split_on_char '/' (to_slashes path) in
  let root, rest =
    match parts with
    | drive :: tl when String.length drive = 2 && drive.[1] = ':' -> (drive ^ "/", tl)
    | _ -> ("/", parts)
  in
  let step acc part =
    match part with
    | "" | "." -> acc
    | ".." -> (match acc with [] -> [] | _ :: tl -> tl)
    | name -> name :: acc
  in
  String.lowercase_ascii (root ^ String.concat "/" (List.rev (List.fold_left step [] rest)))

let err_line display line_no msg = Printf.sprintf "%s:%d: %s" display line_no msg

(* ---------- чтение файла ---------- *)

let read_lines path =
  match open_in_bin path with
  | exception Sys_error msg -> Error msg
  | ic ->
    let rec loop acc =
      match input_line ic with
      | line -> loop (line :: acc)
      | exception End_of_file -> List.rev acc
    in
    let result = try Ok (loop []) with Sys_error msg -> Error msg in
    close_in_noerr ic;
    result

(* ---------- подстановка ${VAR}: один проход, без повторного разбора ---------- *)

let substitute ~strict display line_no line =
  let len = String.length line in
  let buf = Buffer.create (len + 16) in
  let rec go i =
    if i >= len then Ok (Buffer.contents buf)
    else if line.[i] = '$' && i + 1 < len && line.[i + 1] = '{' then begin
      match String.index_from_opt line (i + 2) '}' with
      | None -> Error (err_line display line_no "незакрытая подстановка ${...}")
      | Some close ->
        let name = String.sub line (i + 2) (close - i - 2) in
        if name = "" then Error (err_line display line_no "пустое имя переменной в ${}")
        else begin
          match Sys.getenv_opt name with
          | Some value when value <> "" -> Buffer.add_string buf value; go (close + 1)
          | found ->
            let msg =
              match found with
              | None -> Printf.sprintf "неизвестная переменная окружения %s" name
              | Some _ -> Printf.sprintf "пустое значение переменной %s" name
            in
            if strict then Error (err_line display line_no msg)
            else begin
              Printf.eprintf "%s:%d: предупреждение: %s\n" display line_no msg;
              go (close + 1)
            end
        end
    end
    else begin
      Buffer.add_char buf line.[i];
      go (i + 1)
    end
  in
  go 0

(* ---------- разбор директивы include ---------- *)

(* Ok None — строка не include; Ok (Some путь) — include; Error msg — ошибка. *)
let parse_include line =
  let text = String.trim line in
  let len = String.length text in
  let is_include =
    len >= 7 && String.sub text 0 7 = "include"
    && (len = 7 || text.[7] = ' ' || text.[7] = '\t' || text.[7] = '"')
  in
  if not is_include then Ok None
  else
    let rest = String.trim (String.sub text 7 (len - 7)) in
    if rest = "" || rest.[0] <> '"' then
      Error "после include ожидается \"путь\" в кавычках"
    else
      match String.index_from_opt rest 1 '"' with
      | None -> Error "незакрытая кавычка в директиве include"
      | Some close ->
        let target = String.sub rest 1 (close - 1) in
        let tail = String.trim (String.sub rest (close + 1) (String.length rest - close - 1)) in
        if target = "" then Error "пустой путь в директиве include"
        else if tail <> "" then Error "лишние символы после директивы include"
        else Ok (Some target)

(* ---------- рекурсивная обработка файла ---------- *)

let rec preprocess ~strict ~depth ~stack ~display ~full buf =
  match read_lines full with
  | Error msg -> Error (Printf.sprintf "%s: не удалось прочитать файл: %s" display msg)
  | Ok lines ->
    let rec each line_no = function
      | [] -> Ok ()
      | raw :: rest ->
        let raw = if line_no = 1 then strip_bom raw else raw in
        let line = strip_cr raw in
        let trimmed = String.trim line in
        if trimmed = "" || trimmed.[0] = '#' then each (line_no + 1) rest
        else
          match parse_include line with
          | Error msg -> Error (err_line display line_no msg)
          | Ok None ->
            (match substitute ~strict display line_no line with
             | Error msg -> Error msg
             | Ok text ->
               Buffer.add_string buf text;
               Buffer.add_char buf '\n';
               each (line_no + 1) rest)
          | Ok (Some target) ->
            let shown =
              let dir = Filename.dirname display in
              if dir = "." || dir = "" then target else Filename.concat dir target
            in
            let target_full =
              if is_absolute target then target else Filename.concat (Filename.dirname full) target
            in
            let key = normalize_key target_full in
            if List.mem key stack then
              Error (err_line display line_no (Printf.sprintf "циклический include: %s" shown))
            else if depth + 1 > max_include_depth then
              Error
                (err_line display line_no
                   (Printf.sprintf "превышена максимальная глубина вложенности include (%d)"
                      max_include_depth))
            else
              match
                preprocess ~strict ~depth:(depth + 1) ~stack:(key :: stack) ~display:shown
                  ~full:target_full buf
              with
              | Error msg -> Error msg
              | Ok () -> each (line_no + 1) rest
    in
    each 1 lines

(* ---------- запись файла и аргументы командной строки ---------- *)

type options = { main_file : string; output_file : string option; strict : bool }

let usage =
  String.concat "\n"
    [ "Использование: preprocess [--strict] [-o ФАЙЛ] КОНФИГ";
      "  Разворачивает include \"путь\", подставляет ${VAR}, удаляет комментарии.";
      "  -o, --output ФАЙЛ  записать результат в ФАЙЛ (по умолчанию в stdout);";
      "  --strict           неизвестная или пустая переменная — ошибка;";
      "  -h, --help         показать эту справку." ]

let parse_args argv =
  let n = Array.length argv in
  let rec loop i main output strict =
    if i >= n then
      match main with
      | Some file -> `Run { main_file = file; output_file = output; strict }
      | None -> `Error "не указан главный конфигурационный файл"
    else
      match argv.(i) with
      | "-h" | "--help" -> `Help
      | "--strict" -> loop (i + 1) main output true
      | "-o" | "--output" ->
        if i + 1 >= n then `Error (Printf.sprintf "опция %s требует аргумента" argv.(i))
        else if argv.(i + 1) = "" then `Error (Printf.sprintf "пустое имя файла для %s" argv.(i))
        else loop (i + 2) main (Some argv.(i + 1)) strict
      | arg when String.length arg > 0 && arg.[0] = '-' && arg <> "-" ->
        `Error (Printf.sprintf "неизвестная опция: %s" arg)
      | arg ->
        (match main with
         | Some _ -> `Error (Printf.sprintf "лишний аргумент: %s" arg)
         | None -> loop (i + 1) (Some arg) output strict)
  in
  loop 1 None None false

let write_file path text =
  match open_out_bin path with
  | exception Sys_error msg -> Error msg
  | oc ->
    let result =
      try begin output_string oc text; Ok () end with Sys_error msg -> Error msg
    in
    (try close_out oc with Sys_error _ -> ());
    result

let run () =
  match parse_args Sys.argv with
  | `Help -> print_string usage; print_newline (); 0
  | `Error msg -> Printf.eprintf "%s\n%s\n" msg usage; 2
  | `Run opts ->
    let display = opts.main_file in
    let full =
      if is_absolute display then display else Filename.concat (Sys.getcwd ()) display
    in
    let stack = [ normalize_key full ] in
    let buf = Buffer.create 1024 in
    (match preprocess ~strict:opts.strict ~depth:0 ~stack ~display ~full buf with
     | Error msg -> Printf.eprintf "%s\n" msg; 1
     | Ok () ->
       let text = Buffer.contents buf in
       (match opts.output_file with
        | None -> print_string text; flush stdout; 0
        | Some path ->
          (match write_file path text with
           | Ok () -> 0
           | Error msg -> Printf.eprintf "%s: не удалось записать файл: %s\n" path msg; 1)))

let () =
  let code =
    try run () with
    | Sys_error msg -> Printf.eprintf "ошибка ввода-вывода: %s\n" msg; 1
    | Failure msg -> Printf.eprintf "ошибка: %s\n" msg; 1
  in
  exit code