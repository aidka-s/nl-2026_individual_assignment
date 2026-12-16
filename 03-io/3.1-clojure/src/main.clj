(ns spellcheck
  "3.1. Проверка орфографии по словарю с отчётом.

  Использование: clojure -M src/main.clj <словарь> <текст> <отчёт>

  Словарь читается по одному слову в строке, текст — построчно (line-seq),
  поэтому весь файл в память не загружается: в памяти остаются только
  множество встреченных слов (для статистики) и найденные неизвестные слова."
  (:require [clojure.java.io :as io]
            [clojure.string :as str])
  (:import (java.util Locale)))

;; ==== Разбор текста на слова (Unicode, без зависимости от локали) ====

(defn- word-char?
  "Истина, если код символа — буква, цифра или комбинирующая метка.
  Проверка идёт по коду символа, а не по регулярному выражению \\w."
  [^long cp]
  (let [t (long (Character/getType (int cp)))]
    (or (Character/isLetter (int cp))
        (Character/isDigit (int cp))
        (= t (long Character/NON_SPACING_MARK))
        (= t (long Character/COMBINING_SPACING_MARK)))))

(defn- code-points
  "Строка -> вектор кодов Unicode (суррогатные пары не разрываются)."
  [^String s]
  (let [n (.length s)]
    (loop [i 0 acc []]
      (if (>= i n)
        acc
        (let [cp (long (.codePointAt s i))]
          (recur (+ i (long (Character/charCount (int cp))))
                 (conj acc cp)))))))

(defn- tokens
  "Последовательность слов строки: максимальные цепочки букв/цифр/меток.
  Пунктуация и пробелы служат разделителями и в слова не попадают."
  [^String line]
  (let [n (.length line)]
    (loop [i 0 acc []]
      (if (>= i n)
        acc
        (let [cp (long (.codePointAt line i))
              step (long (Character/charCount (int cp)))]
          (if (word-char? cp)
            (let [end (loop [k (+ i step)]
                        (if (>= k n)
                          k
                          (let [c (long (.codePointAt line k))]
                            (if (word-char? c)
                              (recur (+ k (long (Character/charCount (int c)))))
                              k))))]
              (recur end (conj acc (subs line i end))))
            (recur (+ i step) acc)))))))

(defn- lower
  "Нижний регистр независимо от текущей локали (Locale/ROOT)."
  [^String s]
  (.toLowerCase s Locale/ROOT))

(defn- strip-bom [^String s]
  (if (.startsWith s "\uFEFF") (subs s 1) s))

;; ==== Словарь ====

