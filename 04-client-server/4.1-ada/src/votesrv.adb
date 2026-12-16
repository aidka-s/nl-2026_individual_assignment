--  votesrv — TCP-сервер голосования (Ada 2012, стандартная библиотека GNAT).
--  Одно соединение — одна задача пула; голоса, счётчики и журнал находятся
--  под защищёнными объектами (protected type), ручных мьютексов нет.
with Ada.Text_IO;              use Ada.Text_IO;
with Ada.Command_Line;         use Ada.Command_Line;
with Ada.Streams;              use Ada.Streams;
with Ada.Calendar;             use Ada.Calendar;
with Ada.Calendar.Formatting;
with Ada.Exceptions;
with Ada.Strings.Unbounded;    use Ada.Strings.Unbounded;
with GNAT.Sockets;             use GNAT.Sockets;

procedure Votesrv is
   Max_Clients  : constant := 32;      --  предел одновременных соединений
   Max_Variants : constant := 16;      --  различных вариантов в TALLY
   Max_Voters   : constant := 4096;    --  различных идентификаторов
   Max_Field    : constant := 32;      --  длина id и варианта
   Max_Line     : constant := 1024;
   Max_Reply    : constant := 1024;
   Admin_Token  : constant String := "ADMIN";
   LF           : constant Character := ASCII.LF;

   function Img (N : Natural) return String is
      S : constant String := Natural'Image (N);
   begin
      return S (S'First + 1 .. S'Last);       --  без ведущего пробела
   end Img;

   function Stamp return String is
     (Ada.Calendar.Formatting.Image (Clock));

   --  "<порт>": только цифры, значение 1 .. 65535.
   function Parse_Port (S : String; Number : out Natural) return Boolean is
   begin
      Number := 0;
      if S'Length = 0 or else S'Length > 5 then
         return False;
      end if;
      for I in S'Range loop
         if S (I) not in '0' .. '9' then
            return False;
         end if;
         Number := Number * 10 + Character'Pos (S (I)) - Character'Pos ('0');
      end loop;
      return Number in 1 .. 65535;
   exception
      when Constraint_Error =>                --  переполнение при разборе
         return False;
   end Parse_Port;

   --  Следующее слово строки; пробелы-разделители пропускаются.
   function Next_Token (Line : String; Pos : in out Natural) return String is
      Start : Natural;
   begin
      while Pos <= Line'Last and then Line (Pos) = ' ' loop
         Pos := Pos + 1;
      end loop;
      Start := Pos;
      while Pos <= Line'Last and then Line (Pos) /= ' ' loop
         Pos := Pos + 1;
      end loop;
      return Line (Start .. Pos - 1);
   end Next_Token;

   ----------------------------------------------------------------------
   --  Состояние голосования; обращения сериализует защищённый объект.
   ----------------------------------------------------------------------
   type Outcome_Kind is (Recorded, Duplicate, Bad, Full);
   type Name_Array  is array (Positive range <>) of Unbounded_String;
   type Count_Array is array (Positive range <>) of Natural;

   protected type Votes_Store is
      procedure Vote (Id, Var_Name : String;
                      Number : out Natural; Outcome : out Outcome_Kind);
      procedure Tally (Buffer : out String; Last : out Natural);
      procedure Reset (Token : String; Done : out Boolean);
   private
      Ids    : Name_Array (1 .. Max_Voters);
      Names  : Name_Array (1 .. Max_Variants);
      Counts : Count_Array (1 .. Max_Variants) := (others => 0);
      Voters, Variants, Total : Natural := 0;
   end Votes_Store;

   protected body Votes_Store is

      procedure Vote (Id, Var_Name : String;
                      Number : out Natural; Outcome : out Outcome_Kind)
      is
         Slot : Natural := 0;
      begin
         Number := 0;
         if Id'Length = 0 or else Var_Name'Length = 0
           or else Id'Length > Max_Field or else Var_Name'Length > Max_Field
         then
            Outcome := Bad;
            return;
         end if;
         for I in 1 .. Voters loop             --  повторный голос?
            if To_String (Ids (I)) = Id then
               Outcome := Duplicate;
               return;
            end if;
         end loop;
         if Voters = Max_Voters then
            Outcome := Full;
            return;
         end if;
         for I in 1 .. Variants loop           --  вариант уже встречался?
            if To_String (Names (I)) = Var_Name then
               Slot := I;
            end if;
         end loop;
         if Slot = 0 then
            if Variants = Max_Variants then
               Outcome := Full;
               return;
            end if;
            Variants := Variants + 1;
            Slot := Variants;
            Names (Slot) := To_Unbounded_String (Var_Name);
         end if;
         Counts (Slot) := Counts (Slot) + 1;
         Total := Total + 1;
         Voters := Voters + 1;
         Ids (Voters) := To_Unbounded_String (Id);
         Number := Total;                      --  сквозной номер голоса
         Outcome := Recorded;
      end Vote;

      procedure Tally (Buffer : out String; Last : out Natural) is
         Pos : Natural := Buffer'First;
         procedure Add (S : String) is
         begin
            Buffer (Pos .. Pos + S'Length - 1) := S;
            Pos := Pos + S'Length;
         end Add;
      begin
         for I in 1 .. Variants loop
            if I > 1 then
               Add (" ");
            end if;
            Add (To_String (Names (I)) & " " & Img (Counts (I)));
         end loop;
         if Variants > 0 then
            Add (" ");
         end if;
         Add ("TOTAL " & Img (Total));
         Last := Pos - 1;
      end Tally;

      procedure Reset (Token : String; Done : out Boolean) is
      begin
         Done := Token = Admin_Token;
         if Done then
            Voters := 0;
            Variants := 0;
            Total := 0;
            Counts := (others => 0);
         end if;
      end Reset;

   end Votes_Store;

   --  Журнал: файл открыт на дозапись, доступ сериализован.
   protected type Log_Writer is
      procedure Open_File (Path : String; Ok : out Boolean);
      procedure Note (Line : String);
   private
      Handle : File_Type;
      Ready  : Boolean := False;
   end Log_Writer;

   protected body Log_Writer is

      procedure Open_File (Path : String; Ok : out Boolean) is
      begin
         Ok := False;
         begin
            Open (Handle, Append_File, Path);
         exception
            when Name_Error =>                 --  файла ещё нет — создаём
               Create (Handle, Out_File, Path);
         end;
         Ready := True;
         Ok := True;
      exception
         when others =>
            Ready := False;
      end Open_File;

      procedure Note (Line : String) is
      begin
         if Ready then
            Put_Line (Handle, Line);
            Flush (Handle);
         end if;
      exception
         when others =>
            Ready := False;
      end Note;

   end Log_Writer;

   --  Очередь принятых сокетов: её ёмкость ограничивает число соединений.
   type Socket_Array is array (Positive range <>) of Socket_Type;

   protected type Connection_Queue is
      entry Put (Client : Socket_Type);
      entry Get (Client : out Socket_Type);
   private
      Clients : Socket_Array (1 .. Max_Clients);
      Head    : Positive := 1;
      Tail    : Positive := 1;
      Count   : Natural := 0;
   end Connection_Queue;

   protected body Connection_Queue is
      entry Put (Client : Socket_Type) when Count < Max_Clients is
      begin
         Clients (Tail) := Client;
         Tail := Tail mod Max_Clients + 1;
         Count := Count + 1;
      end Put;

      entry Get (Client : out Socket_Type) when Count > 0 is
      begin
         Client := Clients (Head);
         Head := Head mod Max_Clients + 1;
         Count := Count - 1;
      end Get;
   end Connection_Queue;

   Votes   : Votes_Store;
   Log     : Log_Writer;
   Pending : Connection_Queue;

   --  Ответ одной строкой; False — соединение потеряно.
   function Send_Line (Client : Socket_Type; Text : String) return Boolean is
      Data : Stream_Element_Array (1 .. Stream_Element_Offset (Text'Length + 1));
      Last : Stream_Element_Offset;
      From : Stream_Element_Offset := Data'First;
   begin
      for I in Text'Range loop
         Data (Stream_Element_Offset (I - Text'First + 1)) :=
           Stream_Element (Character'Pos (Text (I)));
      end loop;
      Data (Data'Last) := 10;                  --  LF
      while From <= Data'Last loop
         Send_Socket (Client, Data (From .. Data'Last), Last);
         exit when Last < From;
         From := Last + 1;
      end loop;
      return True;
   exception
      when others =>
         return False;
   end Send_Line;

   --  Разбор одной команды; "BYE" означает завершение соединения.
   function Command_Reply (Line : String) return String is
      Pos : Natural := Line'First;
      Cmd : constant String := Next_Token (Line, Pos);
   begin
      if Cmd = "VOTE" then
         declare
            Id       : constant String := Next_Token (Line, Pos);
            Var_Name : constant String := Next_Token (Line, Pos);
            Extra    : constant String := Next_Token (Line, Pos);
            Number   : Natural;
            Outcome  : Outcome_Kind;
         begin
            if Id'Length = 0 or else Var_Name'Length = 0
              or else Extra'Length > 0
            then
               return "ERR expected VOTE <id> <variant>";
            elsif Id'Length > Max_Field then
               return "ERR id too long";
            elsif Var_Name'Length > Max_Field then
               return "ERR variant too long";
            end if;
            Votes.Vote (Id, Var_Name, Number, Outcome);
            case Outcome is
               when Recorded  => return "OK " & Img (Number);
               when Duplicate => return "ERR duplicate vote";
               when Full      => return "ERR server full";
               when Bad       => return "ERR bad vote";
            end case;
         end;
      elsif Cmd = "TALLY" then
         declare
            Extra : constant String := Next_Token (Line, Pos);
            Buf   : String (1 .. Max_Reply);
            Last  : Natural;
         begin
            if Extra'Length > 0 then
               return "ERR expected TALLY";
            end if;
            Votes.Tally (Buf, Last);
            return Buf (1 .. Last);
         end;
      elsif Cmd = "RESET" then
         declare
            Token : constant String := Next_Token (Line, Pos);
            Extra : constant String := Next_Token (Line, Pos);
            Done  : Boolean;
         begin
            if Token'Length = 0 or else Extra'Length > 0 then
               return "ERR expected RESET <token>";
            end if;
            Votes.Reset (Token, Done);
            return (if Done then "OK" else "ERR bad reset token");
         end;
      elsif Cmd = "QUIT" then
         return "BYE";
      else
         return "ERR unknown command";
      end if;
   end Command_Reply;

   --  Обслуживание одного соединения до QUIT или разрыва.
   procedure Handle_Connection (Client : Socket_Type) is
      Peer      : constant String := Image (Get_Peer_Name (Client));
      Buffer    : Stream_Element_Array (1 .. 1024);
      Last      : Stream_Element_Offset;
      Line      : String (1 .. Max_Line) := (others => ' ');
      Line_Len  : Natural := 0;
      Skip_Line : Boolean := False;
      Ch        : Character;
   begin
      Put_Line ("connect: " & Peer);
      Log.Note (Stamp & " " & Peer & " | connect");
      Connection :
      loop
         begin
            Receive_Socket (Client, Buffer, Last);
         exception
            when others =>
               exit Connection;
         end;
         exit Connection when Last < Buffer'First;
         Scan :
         for I in Buffer'First .. Last loop
            Ch := Character'Val (Natural (Buffer (I)));
            if Skip_Line then
               Skip_Line := Ch /= LF;
            elsif Ch = LF then
               declare
                  Reply : constant String :=
                    Command_Reply (Line (1 .. Line_Len));
               begin
                  Log.Note (Stamp & " " & Peer & " | " & Line (1 .. Line_Len)
                            & " -> " & Reply);
                  if not Send_Line (Client, Reply) then
                     exit Connection;
                  end if;
                  Line_Len := 0;
                  exit Connection when Reply = "BYE";
               end;
            elsif Ch /= ASCII.CR then
               if Line_Len = Max_Line then    --  строка длиннее буфера
                  if not Send_Line (Client, "ERR line too long") then
                     exit Connection;
                  end if;
                  Log.Note (Stamp & " " & Peer & " | <line too long>");
                  Line_Len := 0;
                  Skip_Line := True;
               else
                  Line_Len := Line_Len + 1;
                  Line (Line_Len) := Ch;
               end if;
            end if;
         end loop Scan;
      end loop Connection;
      Close_Socket (Client);
      Log.Note (Stamp & " " & Peer & " | disconnect");
      Put_Line ("disconnect: " & Peer);
   exception
      when others =>
         begin
            Close_Socket (Client);
         exception
            when others =>
               null;
         end;
   end Handle_Connection;

   --  Задача-обработчик: берёт соединение из очереди и обслуживает его.
   task type Handler;

   task body Handler is
      Client : Socket_Type;
   begin
      loop
         Pending.Get (Client);
         begin
            Handle_Connection (Client);
         exception
            when E : others =>
               Put_Line (Standard_Error,
                         "handler: " & Ada.Exceptions.Exception_Message (E));
         end;
      end loop;
   end Handler;

   Port_Number : Natural;
   Log_Ok      : Boolean;
   Usage_Error : exception;

begin
   begin                                --  аргументы командной строки
      if Argument_Count /= 2 then
         raise Usage_Error;
      end if;
      if not Parse_Port (Argument (1), Port_Number) then
         Put_Line (Standard_Error,
                   "votesrv: invalid port '" & Argument (1) & "'");
         raise Usage_Error;
      end if;
      Log.Open_File (Argument (2), Log_Ok);
      if not Log_Ok then
         Put_Line (Standard_Error,
                   "votesrv: cannot open log file '" & Argument (2) & "'");
         raise Usage_Error;
      end if;
   exception
      when Usage_Error =>
         Put_Line (Standard_Error, "usage: votesrv <port> <log file>");
         Set_Exit_Status (Failure);
         return;
   end;

   declare
      Workers : array (1 .. Max_Clients) of Handler;
      Server  : Socket_Type;
      Client  : Socket_Type;
      Peer    : Sock_Addr_Type;
   begin
      Create_Socket (Server, Family_Inet, Socket_Stream);
      Set_Socket_Option (Server, Socket_Level, (Reuse_Address, True));
      Bind_Socket (Server, (Family => Family_Inet,
                            Addr   => Inet_Addr ("0.0.0.0"),
                            Port   => Port_Type (Port_Number)));
      Listen_Socket (Server);
      Put_Line ("votesrv: listening on port " & Img (Port_Number));
      Log.Note (Stamp & " | server started on port " & Img (Port_Number));
      loop
         begin
            Accept_Socket (Server, Client, Peer);
         exception
            when E : Socket_Error =>
               Put_Line (Standard_Error,
                         "accept: " & Ada.Exceptions.Exception_Message (E));
               exit;
         end;
         Pending.Put (Client);
      end loop;
   end;

exception
   when E : others =>
      Put_Line (Standard_Error, "votesrv: "
                & Ada.Exceptions.Exception_Name (E) & ": "
                & Ada.Exceptions.Exception_Message (E));
      Set_Exit_Status (Failure);
end Votesrv;