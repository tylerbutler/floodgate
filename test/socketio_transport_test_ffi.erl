%% Test-only socket pair: glisten 9.0.1 has no connect/pair API.
%% The caller owns all sockets; the callback borrows them until it returns.
%% Setup failures and callback exceptions propagate after resource cleanup.
-module(socketio_transport_test_ffi).
-export([with_socket_pair/1]).

-spec with_socket_pair(fun((gen_tcp:socket(), gen_tcp:socket()) -> Value)) ->
    Value.
with_socket_pair(Run) ->
    Loopback = {127, 0, 0, 1},
    {ok, Listener} = gen_tcp:listen(0, [
        binary, {active, false}, {reuseaddr, true}, {ip, Loopback}
    ]),
    try
        {ok, {Loopback, Port}} = inet:sockname(Listener),
        {ok, ClientSocket} = gen_tcp:connect(
            Loopback, Port, [binary, {active, false}], 1000
        ),
        try
            {ok, ServerSocket} = gen_tcp:accept(Listener, 1000),
            try
                Run(ServerSocket, ClientSocket)
            after
                gen_tcp:close(ServerSocket)
            end
        after
            gen_tcp:close(ClientSocket)
        end
    after
        gen_tcp:close(Listener)
    end.
