%% Test-only normalization for known VM observations. No resource ownership is
%% transferred and no exceptions are hidden; disappearing resources are absent.
-module(runtime_test_support_ffi).
-export([monitors/1, monitored_processes/1, monitors_process/2,
         messages/0, message_count_for/1,
         registered_name/1,
         ets_owner/1, table_alive/1, file_alive/1,
         with_environment/3, environment_present/1, environment_equals/2,
         unique_environment_name/0, try_setenv/2,
         native_environment_value/1, native_environment_launcher/1,
         halt_on_stdin_eof/0]).

-type ets_table() :: ets:tid() | atom().
-type observed_monitor() :: {atom(), term()}.

-spec monitors(pid()) -> {ok, [observed_monitor()]} | {error, nil}.
monitors(Pid) ->
    case erlang:process_info(Pid, monitors) of
        undefined -> {error, nil};
        {monitors, Entries} -> {ok, Entries}
    end.

-spec monitored_processes(pid()) -> {ok, [pid()]} | {error, nil}.
monitored_processes(Pid) ->
    case monitors(Pid) of
        {error, nil} -> {error, nil};
        {ok, Entries} ->
            {ok, [Target || {process, Target} <- Entries, is_pid(Target)]}
    end.

-spec monitors_process(observed_monitor(), pid()) -> boolean().
monitors_process({process, Pid}, Pid) -> true;
monitors_process(_OtherMonitor, _Pid) -> false.

-spec messages() -> [term()].
messages() ->
    {messages, Messages} = erlang:process_info(self(), messages),
    Messages.

-spec message_count_for(pid()) -> {ok, non_neg_integer()} | {error, nil}.
message_count_for(Pid) ->
    case erlang:process_info(Pid, message_queue_len) of
        undefined -> {error, nil};
        {message_queue_len, Count} -> {ok, Count}
    end.

-spec registered_name(pid()) -> {ok, atom()} | {error, nil}.
registered_name(Pid) ->
    case erlang:process_info(Pid, registered_name) of
        undefined -> {error, nil};
        [] -> {error, nil};
        {registered_name, Name} when is_atom(Name) -> {ok, Name}
    end.

-spec ets_owner(ets_table()) -> {ok, pid()} | {error, nil}.
ets_owner(Table) ->
    case ets:info(Table, owner) of
        undefined -> {error, nil};
        Owner when is_pid(Owner) -> {ok, Owner}
    end.

-spec table_alive(ets_table()) -> boolean().
table_alive(Table) ->
    ets:info(Table, size) =/= undefined.

-spec file_alive(atom()) -> boolean().
file_alive(Name) ->
    dets:info(Name, type) =/= undefined.

%% Test-only scope, not a synchronization mechanism. The caller must prevent
%% concurrent access to this key and must not kill the scope's process.
%% Keep the decoded OS list so restoration preserves presence and Unicode text.
%% This cannot restore malformed native bytes hidden by OTP's byte fallback.
%% after runs on normal return and exceptions, but cannot handle an exit:kill
%% signal or VM shutdown. No child processes or other resources are created.
-spec with_environment(binary(), none | {some, binary()}, fun(() -> A)) -> A.
with_environment(Name, Value, Run) ->
    NameChars = unicode:characters_to_list(Name, utf8),
    Original = os:getenv(NameChars),
    try
        case Value of
            none -> true = os:unsetenv(NameChars);
            {some, Text} -> nil = floodgate_ffi:setenv(Name, Text)
        end,
        Run()
    after
        case Original of
            false -> true = os:unsetenv(NameChars);
            TextValue -> true = os:putenv(NameChars, TextValue)
        end
    end.

-spec environment_present(binary()) -> boolean().
environment_present(Name) ->
    os:getenv(unicode:characters_to_list(Name, utf8)) =/= false.

%% Independent OS observation: a roundtrip through two faulty byte conversions
%% can otherwise pass while the stored Unicode name and value are both wrong.
-spec environment_equals(binary(), binary()) -> boolean().
environment_equals(Name, Value) ->
    os:getenv(unicode:characters_to_list(Name, utf8)) =:=
        unicode:characters_to_list(Value, utf8).

-spec unique_environment_name() -> binary().
unique_environment_name() ->
    Suffix = integer_to_binary(erlang:unique_integer([positive, monotonic])),
    <<"FLOODGATE_ENV_TEST_", Suffix/binary>>.

%% Invalid byte sequences are deliberate boundary inputs, not Gleam Strings.
%% Only the specified setter input error is converted; other defects propagate.
-spec try_setenv(binary(), binary()) -> {ok, nil} | {error, nil}.
try_setenv(Name, Value) ->
    try floodgate_ffi:setenv(Name, Value) of
        nil -> {ok, nil}
    catch
        error:badarg -> {error, nil}
    end.

