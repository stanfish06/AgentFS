---- MODULE FileAPI ----
EXTENDS Naturals

\* One source name, one destination, two clients, and one service lock.
\* 0 is absent. Each completed file replacement gets a fresh revision.
CONSTANT Limit
Clients == {"unix", "https"}
Ops == {"create", "write", "rename", "remove"}
VARIABLES remote, src, dst, gen, seen, phase, who, op
vars == <<remote, src, dst, gen, seen, phase, who, op>>
names == <<src, dst, gen>>

Ready == phase = "ready"
Forbidden == phase = "forbidden"
Conflict == phase = "conflict"
Preparing == phase = "prepare"
Published == phase = "published"
Offline == phase = "offline"
Allowed(c) == c = "unix" \/ (remote /\ c = "https")
Matches(c, a) ==
  IF a = "create" THEN src = 0
  ELSE src # 0 /\ seen[c] = src /\ (a # "rename" \/ dst = 0)

Init == /\ remote \in BOOLEAN /\ gen = 0 /\ src = 0 /\ dst = 0
        /\ seen = [c \in Clients |-> 0] /\ Ready /\ who = "" /\ op = ""

\* Reads can race another client's later submission. A missing certificate
\* or a disabled listener cannot take the service lock.
Read(c) == /\ Ready /\ Allowed(c) /\ seen' = [seen EXCEPT ![c] = src]
           /\ UNCHANGED <<names, phase, who, op>>
Refuse == /\ Ready /\ phase' = "forbidden"
          /\ UNCHANGED <<names, seen, who, op>>
Submit(c,a) ==
  /\ Ready /\ Allowed(c)
  /\ (a \in {"create", "write"} => gen < Limit)
  /\ who' = c /\ op' = a
  /\ phase' = IF Matches(c,a) THEN "prepare" ELSE "conflict"
  /\ UNCHANGED <<names, seen>>

Commit ==
  /\ Preparing /\ phase' = "published"
  /\ CASE op \in {"write","create"} ->
            /\ gen' = gen + 1 /\ src' = gen' /\ dst' = dst
       [] op = "rename" -> /\ dst' = src /\ src' = 0 /\ gen' = gen
       [] op = "remove" -> /\ src' = 0 /\ UNCHANGED <<dst, gen>>
  /\ UNCHANGED <<seen, who, op>>

\* The reply can be lost. A retry may use the old revision or read again.
\* A service crash can drop scratch work, never a published replacement.
Finish == /\ Published \/ Conflict \/ Forbidden \/ Preparing
          /\ phase' = "ready" /\ who' = "" /\ op' = ""
          /\ UNCHANGED <<names, seen>>
Crash == /\ ~Offline /\ phase' = "offline" /\ who' = "" /\ op' = ""
         /\ UNCHANGED <<names, seen>>
Restart == /\ Offline /\ phase' = "ready"
           /\ UNCHANGED <<names, seen, who, op, remote>>

Next == /\ UNCHANGED remote
        /\ (Refuse \/ Commit \/ Finish \/ Crash \/ Restart
            \/ \E c \in Clients : Read(c) \/ \E a \in Ops : Submit(c,a))
Spec == Init /\ [][Next]_vars /\ WF_vars(Restart)

Consistent ==
  /\ gen \in 0..Limit /\ {src,dst} \subseteq 0..gen
  /\ src # 0 => src # dst
  /\ seen \in [Clients -> 0..gen]
  /\ (~remote => seen["https"] = 0)
  /\ ((Preparing \/ Published) => (who = "unix" \/ (who = "https" /\ remote)))
  /\ (Conflict => ~Matches(who,op))

SafeStep ==
  /\ (names' # names =>
       /\ Preparing /\ Published'
       /\ IF op = "create" THEN src = 0 ELSE src # 0 /\ src = seen[who]
       /\ IF op = "rename" THEN dst = 0 /\ dst' = src ELSE dst' = dst
       /\ IF op \in {"create","write"} THEN src' > gen ELSE src' = 0)
  /\ ((Offline' \/ Ready' \/ Conflict' \/ Forbidden') => UNCHANGED names)
  /\ (Published /\ ~Published' => UNCHANGED names)
ConditionalWrites == [][SafeStep]_vars
Restarts == Offline ~> Ready
====
