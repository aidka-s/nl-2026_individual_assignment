%%  Пример базы правил для сервера expert.pl.
%%
%%  rule(Id, 'текст вопроса')      -- вопрос, который сервер задаст клиенту;
%%  diagnosis(Заключение) :- Тело. -- правило обратного вывода.
%%  Тело: rule(Id, yes), rule(Id, no), diagnosis(Имя), (A, B), (A ; B), true, fail.

rule(power,    'Включён ли блок питания?').
rule(no_light, 'Горит ли индикатор на корпусе?').
rule(psu,      'Слышен ли писк блока питания?').
rule(socket,   'Работает ли розетка?').
rule(cable,    'Плотно ли вставлен кабель питания?').

%  Заключение из примера постановки: питание есть, индикатор не горит.
diagnosis(no_power)   :- rule(power, yes), rule(no_light, no).

%  Вложенный вывод: сначала доказываем weak_power, затем спрашиваем про писк.
diagnosis(psu_fault)  :- diagnosis(weak_power), rule(psu, yes).
diagnosis(weak_power) :- rule(power, yes), rule(no_light, yes).

%  Питания нет: проверяем розетку и кабель.
diagnosis(bad_socket) :- rule(power, no), rule(socket, no).
diagnosis(bad_cable)  :- rule(power, no), rule(cable, no).