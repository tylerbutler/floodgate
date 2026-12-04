%% Test-only observations and snapshot failure injection for shelf 1.0.1.
%% The caller owns suspension/resumption and cleanup of the snapshot blocker.
-module(document_store_test_support_ffi).
-export([block_snapshot/1, unblock_snapshot/1, protected/1, pending_put/1]).

%% Pinned shelf representation, also checked by shared_store_test_support_ffi.
-type p_set() :: {p_set, ets:tid(), term(), pid(), term(), term()}.

-spec block_snapshot(binary()) -> nil.
block_snapshot(Path) ->
    ok = file:make_dir(<<Path/binary, ".tmp">>),
    nil.

-spec unblock_snapshot(binary()) -> nil.
unblock_snapshot(Path) ->
    ok = file:del_dir(<<Path/binary, ".tmp">>),
    nil.

-spec protected(p_set()) -> boolean().
protected({p_set, Ets, _Dets, _Guardian, _Mode, _Decoder}) ->
    Owner = ets:info(Ets, owner),
    ets:info(Ets, protection) =:= protected andalso
        is_pid(Owner) andalso Owner =/= self().

%% gleam_erlang 1.3.0 process.send wraps messages in {Tag, Message}; named
%% subjects use their name as Tag, so it need not be an Erlang reference.
%% Observe only: do not consume messages or change the owner's lifecycle.
-spec pending_put(pid()) -> boolean().
pending_put(Owner) ->
    case erlang:process_info(Owner, messages) of
        undefined -> false;
        {messages, Messages} ->
            lists:any(
                fun
                    ({_Tag, {put, _Topic, _Key, _Value, _Reply}}) -> true;
                    (_) -> false
                end,
                Messages
            )
    end.
