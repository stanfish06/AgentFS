---- MODULE Capture ----
EXTENDS Naturals

\* Two slots in the request queue. A file version and a Git version can
\* change independently before the last writer stops and after thaw.
CONSTANTS Writers, Depth, Empty
VARIABLES backend, phase, queue, stopped, tree, cut, stage, saved
vars == <<backend, phase, queue, stopped, tree, cut, stage, saved>>
Content == BOOLEAN \X BOOLEAN

Idle == phase = "idle"
Draining == phase = "drain"
Copying == phase = "copy"
Partial == phase = "partial"
Sealed == phase = "sealed"
Durable == phase = "durable"
Recovering == phase = "recover"

Init == /\ backend \in {"btrfs", "xfs"}
        /\ Idle /\ queue = 0 /\ stopped = {}
        /\ tree = <<FALSE, FALSE>> /\ saved = tree
        /\ cut = Empty /\ stage = <<>>

Request == /\ ~Recovering /\ queue < Depth /\ queue' = queue + 1
           /\ UNCHANGED <<phase, stopped, tree, cut, stage, saved>>
Write == /\ ~Recovering /\ Writers \ stopped # {}
         /\ \E i \in 1..2 : tree' = [tree EXCEPT ![i] = ~@]
         /\ UNCHANGED <<phase, queue, stopped, cut, stage, saved>>
Start == /\ Idle /\ queue > 0
         /\ phase' = "drain" /\ queue' = queue - 1
         /\ UNCHANGED <<tree, stopped, cut, stage, saved>>
PauseOne == /\ Draining
            /\ \E w \in Writers \ stopped : stopped' = stopped \cup {w}
            /\ UNCHANGED <<phase, tree, queue, cut, stage, saved>>
Barrier == /\ Draining /\ stopped = Writers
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
           /\ UNCHANGED <<tree, saved, queue, backend>>

Next == /\ UNCHANGED backend
        /\ (Request \/ Write \/ Start \/ PauseOne \/ Barrier \/ CopyFile
            \/ Seal \/ Publish \/ Reply \/ Interrupt \/ Cleanup)
Spec == Init /\ [][Next]_vars /\ WF_vars(Cleanup)

Complete == /\ saved \in Content /\ queue \in 0..Depth /\ stopped \subseteq Writers
            /\ (Idle => stopped = {} /\ stage = <<>> /\ cut = Empty)
            /\ ((Copying \/ Partial) => stopped = Writers /\ tree = cut)
            /\ ((Sealed \/ Durable) => stage = cut /\ stopped = {})
            /\ (Durable => saved = cut)
Publication ==
  /\ (saved' # saved => Sealed /\ saved' = cut)
  /\ ((Durable /\ phase' = "idle") => saved' = cut)
  /\ ((Recovering /\ phase' = "idle") => saved' = saved /\ stopped' = {})
SnapshotProperty == [][Publication]_vars
RecoveryCompletes == Recovering ~> Idle
====
