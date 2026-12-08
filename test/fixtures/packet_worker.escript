#!/usr/bin/env escript
%%! -noinput +S 1:1 +A 1

main(_) ->
    Port = open_port({fd, 0, 1}, [binary, {packet, 4}]),
    port_command(Port, <<"ready">>),
    loop(Port).

loop(Port) ->
    receive
        {Port, {data, <<"pid">>}} ->
            port_command(Port, list_to_binary(os:getpid())),
            loop(Port);
        {Port, {data, <<"wait">>}} ->
            timer:sleep(infinity);
        {Port, {data, _PCM}} ->
            timer:sleep(650),
            port_command(Port, <<"0.9">>),
            loop(Port)
    end.
