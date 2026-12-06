%% Test-only observations and snapshot failure injection for shelf 1.0.1.
%% The caller owns suspension/resumption and cleanup of the snapshot blocker.
-module(document_store_test_support_ffi).
-export([block_snapshot/1, unblock_snapshot/1, protected/1,
         pending_put/1, pending_put_count/1]).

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
    pending_put_count(Owner) > 0.

%% A point-in-time count, not a delivery barrier. The caller must suspend the
%% owner when asserting that a timed-out public write was dispatched only once.
%% A dead owner has no pending messages. Invalid arguments remain failures.
-spec pending_put_count(pid()) -> non_neg_integer().
pending_put_count(Owner) ->
    case erlang:process_info(Owner, messages) of
        undefined -> 0;
        {messages, Messages} ->
            lists:foldl(
                fun
                    ({_Tag, {put, _Topic, _Key, _Value, _Reply}}, Count) ->
                        Count + 1;
                    (_, Count) -> Count
                end,
                0,
                Messages
            )
    end.
