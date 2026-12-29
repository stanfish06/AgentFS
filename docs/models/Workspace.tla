---- MODULE Workspace ----
EXTENDS Naturals, Sequences

\* A content bit represents two versions. A build is present or absent.
\* Checkpoint IDs are positions, including holes made by forget.
CONSTANT Limit
VARIABLES main, child, base, history
vars == <<main, child, base, history>>
CONSTANT Absent
Tree == [file : BOOLEAN, git : BOOLEAN, build : BOOLEAN]
Saved(t) == [t EXCEPT !.build = FALSE]
Active == {i \in DOMAIN history : history[i] # Absent}

New == /\ child = Absent /\ history = <<>>
RootOnly == /\ child = Absent /\ history # <<>>
WithChild == child # Absent

Init == /\ main = [file |-> FALSE, git |-> FALSE, build |-> FALSE]
        /\ child = Absent
        /\ base = 0
        /\ history = <<>>

Edit == \E key \in {"file", "git", "build"} :
          \/ /\ main' = [main EXCEPT ![key] = ~@]
             /\ UNCHANGED <<child, base, history>>
          \/ /\ WithChild
             /\ child' = [child EXCEPT ![key] = ~@]
             /\ UNCHANGED <<main, base, history>>

Save == /\ Len(history) < Limit
        /\ history' = Append(history, Saved(main))
        /\ UNCHANGED main

Checkpoint == Save /\ UNCHANGED <<child, base>>
Branch == /\ child = Absent /\ Save
          /\ child' = main /\ base' = Len(history')
Restore == /\ child = Absent
           /\ \E i \in Active : /\ child' = history[i] /\ base' = i
           /\ UNCHANGED <<main, history>>
\* Discard releases the reference. This module tracks only the main history.
Discard == /\ WithChild /\ base' = 0 /\ child' = Absent
           /\ UNCHANGED <<main, history>>
Forget == /\ \E i \in Active :
               /\ i # base /\ i < Len(history)
               /\ history' = [history EXCEPT ![i] = Absent]
          /\ UNCHANGED <<main, child, base>>

Next == Edit \/ Checkpoint \/ Branch \/ Restore \/ Discard \/ Forget
Spec == Init /\ [][Next]_vars

BaseRetained == IF WithChild THEN base \in Active ELSE base = 0
LatestRetained == history = <<>> \/ Len(history) \in Active
NoBuildInHistory == \A i \in Active : history[i] \in {t \in Tree : ~t.build}
ValidTree == main \in Tree /\ child \in Tree \cup {Absent}

\* Independently check that every publish captures both file and Git versions,
\* an edit never crosses views and IDs are never reused.
SnapshotStep ==
  /\ Len(history') >= Len(history)
  /\ \A i \in DOMAIN history : history'[i] \in {history[i], Absent}
  /\ (Len(history') > Len(history) =>
        /\ history'[Len(history')].file = main.file
        /\ history'[Len(history')].git = main.git)
  /\ (child # Absent /\ child' # Absent => main' = main \/ child' = child)
  /\ (child = Absent /\ child' # Absent =>
        /\ Saved(child') = history'[base']
        /\ child'.build = (Len(history') > Len(history) /\ main.build))
SnapshotProperty == [][SnapshotStep]_vars
====
