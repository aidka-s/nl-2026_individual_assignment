%%  expert.pl -- TCP-сервер экспертной системы (обратный вывод по правилам).
%%  Запуск: swipl -q -g main -t halt src/expert.pl -- 9100 src/rules.pl
%%  База: rule(Id, 'вопрос'); diagnosis(Заключение) :- Тело (rule(Id, yes|no), diagnosis(Имя), (A, B), (A ; B), true, fail).
:- use_module(library(socket)).
:- dynamic question_text/2, db_rule/2.                  % база правил (общая)
:- dynamic sess_active/1, sess_count/2, sess_num/3,     % состояние диалога
            sess_asked/2, sess_answer/3, sess_pending/3, sess_expl/2.
max_depth(64).
%  Точка входа: expert <порт> <файл базы правил>
main :-
    current_prolog_flag(argv, Argv),
    (   ( Argv = [PortArg, RulesFile] ; Argv = [_Script, PortArg, RulesFile] )
    ->  start(PortArg, RulesFile)
    ;   format(user_error, "usage: expert <port> <rules.pl>~n", []), halt(2)
    ).
start(PortArg, RulesFile) :-
    (   parse_port(PortArg, Port)
    ->  true
    ;   format(user_error, "expert: invalid port: ~w~n", [PortArg]), halt(2)
    ),
    (   load_rules(RulesFile) -> serve(Port) ; halt(1) ).
parse_port(Arg, Port) :-
    (   integer(Arg)
    ->  Port = Arg
    ;   atom_codes(Arg, Codes),
        catch(number_codes(Port, Codes), _, fail)
    ),
    integer(Port), Port > 0, Port < 65536.
%  Загрузка и проверка базы правил
load_rules(File) :-
    catch(load_rules_file(File), Error, (report_load_error(File, Error), fail)).
load_rules_file(File) :-
    (   exists_file(File)
    ->  read_rule_file(File, Questions, Clauses, Count)
    ;   throw(rule_error(0, 'rules file does not exist'))
    ),
    ( Count =:= 0 -> throw(rule_error(0, 'rules file is empty')) ; true ),
    validate_questions(Questions), validate_clauses(Clauses, Questions),
    retractall(question_text(_, _)), retractall(db_rule(_, _)),
    install(Questions, Clauses).
report_load_error(File, rule_error(TermNo, Message)) :- !,
    ( TermNo =:= 0 -> format(user_error, "expert: ~w: ~w~n", [File, Message])
    ; format(user_error, "expert: ~w: term ~w: ~w~n", [File, TermNo, Message]) ).
report_load_error(File, Error) :-
    print_message(error, Error),
    format(user_error, "expert: ~w: cannot load rules~n", [File]).
read_rule_file(File, Questions, Clauses, Count) :-
    setup_call_cleanup(open(File, read, In, [encoding(utf8)]),
                       read_terms(In, 1, Questions, Clauses, Count), close(In)).
read_terms(In, N, Questions, Clauses, Count) :-
    read_term(In, Term, [syntax_errors(error)]),
    (   Term == end_of_file
    ->  Questions = [], Clauses = [], Count is N - 1
    ;   add_term(Term, N, Questions, Questions1, Clauses, Clauses1),
        N1 is N + 1, read_terms(In, N1, Questions1, Clauses1, Count)
    ).
add_term(rule(Id, Text), N, [term(N, rule(Id, Text))|Qs], Qs, Cs, Cs) :- !.
add_term((diagnosis(Name) :- Body), N, Qs, Qs, [clause(N, Name, Body)|Cs], Cs) :- !.
add_term(_, N, _, _, _, _) :-
    throw(rule_error(N, 'expected rule(Id, Text) or diagnosis(Name) :- Body')).
expect(Cond, N, Message) :- ( Cond -> true ; throw(rule_error(N, Message)) ).
validate_questions(Questions) :-
    forall(member(term(N, rule(Id, Text)), Questions), validate_question(N, Id, Text)),
    findall(Id, member(term(_, rule(Id, _)), Questions), Ids),
    (   duplicate(Ids, Dup), format(atom(Msg), 'duplicate question text for ~w', [Dup])
    ->  throw(rule_error(0, Msg))
    ;   true ).
validate_question(N, Id, Text) :-
    expect(atom(Id), N, 'question id must be an atom'),
    expect(( Id \== yes, Id \== no ), N, 'yes/no cannot be a question id'),
    expect(( atom(Text) ; string(Text) ), N, 'question text must be an atom or a string'),
    expect(( Text \== yes, Text \== no ), N, 'rule/2 must hold the question text, not an answer').
