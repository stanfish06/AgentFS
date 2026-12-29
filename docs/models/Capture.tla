---- MODULE Capture ----
EXTENDS Naturals

\* One outstanding write per source. Pausing stops admission, but a request
\* already at the host may change the file or Git until it finishes.
CONSTANTS Writers, Depth, Empty
VARIABLES backend, phase, queue, stopped, pending, tree, cut, stage, saved
vars == <<backend, phase, queue, stopped, pending, tree, cut, stage, saved>>
Content == BOOLEAN \X BOOLEAN

Idle == phase = "idle"
Draining == phase = "drain"
Copying == phase = "copy"
Partial == phase = "partial"
Sealed == phase = "sealed"
Durable == phase = "durable"
Recovering == phase = "recover"

Init == /\ backend \in {"btrfs", "xfs"}
        /\ Idle /\ queue = 0 /\ stopped = {} /\ pending = {}
        /\ tree = <<FALSE, FALSE>> /\ saved = tree
        /\ cut = Empty /\ stage = <<>>

Request == /\ ~Recovering /\ queue < Depth /\ queue' = queue + 1
           /\ UNCHANGED <<phase, stopped, tree, cut, stage, saved>>
Admit == /\ ~Recovering
         /\ \E w \in Writers \ (stopped \cup pending) : pending' = pending \cup {w}
         /\ UNCHANGED <<phase, queue, stopped, tree, cut, stage, saved>>
FinishWrite ==
  /\ \E w \in pending : pending' = pending \ {w}
  /\ (tree' = tree \/ \E i \in 1..2 : tree' = [tree EXCEPT ![i] = ~@])
  /\ UNCHANGED <<phase, queue, stopped, cut, stage, saved>>
Start == /\ Idle /\ queue > 0
         /\ phase' = "drain" /\ queue' = queue - 1
         /\ UNCHANGED <<tree, stopped, cut, stage, saved>>
PauseOne == /\ Draining
            /\ \E w \in Writers \ stopped : stopped' = stopped \cup {w}
            /\ UNCHANGED <<phase, tree, queue, cut, stage, saved>>
Barrier == /\ Draining /\ stopped = Writers /\ pending = {}
           /\ phase' = "copy" /\ cut' = tree
           /\ UNCHANGED <<stopped, tree, queue, stage, saved>>
CopyFile == /\ Copying /\ backend = "xfs"
            /\ stage' = <<tree[1]>> /\ phase' = "partial"
            /\ UNCHANGED <<stopped, tree, queue, cut, saved>>
Seal == /\ IF backend = "btrfs"
           THEN Copying /\ stage' = tree
           ELSE Partial /\ stage' = <<stage[1], tree[2]>>
        /\ phase' = "sealed" /\ stopped' = {}
        /\ UNCHANGED <<tree, queue, cut, saved>>
Publish == /\ Sealed /\ saved' = stage /\ phase' = "durable"
           /\ UNCHANGED <<stopped, tree, queue, stage, cut>>
Reply == /\ Durable /\ phase' = "idle" /\ stage' = <<>> /\ cut' = Empty
         /\ UNCHANGED <<stopped, tree, queue, saved>>
\* A timeout or failed copy needs the same cleanup as an interrupted request.
\* Clients may lose a reply after publication and must reconcile before retrying.
Interrupt == /\ ~Idle /\ ~Recovering /\ phase' = "recover"
             /\ queue' \in {0, queue}
             /\ UNCHANGED <<tree, saved, stage, cut, stopped>>
Cleanup == /\ Recovering /\ phase' = "idle" /\ stopped' = {}
           /\ stage' = <<>> /\ cut' = Empty
           /\ UNCHANGED <<tree, saved, queue>>

\* A queued request can start while idle, even under a stream of new writes.
\* A started capture eventually advances or times out. Recovery must run.
\* A client that never finishes its write can force timeout, not publication.
Advance == /\ UNCHANGED <<backend, pending>>
           /\ (Start \/ PauseOne \/ Barrier \/ CopyFile \/ Seal \/ Publish
               \/ Reply \/ Interrupt \/ Cleanup)
Next == Advance \/ (UNCHANGED backend /\
         (Admit \/ FinishWrite \/ (UNCHANGED pending /\ Request)))
Spec == Init /\ [][Next]_vars /\ WF_vars(Advance)

Complete == /\ saved \in Content /\ queue \in 0..Depth /\ stopped \subseteq Writers
            /\ pending \subseteq Writers
            /\ (Idle => stopped = {} /\ stage = <<>> /\ cut = Empty)
            /\ ((Copying \/ Partial) => stopped = Writers /\ pending = {} /\ tree = cut)
            /\ (Partial => backend = "xfs" /\ stage = <<cut[1]>>)
            /\ ((Sealed \/ Durable) => stage = cut /\ stopped = {})
            /\ (Durable => saved = cut)
Publication ==
  /\ ((pending' \ pending) \cap stopped = {})
  /\ (tree' # tree => pending \ pending' # {})
  /\ (saved' # saved => Sealed /\ saved' = cut)
  /\ ((Durable /\ phase' = "idle") => saved' = cut)
  /\ ((Recovering /\ phase' = "idle") => saved' = saved /\ stopped' = {})
SnapshotProperty == [][Publication]_vars
QueueProgress == (Idle /\ queue > 0) ~> Draining
CaptureCompletes == ~Idle ~> Idle
====
