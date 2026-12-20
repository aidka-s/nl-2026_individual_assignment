;;;; 2.1. Minimal number of squares when a W x H rectangle is cut into
;;;; squares by straight through cuts.
;;;;
;;;; Standard Common Lisp only (hash-table, labels, multiple-value-bind).
;;;;
;;;; Usage:  rectangle <width> <height>     (one line on standard input)
;;;;
;;;; Exit codes: 0 - success, 1 - invalid input (message on stderr).

(in-package :cl-user)

(defparameter *memo* (make-hash-table :test #'equal)
  "Key (MIN . MAX) -> minimal number of squares for that rectangle.
   Squares (W = H) are the recursion base case and are not stored here.")

(defparameter *plan* nil
  "Squares of the cutting plan, filled by BUILD-PLAN (pushed, so reversed
   before printing).")

;;; ------------------------------------------------------------------
;;; Memoized recursion
;;; ------------------------------------------------------------------

(defun normalize-sides (width height)
  "Return the sides of the rectangle in canonical order: smaller first."
  (if (<= width height)
      (values width height)
      (values height width)))

(defun memo-key (width height)
  "Key used to memoize a rectangle, independent of its orientation."
  (multiple-value-bind (short long) (normalize-sides width height)
    (cons short long)))

(defun min-squares (width height)
  "Minimal number of squares a WIDTH x HEIGHT rectangle can be cut into.
   Recursive: every legal vertical and horizontal cut is tried, and the two
   parts are solved by the same function.  Results are memoized by the
   normalized side pair."
  (if (= width height)
      1                                   ; already a square
      (let ((key (memo-key width height)))
        (or (gethash key *memo*)          ; already solved
            (setf (gethash key *memo*)
                  (labels ((try-vertical (cut best)
                             ;; Cut off a strip of width CUT on the right.
                             (if (> cut (floor width 2))
                                 best
                                 (try-vertical
                                  (1+ cut)
                                  (min best (+ (min-squares cut height)
                                               (min-squares (- width cut) height))))))
                           (try-horizontal (cut best)
                             ;; Cut off a strip of height CUT on top.
                             (if (> cut (floor height 2))
                                 best
                                 (try-horizontal
                                  (1+ cut)
                                  (min best (+ (min-squares width cut)
                                               (min-squares width (- height cut))))))))
                    (try-horizontal 1 (try-vertical 1 most-positive-fixnum))))))))

;;; ------------------------------------------------------------------
;;; Plan reconstruction (from the memo table, without a new search)
;;; ------------------------------------------------------------------

(defun build-plan (x y width height)
  "Push the squares of an optimal cut of a WIDTH x HEIGHT rectangle whose
   lower left corner is (X, Y).  The first cut that reaches the optimal
   count is followed; its two parts are handled recursively."
  (if (= width height)
      (push (list x y width) *plan*)
      (let ((target (min-squares width height)))
        (block plan
          (labels ((vertical (cut)
                     (when (<= cut (floor width 2))
                       (let ((left (- width cut)))   ; LEFT >= CUT
                         (if (= target (+ (min-squares left height)
                                          (min-squares cut height)))
                             (progn
                               (build-plan x y left height)
                               (build-plan (+ x left) y cut height)
                               (return-from plan nil))
                             (vertical (1+ cut))))))
                   (horizontal (cut)
                     (when (<= cut (floor height 2))
                       (let ((bottom (- height cut))) ; BOTTOM >= CUT
                         (if (= target (+ (min-squares width bottom)
                                          (min-squares width cut)))
                             (progn
                               (build-plan x y width bottom)
                               (build-plan x (+ y bottom) width cut)
                               (return-from plan nil))
                             (horizontal (1+ cut)))))))
            (vertical 1)
            (horizontal 1)
            (error "internal error: no optimal cut for ~Dx~D" width height))))))

(defun total-area (squares)
  "Sum of the areas of (X Y SIDE) squares."
  (reduce #'+ squares
          :key (lambda (square) (let ((side (third square))) (* side side)))
          :initial-value 0))

;;; ------------------------------------------------------------------
;;; Report
;;; ------------------------------------------------------------------

(defun unique-subproblems ()
  "Number of memoized rectangles except the initial one: the initial
   rectangle is the problem itself, not a subproblem."
  (max 0 (1- (hash-table-count *memo*))))

(defun report (width height)
  "Solve WIDTH x HEIGHT and print the answer, the plan and the checks."
  (setf *memo* (make-hash-table :test #'equal)
        *plan* nil)
  (let ((count (min-squares width height)))
    (build-plan 0 0 width height)
    (let* ((squares (reverse *plan*))
           (area (* width height))
           (area-squares (total-area squares))
           (subproblems (unique-subproblems)))
      (format t "rectangle ~Dx~D~%" width height)
      (format t "squares=~D~%" count)
      (dolist (square squares)
        (destructuring-bind (x y side) square
          (format t "  (~Dx~D) at (~D,~D)~%" side side x y)))
      (format t "area=~D area_squares=~D ok=~A~%"
              area area-squares (if (= area area-squares) "yes" "no"))
      (format t "subproblems=~D~%" subproblems)
      (finish-output))))

;;; ------------------------------------------------------------------
;;; Input handling
;;; ------------------------------------------------------------------

(defun space-char-p (character)
  (member character '(#\Space #\Tab #\Return #\Linefeed #\Page) :test #'char=))

(defun strip-bom (line)
  "Drop a leading byte-order mark: PowerShell добавляет его при передаче через конвейер."
  (string-left-trim (list #\Space #\Tab #\Return #\Linefeed #\Page
                          (code-char 239) (code-char 187) (code-char 191)
                          (code-char #xFEFF))
                    line))

(defun tokenize (line)
  "Split LINE into whitespace separated tokens."
  (let ((tokens '())
        (start nil))
    (loop for i from 0 below (length line)
          for character = (char line i)
          do (if (space-char-p character)
                 (progn
                   (when start
                     (push (subseq line start i) tokens)
                     (setf start nil)))
                 (unless start
                   (setf start i))))
    (when start
      (push (subseq line start) tokens))
    (nreverse tokens)))

(defun parse-dimension (token)
  "Return TOKEN as a positive integer, or NIL if it is not one."
  (let ((value (ignore-errors (parse-integer token))))
    (and (integerp value) (plusp value) value)))

(defun quit-with (code)
  "Terminate the process with exit status CODE."
  #+sbcl (sb-ext:exit :code code)
  #+ccl (ccl:quit code)
  #+clisp (ext:quit code)
  #+ecl (ext:quit code)
  #+abcl (ext:quit :status code)
  #-(or sbcl ccl clisp ecl abcl)
  (error "Cannot exit with status ~D on this Lisp implementation." code))

(defun fail (control &rest arguments)
  "Print an error and the usage line to stderr, then exit with status 1."
  (format *error-output* "error: ~?~%" control arguments)
  (format *error-output* "usage: rectangle <width> <height>~%")
  (finish-output *error-output*)
  (quit-with 1))

(defun main ()
  "Read one command line from standard input and print the result."
  (let ((line (read-line *standard-input* nil nil)))
    (cond ((null line)
           (fail "no input, expected: rectangle <width> <height>"))
          (t
           (let ((tokens (tokenize (strip-bom line))))
             (cond ((null tokens)
                    (fail "empty input line, expected: rectangle <width> <height>"))
                   ((/= (length tokens) 3)
                    (fail "expected 3 fields (rectangle width height), got ~D in ~S"
                          (length tokens) line))
                   ((not (string-equal (first tokens) "rectangle"))
                    (fail "unknown command ~S, expected \"rectangle\"" (first tokens)))
                   (t
                    (let ((width (parse-dimension (second tokens)))
                          (height (parse-dimension (third tokens))))
                      (cond ((null width)
                             (fail "width must be a positive integer, got ~S"
                                   (second tokens)))
                            ((null height)
                             (fail "height must be a positive integer, got ~S"
                                   (third tokens)))
                            (t
                             (report width height)))))))))))

(main)