duplicate(Ids, Dup) :- append(_, [Dup|Tail], Ids), memberchk(Dup, Tail), !.
validate_clauses(Clauses, Questions) :-
    forall(member(clause(N, Name, Body), Clauses),
           validate_clause(N, Name, Body, Questions, Clauses)).
validate_clause(N, Name, Body, Questions, Clauses) :-
    expect(atom(Name), N, 'diagnosis name must be an atom'),
    validate_body(N, Body, Questions, Clauses).
validate_body(_, true, _, _) :- !.
validate_body(_, fail, _, _) :- !.
validate_body(N, (A, B), Questions, Clauses) :- !,
    validate_body(N, A, Questions, Clauses), validate_body(N, B, Questions, Clauses).
validate_body(N, (A ; B), Questions, Clauses) :- !,
    validate_body(N, A, Questions, Clauses), validate_body(N, B, Questions, Clauses).
validate_body(N, rule(Id, Answer), Questions, _) :- !,
    expect(atom(Id), N, 'question id must be an atom'),
    expect(( Answer == yes ; Answer == no ), N, 'rule in a body must be rule(Id, yes) or rule(Id, no)'),
    expect(memberchk(term(_, rule(Id, _)), Questions), N, 'no question text for a rule used in a body').
validate_body(N, diagnosis(Name), _, Clauses) :- !,
    expect(atom(Name), N, 'diagnosis name must be an atom'),
    expect(memberchk(clause(_, Name, _), Clauses), N, 'undefined diagnosis used in a rule body').
validate_body(N, _, _, _) :- throw(rule_error(N, 'unsupported goal in a rule body')).
install(Questions, Clauses) :-
    forall(member(term(_, rule(Id, Text)), Questions), assertz(question_text(Id, Text))),
    forall(member(clause(_, Name, Body), Clauses), assertz(db_rule(Name, Body))).
%  Обратный вывод. prove/4 несёт объяснение в обратном порядке, поэтому при
%  откате объяснение откатывается вместе с ветвью вывода.
prove_any(Sess, Name, AccRev) :-
    db_rule(Name, _), prove(diagnosis(Name), ctx(Sess, 0, []), [], AccRev).
prove(diagnosis(Name), ctx(Sess, Depth, Visited), Acc0, Acc) :-
    !, max_depth(Max), Depth < Max, \+ memberchk(Name, Visited),
    db_rule(Name, Body), Depth1 is Depth + 1,
    prove(Body, ctx(Sess, Depth1, [Name|Visited]), Acc0, Acc1),
    add_expl(diagnosis(Name), Acc1, Acc).
prove((A, B), Ctx, Acc0, Acc) :-
    !, prove(A, Ctx, Acc0, Acc1), prove(B, Ctx, Acc1, Acc).
prove((A ; B), Ctx, Acc0, Acc) :-
    !, ( prove(A, Ctx, Acc0, Acc) ; prove(B, Ctx, Acc0, Acc) ).
prove(true, _, Acc, Acc) :- !.
prove(fail, _, _, _) :- !, fail.
prove(rule(Id, Expected), ctx(Sess, _, _), Acc0, Acc) :-
    !,
    (   sess_answer(Sess, Id, Got)
    ->  ( Got == Expected -> sess_num(Sess, Id, Number), add_expl(rule(Number), Acc0, Acc)
        ; fail )
    ;   ask_question(Sess, Id)                  % бросает need_question/1
    ).
add_expl(Step, Acc0, Acc) :- ( memberchk(Step, Acc0) -> Acc = Acc0 ; Acc = [Step|Acc0] ).
ask_question(Sess, Id) :-
    (   sess_num(Sess, Id, Number)
    ->  true
    ;   sess_count(Sess, Last), Number is Last + 1,
        retractall(sess_count(Sess, _)), assertz(sess_count(Sess, Number)),
        assertz(sess_num(Sess, Id, Number)), assertz(sess_asked(Sess, Number))
    ),
    retractall(sess_pending(Sess, _, _)), assertz(sess_pending(Sess, Number, Id)),
    throw(need_question(Id)).
run_proof(Sess, Outcome) :-
    catch(( prove_any(Sess, Name, AccRev), Outcome = result(Name, AccRev) ),
          need_question(Id), Outcome = ask(Id)).
%  Диалог с клиентом
serve_connection(Sock) :-
    thread_self(Sess),
    setup_call_cleanup(reset_session(Sess), session_loop(Sess, Sock, ""),
                       clear_session(Sess)).
