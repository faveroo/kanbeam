-module(kanbeam_room_probe).
-export([memory/1]).

memory(Board) ->
    Pid = global:whereis_name({kanbeam_room, Board}),
    true = erlang:garbage_collect(Pid),
    {memory, Bytes} = process_info(Pid, memory),
    Bytes.
