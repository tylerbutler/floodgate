%% Test-only normalization for known VM observations. No resource ownership is
%% transferred and no exceptions are hidden; disappearing resources are absent.
-module(runtime_test_support_ffi).
-export([monitors/1, monitors_process/2, messages/0, registered_name/1,
         ets_owner/1, table_alive/1, file_alive/1]).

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
