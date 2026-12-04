%% Test-only DETS observations and an isolated file-process crash.
%% No atoms are created, ETS is never changed, and exceptions are not caught.
-module(shared_store_test_support_ffi).
-export([crash_file/1, files_closed/1, tables_protected/1, file_processes/1]).

-spec crash_file(binary()) -> {ok, nil} | {error, nil}.
crash_file(Path) ->
    Target = absolute_path(Path),
    Matches = [Table || Table <- dets:all(),
                        table_path(Table) =:= Target],
    case Matches of
        [Table] ->
            %% OTP's DETS "owner" is the file process, not its opener. The
            %% DETS server traps its exit and removes the table's registry
            %% entry without terminating the shared store owner or its ETS.
            case dets:info(Table, owner) of
                undefined -> {error, nil};
                Pid when is_pid(Pid) -> crash_and_wait(Pid, Target)
            end;
        _MissingOrAmbiguous ->
            {error, nil}
    end.

crash_and_wait(Pid, Target) ->
    Deadline = erlang:monotonic_time(millisecond) + 5000,
    Monitor = erlang:monitor(process, Pid),
    try
        true = erlang:exit(Pid, kill),
        receive
            {'DOWN', Monitor, process, Pid, _Reason} ->
                await_file_closed(Target, Deadline)
        after 5000 ->
            {error, nil}
        end
    after
        erlang:demonitor(Monitor, [flush])
    end.

await_file_closed(Target, Deadline) ->
    %% A DOWN can arrive before dets_server processes its EXIT notification.
    %% Check the exact filename again; never reopen it to check its state.
    case lists:any(fun(Table) -> table_path(Table) =:= Target end, dets:all()) of
        false -> {ok, nil};
        true ->
            Remaining = Deadline - erlang:monotonic_time(millisecond),
            case Remaining > 0 of
                false -> {error, nil};
                true ->
                    receive after min(10, Remaining) -> ok end,
                    await_file_closed(Target, Deadline)
            end
    end.

-spec files_closed(binary()) -> boolean().
files_closed(Directory) ->
    directory_tables(Directory) =:= [].

%% Private on the Gleam side. Capture before owner death: dets:all/0 can stop
%% listing a file while its DETS process is still flushing and closing it.
-spec file_processes(binary()) -> [pid()].
file_processes(Directory) ->
    lists:filtermap(
        fun(Table) ->
            %% DETS "owner" is its file process, not the process that opened it.
            case dets:info(Table, owner) of
                undefined -> false;
                Pid when is_pid(Pid) -> {true, Pid}
            end
        end,
        directory_tables(Directory)
    ).

-spec tables_protected(atom()) -> boolean().
tables_protected(Name) ->
    %% Use the existing published-table registry, not the actor mailbox.
    case floodgate_shelf_ffi:lookup_tables(Name) of
        {error, nil} -> false;
        {ok, {tables, Refs, RefsIndex, Tenants, AdminUsers, AdminSessions}} ->
            set_protected(Refs) andalso
            bag_protected(RefsIndex) andalso
            set_protected(Tenants) andalso
            set_protected(AdminUsers) andalso
            set_protected(AdminSessions)
    end.

%% shelf v1.0.1 PSet/PBag: constructor, ETS, DETS, guardian, mode, decoder.
%% Keep this representation check here, never in a typed identity conversion.
set_protected({p_set, Ets, _Dets, _Guardian, _Mode, _Decoder}) ->
    ets:info(Ets, protection) =:= protected.

bag_protected({p_bag, Ets, _Dets, _Guardian, _Mode, _Decoder}) ->
    ets:info(Ets, protection) =:= protected.

directory_tables(Directory) ->
    Prefix = filename:split(absolute_path(Directory)),
    lists:filter(
        fun(Table) ->
            case table_path(Table) of
                undefined -> false;
                Path -> lists:prefix(Prefix, filename:split(Path))
            end
        end,
        dets:all()
    ).

table_path(Table) ->
    case dets:info(Table, filename) of
        undefined -> undefined;
        Path -> absolute_path(Path)
    end.

absolute_path(Path) ->
    filename:absname(unicode:characters_to_list(Path)).