session_loop(Sess, Sock, Buffer) :-
    (   read_line(Sock, Buffer, Line, Rest)
    ->  handle_line(Sess, Sock, Line), session_loop(Sess, Sock, Rest)
    ;   true
    ).
handle_line(Sess, Sock, Line) :-
    split_string(Line, " \t", " \t", Parts0), delete(Parts0, "", Parts),
    (   Parts == []
    ->  true                                  % пустая строка -- не команда
    ;   log_event(Sess, '>>', Line), dispatch(Sess, Sock, Parts)
    ).
dispatch(Sess, Sock, [Cmd0|Args]) :-
    to_upper_string(Cmd0, Cmd),
    (   Cmd == "START" -> start_consultation(Sess, Sock)
    ;   Cmd == "YES"   -> answer_question(Sess, Sock, yes, Args)
    ;   Cmd == "NO"    -> answer_question(Sess, Sock, no, Args)
    ;   Cmd == "WHY"   -> why(Sess, Sock)
    ;   Cmd == "QUIT"  -> send_line(Sess, Sock, "BYE"), throw(connection_done)
    ;   protocol_error(Sess, Sock, "unknown command", [])
    ).
%  Команда приходит строкой; сравниваем в верхнем регистре
to_upper_string(S0, S) :-
    (   string(S0) -> atom_string(A0, S0) ; atom(A0, S0) ),
    upcase_atom(A0, A), atom_string(A, S).
start_consultation(Sess, Sock) :-
    reset_session(Sess), assertz(sess_active(Sess)), continue_consultation(Sess, Sock).
continue_consultation(Sess, Sock) :-
    (   run_proof(Sess, Outcome)
    ->  handle_outcome(Outcome, Sess, Sock)
    ;   retractall(sess_active(Sess)), send_line(Sess, Sock, "UNKNOWN")
    ).
handle_outcome(ask(_), Sess, Sock) :- !,
    sess_pending(Sess, Number, Id), question_text(Id, Text),
    format(string(Line), "QUESTION ~w ~w", [Number, Text]),
    send_line(Sess, Sock, Line).
handle_outcome(result(Name, AccRev), Sess, Sock) :-
    reverse(AccRev, Expl), retractall(sess_expl(Sess, _)), assertz(sess_expl(Sess, Expl)),
    format(string(Text), "RESULT ~w", [Name]),
    retractall(sess_active(Sess)), send_line(Sess, Sock, Text).
answer_question(Sess, Sock, Answer, Args) :-
    (   Args = [IdArg]
    ->  (   parse_question_id(IdArg, Number) -> check_answer(Sess, Sock, Answer, Number)
        ;   protocol_error(Sess, Sock, "question id must be a number", []) )
    ;   protocol_error(Sess, Sock, "usage: YES <id> or NO <id>", [])
    ).
parse_question_id(Arg, Number) :-
    (   integer(Arg)
    ->  Number = Arg
    ;   string(Arg)
    ->  atom_string(A, Arg), atom_codes(A, Codes),
        catch(number_codes(Number, Codes), _, fail)
    ;   atom(Arg)
    ->  atom_codes(Arg, Codes),
        catch(number_codes(Number, Codes), _, fail)
    ;   fail
    ),
    integer(Number).
check_answer(Sess, Sock, Answer, Number) :-
    (   \+ sess_active(Sess)
    ->  protocol_error(Sess, Sock, "no active consultation; send START first", [])
    ;   sess_pending(Sess, Number, Id)
    ->  retractall(sess_pending(Sess, Number, _)),
        assertz(sess_answer(Sess, Id, Answer)), continue_consultation(Sess, Sock)
    ;   sess_pending(Sess, _, _)
    ->  format(atom(Msg), "unknown question id: ~w", [Number]),
        protocol_error(Sess, Sock, '~w', [Msg])
    ;   protocol_error(Sess, Sock, "no question is pending", [])
    ).
why(Sess, Sock) :-
    (   sess_expl(Sess, Expl0) -> Expl = Expl0
    ;   findall(rule(Number), sess_asked(Sess, Number), Expl)
    ),
    (   Expl == []
    ->  protocol_error(Sess, Sock, "no rules used yet", [])
    ;   findall(Atom, (member(Step, Expl), term_to_atom(Step, Atom)), Atoms),
        atomic_list_concat(Atoms, ' ', Text0), atom_string(Text0, Text),
        send_line(Sess, Sock, Text)
    ).
