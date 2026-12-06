-module(floodgate_ffi).
-export([now_seconds/0, now_ms/0, getenv/2, setenv/2, secure_compare/2,
         json_encode/1, raw_json/1, identity/1, log_summary_recovery/2,
         send_to_subject_owner/3]).

log_summary_recovery(Topic, Reason) ->
  logger:warning("floodgate: summary recovery for ~ts: ~ts", [Topic, Reason]),
  nil.

now_seconds() -> erlang:system_time(second).

%% Monotonic, for measuring elapsed time. Not comparable with now_seconds/0.
now_ms() -> erlang:monotonic_time(millisecond).

%% Decoded-value contract: names and results are UTF-8 binaries at the Gleam
%% boundary. Malformed name UTF-8, absent/empty values, or decoded values that
%% cannot be encoded as Unicode return Default unchanged. OS badarg propagates.
%% OTP 28 os:getenv/1 decodes native text first; malformed native UTF-8 falls
%% back to a byte-list with no marker (erl_osenv.c -> erl_unicode.c). Preserve
%% that list as decoded text: raw FF becomes U+00FF, not Default. os:env/0 and
%% Envoy 1.2.0 expose the same decoding, not raw bytes. Do not reinterpret the
%% list as UTF-8 bytes: that would reject valid Unicode such as U+00FF.
getenv(Name, Default) ->
  case unicode:characters_to_list(Name, utf8) of
    Chars when is_list(Chars) ->
      case os:getenv(Chars) of
        false -> Default;
        "" -> Default;
        Value ->
          case unicode:characters_to_binary(Value, unicode, utf8) of
            Binary when is_binary(Binary) -> Binary;
            {error, _, _} -> Default;
            {incomplete, _, _} -> Default
          end
      end;
    {error, _, _} -> Default;
    {incomplete, _, _} -> Default
  end.

%% Set an environment variable for the current node. Exists so tests can
%% exercise env-driven configuration paths (`FLOODGATE_HEARTBEAT_TIMEOUT_MS`)
%% without a second construction API for every knob.
%% Invalid UTF-8 raises error:badarg. Decode both inputs before the only write;
%% invalid OS names/values (for example NUL) also raise badarg from os:putenv.
%% Success remains Gleam Nil, not the boolean returned by os:putenv.
setenv(Name, Value) ->
  NameChars = environment_chars(Name),
  ValueChars = environment_chars(Value),
  true = os:putenv(NameChars, ValueChars),
  nil.

environment_chars(Binary) ->
  case unicode:characters_to_list(Binary, utf8) of
    Chars when is_list(Chars) -> Chars;
    {error, _, _} -> erlang:error(badarg);
    {incomplete, _, _} -> erlang:error(badarg)
  end.

%% gleam_erlang v1.3.0 Subject representation, checked against its tagged source.
%% Its typed send/2 re-resolves names. Send once to the already monitored PID
%% instead, retaining the subject's message tag. Dead PIDs drop the message;
%% delivery/reply/exit classification and monitor ownership stay in safe_call.
send_to_subject_owner({subject, _Owner, Tag}, Target, Message) when is_pid(Target) ->
  Target ! {Tag, Message},
  nil;
send_to_subject_owner({named_subject, Name}, Target, Message) when is_pid(Target) ->
  Target ! {Name, Message},
  nil.

secure_compare(Left, Right) when byte_size(Left) =:= byte_size(Right) ->
  crypto:hash_equals(Left, Right);
secure_compare(_, _) ->
  false.

json_encode(Value) ->
  iolist_to_binary(json:encode(Value)).

raw_json(Value) ->
  Value.

%% Compile-time-only type changes (floodgate/rest's JsonTerm boundary).
identity(Value) ->
  Value.
