-module(floodgate_shelf_ffi).
-export([ensure_dir/1, file_exists/1, log_open_failure/2, log_close_failure/2, publish_tables/2, lookup_tables/1]).

%% Ensure a directory exists (mkdir -p semantics). filelib:ensure_dir/1 creates
%% all parent directories of the given path, so join a sentinel child to make
%% the whole `Dir` chain exist.
ensure_dir(Dir) ->
  case filelib:ensure_dir(filename:join(Dir, "shelf")) of
    ok -> {ok, nil};
    {error, Reason} ->
      {error, unicode:characters_to_binary(file:format_error(Reason))}
  end.

%% Whether a document's DETS file is already on disk. Used to answer "does this
%% document exist" without opening it — see floodgate/document_store:exists, which is
%% reachable from unauthenticated REST paths.
file_exists(Path) ->
  case file:read_file_info(Path) of
    {ok, Info} when element(3, Info) =:= regular -> {ok, true};
    {ok, _Info} -> {error, nil};
    {error, enoent} -> {ok, false};
    {error, _Reason} -> {error, nil}
  end.

%% Log document table acquisition failures; the caller also returns an error.
%% Hex-encoded paths cannot escape the data directory.
log_open_failure(Topic, Path) ->
  logger:warning("floodgate: could not open document table for ~ts at ~ts", [Topic, Path]),
  nil.

%% Preserve the actual shelf error term when a document table cannot close.
log_close_failure(Topic, Error) ->
  logger:error("floodgate: could not close document table for ~ts: ~tp", [Topic, Error]),
  nil.

publish_tables(Name, Tables) ->
  case ets:whereis(Name) of
    undefined ->
      ets:new(Name, [named_table, set, public, {read_concurrency, true}]);
    _ ->
      ok
  end,
  ets:insert(Name, {tables, Tables}),
  nil.

lookup_tables(Name) ->
  try ets:lookup(Name, tables) of
    [{tables, Tables}] -> {ok, Tables};
    [] -> {error, nil}
  catch
    error:badarg -> {error, nil}
  end.
