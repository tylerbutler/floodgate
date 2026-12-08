-module(floodgate_oauth_state_ffi).
-export([expiry_new/0, expiry_insert/2, expiry_delete/2, expiry_first/1]).

expiry_new() ->
  gb_trees:empty().

expiry_insert(Tree, Key) ->
  gb_trees:enter(Key, nil, Tree).

expiry_delete(Tree, Key) ->
  gb_trees:delete_any(Key, Tree).

expiry_first(Tree) ->
  case gb_trees:is_empty(Tree) of
    true ->
      {error, nil};
    false ->
      {Key, nil} = gb_trees:smallest(Tree),
      {ok, Key}
  end.