protocol_error(Sess, Sock, Format, Args) :-
    format(string(Msg), Format, Args), format(string(Line), "ERROR ~s", [Msg]),
    send_line(Sess, Sock, Line).
send_line(Sess, Sock, Text) :-
    format(string(Out), "~s~n", [Text]), catch(stream_send(Sock, Out), _, true),
    log_event(Sess, '<<', Text).
%  Потоки ввода-вывода сокета открываются один раз на соединение
:- dynamic client_stream/3.

client_streams(Sock, In, Out) :-
    (   client_stream(Sock, In0, Out0)
    ->  In = In0, Out = Out0
    ;   tcp_open_socket(Sock, In, Out),
        set_stream(In, encoding(utf8)),
        set_stream(Out, encoding(utf8)),
        assertz(client_stream(Sock, In, Out))
    ).

stream_send(Sock, Text) :-
    client_streams(Sock, _, Out), write(Out, Text), flush_output(Out).

stream_recv(Sock, Text) :-
    client_streams(Sock, In, _),
    read_line_to_string(In, Line),
    Line \== end_of_file,
    string_concat(Line, "\n", Text).

close_client(Sock) :-
    (   retract(client_stream(Sock, In, Out))
    ->  catch(close(In), _, true), catch(close(Out), _, true)
    ;   true
    ),
    catch(tcp_close_socket(Sock), _, true).
%  Сервер: приём соединений; каждый клиент обслуживается своим потоком
serve(Port) :-
    catch(( socket_create(Server, []), bind_server(Server, Port), tcp_listen(Server, 5) ),
          Error,
          ( print_message(error, Error),
            format(user_error, "expert: cannot listen on port ~w~n", [Port]), halt(1) )),
    format("expert: listening on port ~w~n", [Port]), flush_output, accept_loop(Server).
bind_server(Server, Port) :-
    ( catch(tcp_bind(Server, '0.0.0.0':Port), _, fail) -> true
    ; catch(tcp_bind(Server, Port), _, fail) ).
accept_loop(Server) :-
    tcp_accept(Server, Client, _Peer),
    catch(thread_create(serve_client(Client), _, [detached(true)]), Error,
          ( print_message(error, Error), catch(close_client(Client), _, true) )),
    accept_loop(Server).
serve_client(Client) :-
    setup_call_cleanup(true,
        catch(serve_connection(Client), Error,
              ( Error == connection_done -> true ; print_message(error, Error) )),
        catch(close_client(Client), _, true)).
read_line(Sock, Buffer, Line, Rest) :-
    (   sub_string(Buffer, Before, 1, _, "\n")
    ->  sub_string(Buffer, 0, Before, _, Line0), After is Before + 1,
        sub_string(Buffer, After, _, 0, Rest), strip_cr(Line0, Line)
    ;   recv_chunk(Sock, More), string_concat(Buffer, More, Buffer1),
        read_line(Sock, Buffer1, Line, Rest) ).
recv_chunk(Sock, Text) :-
    catch(stream_recv(Sock, Raw), _, fail), socket_text(Raw, Text), Text \== "".
socket_text(Raw, Text) :-
    ( string(Raw) -> Text = Raw ; is_list(Raw) -> string_codes(Text, Raw) ;
      atom(Raw) -> atom_string(Raw, Text) ; Text = "" ).
strip_cr(Line0, Line) :-
    ( sub_string(Line0, _, 1, 0, "\r") -> sub_string(Line0, 0, _, 1, Line) ; Line = Line0 ).
%  Состояние диалога и журнал
reset_session(Sess) :- clear_session(Sess), assertz(sess_count(Sess, 0)).
clear_session(Sess) :-
    retractall(sess_active(Sess)), retractall(sess_count(Sess, _)), retractall(sess_num(Sess, _, _)),
    retractall(sess_asked(Sess, _)), retractall(sess_answer(Sess, _, _)),
    retractall(sess_pending(Sess, _, _)), retractall(sess_expl(Sess, _)).
log_event(Sess, Direction, Text) :-
    timestamp(Stamp), catch(( append_log(Stamp, Sess, Direction, Text) -> true ; true ), _, true).
append_log(Stamp, Sess, Direction, Text) :-
    setup_call_cleanup(open('session.log', append, Out, [encoding(utf8)]),
                       format(Out, "~s ~w ~w: ~s~n", [Stamp, Sess, Direction, Text]),
                       close(Out)).
timestamp(Stamp) :-
    get_time(Now),
    ( catch(format_time(string(Stamp), "%Y-%m-%d %H:%M:%S", Now), _, fail) -> true ; Stamp = "-" ).