%% OTP 28 port env uses erts_osenv_put_term, which encodes lists according to
%% the launching VM's filename encoding. [255] in a UTF-8 VM is NOT raw FF.
%% Use a Latin-1 launcher VM, then pass native byte lists to a UTF-8 probe VM.
%% No os:putenv in the host VM, shell, NIF, or production subprocess is needed.
-spec native_environment_value(binary()) -> {ok, binary()} | {error, binary()}.
native_environment_value(Value) ->
    case os:type() of
        {unix, _} ->
            Eval = lists:flatten(io_lib:format(
                "runtime_test_support_ffi:native_environment_launcher(~w).",
                [binary_to_list(Value)])),
            run_environment_vm("+fnl", [], Eval, 15000);
        _ -> {error, <<"Native byte environment probe requires Unix">>}
    end.

%% Called only in the isolated Latin-1 launcher. Closing its owner's port
%% supplies EOF, which terminates this VM and closes its nested probe port.
-spec native_environment_launcher([byte()]) -> no_return().
native_environment_launcher(Bytes) ->
    halt_on_stdin_eof(),
    latin1 = file:native_name_encoding(),
    Eval = "runtime_test_support_ffi:halt_on_stdin_eof(),"
           "utf8 = file:native_name_encoding(),"
           "io:setopts(standard_io, [{encoding, utf8}]),"
           "io:put_chars(environment_test:native_environment_probe()),"
           "erlang:halt(0).",
    case run_environment_vm("+fnu", [{"FLOODGATE_NATIVE_ENV_TEST", Bytes}],
                            Eval, 10000) of
        {ok, Output} ->
            io:setopts(standard_io, [{encoding, utf8}]),
            io:put_chars(Output),
            erlang:halt(0);
        {error, Output} ->
            io:format("Native environment probe failed: ~w", [Output]),
            erlang:halt(1)
    end.

%% The probe has no other stdin protocol. EOF is its shutdown signal, including
%% when a timeout or caller exit closes the owning port. Do not alter trap_exit
%% in the test runner. The watcher lives only in the disposable child VM.
-spec halt_on_stdin_eof() -> nil.
halt_on_stdin_eof() ->
    spawn(fun() ->
        eof = io:get_line(standard_io, ""),
        erlang:halt(1)
    end),
    nil.

run_environment_vm(Encoding, Environment, Eval, Timeout) ->
    Erl = filename:join([code:root_dir(), "bin", "erl"]),
    Args = [Encoding, "+S", "1:1", "-noshell",
            "-pa"] ++ code:get_path() ++ ["-eval", Eval],
    Port = open_port({spawn_executable, Erl},
                     [binary, exit_status, use_stdio, stderr_to_stdout,
                      {args, Args}, {env, Environment}]),
    %% Keep the owner link: caller death closes the port and supplies child
    %% stdin EOF. Abnormal port exits remain process failures, not defaults.
    Monitor = erlang:monitor(port, Port),
    Deadline = erlang:monotonic_time(millisecond) + Timeout,
    try
        environment_vm_output(Port, Monitor, Deadline, [], 0)
    after
        close_environment_port(Port, Monitor)
    end.

environment_vm_output(Port, Monitor, Deadline, Chunks, Size) ->
    Remaining = max(0, Deadline - erlang:monotonic_time(millisecond)),
    receive
        {Port, {data, Data}} when Size + byte_size(Data) =< 65536 ->
            environment_vm_output(Port, Monitor, Deadline,
                                  [Data | Chunks], Size + byte_size(Data));
        {Port, {data, _}} -> {error, <<"Child output exceeded 64 KiB">>};
        {Port, {exit_status, Status}} ->
            Output = iolist_to_binary(lists:reverse(Chunks)),
            case Status of
                0 -> {ok, Output};
                _ -> {error, iolist_to_binary(
                    [<<"Child exit ">>, integer_to_binary(Status), <<": ">>, Output])}
            end;
        {'DOWN', Monitor, port, Port, Reason} ->
            erlang:error({environment_probe_port_down, Reason});
        {'EXIT', Port, Reason} when Reason =/= normal ->
            erlang:error({environment_probe_port_down, Reason})
    after Remaining ->
        {error, <<"Native environment probe timed out">>}
    end.

close_environment_port(Port, Monitor) ->
    erlang:demonitor(Monitor, [flush]),
    %% A fresh monitor also works if the receive loop consumed the original
    %% DOWN. Its final DOWN orders port messages before the mailbox flush.
    Closing = erlang:monitor(port, Port),
    %% A normal child exit can close the port before this cleanup runs.
    try erlang:port_close(Port)
    catch error:badarg -> ok
    end,
    receive
        {'DOWN', Closing, port, Port, _} -> flush_environment_port(Port)
    after 1000 ->
        erlang:demonitor(Closing, [flush]),
        erlang:error(environment_probe_cleanup_timeout)
    end.

flush_environment_port(Port) ->
    receive
        {Port, _} -> flush_environment_port(Port);
        {'EXIT', Port, _} -> flush_environment_port(Port)
    after 0 -> ok
    end.
