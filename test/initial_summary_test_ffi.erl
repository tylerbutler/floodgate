-module(initial_summary_test_ffi).
-export([malformed_values/0, legacy_json_encoding/1]).

-spec legacy_json_encoding(binary()) -> binary().
legacy_json_encoding(Body) ->
    iolist_to_binary(json:encode(json:decode(Body))).

-spec malformed_values() -> [term()].
malformed_values() ->
    [
        unsupported_atom,
        self(),
        make_ref(),
        fun() -> ok end,
        [1 | 2],
        [1 | {2}],
        #{<<255>> => 1}
    ].