(defn- load-dictionary
  "Читает словарь в {:words #{...} :by-first {первый-код [[слово коды] ...]}}.
  Индекс по первой букве позволяет не перебирать весь словарь для каждого слова."
  [path]
  (with-open [r (io/reader (io/file path) :encoding "UTF-8")]
    (let [words (->> (line-seq r)
                     (map strip-bom)
                     (map str/trim)
                     (remove str/blank?)
                     (map lower)
                     distinct)]
      (when (empty? words)
        (throw (ex-info "словарь пуст: нет ни одного слова" {:kind :empty-dictionary})))
      (reduce (fn [acc w]
                (let [cps (code-points w)]
                  (-> acc
                      (update :words conj w)
                      (update-in [:by-first (first cps)]
                                 (fnil conj []) [w cps]))))
              {:words #{} :by-first {}}
              words))))

;; ==== Подбор кандидатов ====

(defn- match-score
  "Число позиций, в которых коды двух слов совпадают (по короткому слову)."
  [a b]
  (let [n (min (count a) (count b))]
    (loop [i 0 s 0]
      (if (>= i n)
        s
        (recur (inc i) (if (= (nth a i) (nth b i)) (inc s) s))))))

(defn- candidates
  "До трёх слов словаря с той же первой буквой и длиной в пределах ±2.
  Порядок: больше совпадающих позиций, затем ближе по длине, затем по алфавиту."
  [dict ^String word]
  (let [cps (code-points word)
        n (count cps)]
    (->> (get-in dict [:by-first (first cps)])
         (filter (fn [[_ c]] (<= (Math/abs (long (- n (count c)))) 2)))
         (map (fn [[w c]] [(match-score cps c)
                           (Math/abs (long (- n (count c))))
                           w]))
         (sort-by (fn [[s d w]] [(- (long s)) (long d) w]))
         (take 3)
         (mapv (fn [entry] (nth entry 2))))))

;; ==== Проход по тексту ====

(defn- scan-text
  "Один потоковый проход по тексту: строки, слова, уникальные, неизвестные."
  [dict path]
  (with-open [r (io/reader (io/file path) :encoding "UTF-8")]
    (loop [lines (line-seq r)
           line-no 0
           total 0
           unique #{}
           cache {}
           unknown []]
      (if-let [^String line (first lines)]
        (let [line (if (zero? line-no) (strip-bom line) line)
              toks (mapv lower (tokens line))
              [found cache'] (reduce
                              (fn [[acc seen] w]
                                (if (contains? (:words dict) w)
                                  [acc seen]
                                  (let [cs (get seen w)]
                                    (if cs
                                      [(conj acc {:line (inc line-no)
                                                  :word w
                                                  :candidates cs}) seen]
                                      (let [cs (candidates dict w)]
                                        [(conj acc {:line (inc line-no)
                                                    :word w
                                                    :candidates cs})
                                         (assoc seen w cs)])))))
                              [[] cache]
                              toks)]
          (recur (rest lines)
                 (inc line-no)
                 (+ total (count toks))
                 (into unique toks)
                 cache'
                 (into unknown found)))
        {:lines line-no
         :total total
         :unique (count unique)
         :unknown unknown}))))

;; ==== Отчёт ====

(defn- percent
  "Доля в процентах с одним знаком после точки, точка — независимо от локали."
  [part whole]
  (if (zero? whole)
    "0.0%"
    (String/format Locale/ROOT "%.1f%%"
                   (to-array [(double (* 100.0 (/ (double part) (double whole))))]))))

(defn- unknown-line [{:keys [line word candidates]}]
  (str "строка " line ": \"" word "\" -> "
       (if (seq candidates) (str/join ", " candidates) "нет кандидатов")))

(defn- console-lines
  "Заголовок, строки с неизвестными словами и итог — в консоль."
  [text-name {:keys [lines total unique unknown]}]
  (concat
   [(str text-name ": строк " lines ", слов " total ", уникальных " unique)]
   (map unknown-line unknown)
   [(str "неизвестных слов: " (count unknown)
         " (" (percent (count unknown) total) ")")]))

(defn- report-lines
  "То же, что в консоль, плюс итоговая статистика — в файл."
  [text-name stats]
  (let [n (count (:unknown stats))]
    (concat (console-lines text-name stats)
            [""]
            [(str "всего слов: " (:total stats))
             (str "уникальных слов: " (:unique stats))
             (str "неизвестных слов: " n)
             (str "доля ошибок: " (percent n (:total stats)))])))

(defn- write-lines! [path lines]
  (with-open [w (io/writer (io/file path) :encoding "UTF-8")]
    (doseq [line lines]
      (.write w ^String (str line))
      (.write w "\n"))))

;; ==== Точка входа ====

(defn- fail!
  "Сообщение об ошибке в stderr и код возврата 2."
  [message]
  (binding [*out* *err*]
    (println (str "ошибка: " message))
    (flush))
  (System/exit 2))

(defn- usage! []
  (binding [*out* *err*]
    (println "usage: run.sh <словарь> <текст> <отчёт>")
    (flush))
  (System/exit 2))

(defn- check-files! [dictionary-path text-path report-path]
  (doseq [path [dictionary-path text-path]]
    (let [f (io/file path)]
      (when-not (.isFile f)
        (fail! (str "файл не найден: " path)))
      (when-not (.canRead f)
        (fail! (str "файл недоступен для чтения: " path)))))
  (let [dict (try
               (load-dictionary dictionary-path)
               (catch clojure.lang.ExceptionInfo e
                 (fail! (.getMessage e))))
        text-name (.getName (io/file text-path))
        stats (try
                (scan-text dict text-path)
                (catch java.io.IOException e
                  (fail! (str "не удалось прочитать " text-path ": " (.getMessage e)))))]
    (when (zero? (:total stats))
      (fail! (str "текст пуст: в файле " text-path " нет ни одного слова")))
    (doseq [line (console-lines text-name stats)]
      (println line))
    (flush)
    (try
      (write-lines! report-path (report-lines text-name stats))
      (catch java.io.IOException e
        (fail! (str "не удалось записать отчёт " report-path ": " (.getMessage e)))))
    (when (pos? (count (:unknown stats)))
      (System/exit 1))))

(defn -main [& args]
  (if (= 3 (count args))
    (apply check-files! args)
    (usage!)))

;; clojure.main при запуске файла-скрипта загружает его, но -main сам не вызывает,
;; поэтому при запуске `clojure -M src/main.clj ...` вызываем точку входа явно.
(apply -main *command-line-args*)
