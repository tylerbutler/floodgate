%% Test-only normalization for known VM observations. No resource ownership is
%% transferred and no exceptions are hidden; disappearing resources are absent.
-module(runtime_test_support_ffi).
-export([monitors/1, monitors_process/2, messages/0, registered_name/1,
         ets_owner/1, table_alive/1, file_alive/1,
         with_environment/3, environment_present/1, environment_equals/2,
         unique_environment_name/0, try_setenv/2]).

-type ets_table() :: ets:tid() | atom().
-type observed_monitor() :: {atom(), term()}.

-spec monitors(pid()) -> {ok, [observed_monitor()]} | {error, nil}.
monitors(Pid) ->
    case erlang:process_info(Pid, monitors) of
        undefined -> {error, nil};
        {monitors, Entries} -> {ok, Entries}
    end.

-spec monitors_process(observed_monitor(), pid()) -> boolean().
monitors_process({process, Pid}, Pid) -> true;
monitors_process(_OtherMonitor, _Pid) -> false.

-spec messages() -> [term()].
messages() ->
    {messages, Messages} = erlang:process_info(self(), messages),
    Messages.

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
%% Keep the raw OS list so restoration preserves presence and exact contents.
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
