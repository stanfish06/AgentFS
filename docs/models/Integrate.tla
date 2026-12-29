---- MODULE Integrate ----
EXTENDS Naturals

\* Three possible contents distinguish a common value, parent edit and
\* child edit. Each state tracks published versions, never scratch files.
VARIABLES parent, child, base, phase, conflicts, busy
vars == <<parent, child, base, phase, conflicts, busy>>
Files == 0..2
Diverged == parent # child /\ parent # base /\ child # base
Combined == IF child = base THEN parent ELSE child

Working == phase = "work"
Clean == Working /\ ~busy /\ ~conflicts
GitBusy == Working /\ busy
Unresolved == Working /\ conflicts /\ ~busy
Rebasing == phase = "rebase"
Merging == phase = "merge"
ParentSaved == phase = "parent"
Repair == phase = "repair"

Init == /\ parent = 0 /\ child = 0 /\ base = 0 /\ Working
        /\ conflicts = FALSE /\ busy = FALSE

Edit == /\ Working
        /\ ( (parent' \in Files /\ child' = child)
             \/ (child' \in Files /\ parent' = parent) )
        /\ UNCHANGED <<phase, base, conflicts, busy>>
Git == /\ Working /\ busy' = ~busy
       /\ UNCHANGED <<phase, parent, child, base, conflicts>>
Resolve == /\ Unresolved /\ conflicts' = FALSE
           /\ UNCHANGED <<phase, parent, child, base, busy>>
Begin == /\ Clean
         /\ (phase' = "rebase" \/ (~Diverged /\ phase' = "merge"))
         /\ UNCHANGED <<parent, child, base, conflicts, busy>>
Rebase == /\ Rebasing /\ child' = Combined /\ base' = parent
          /\ conflicts' = Diverged /\ phase' = "work"
          /\ UNCHANGED <<parent, busy>>
Merge == /\ Merging /\ parent' = Combined /\ phase' = "parent"
         /\ UNCHANGED <<base, child, conflicts, busy>>
Advance == /\ ParentSaved /\ base' = parent /\ child' = parent
           /\ phase' = "work" /\ UNCHANGED <<parent, conflicts, busy>>
\* Undo the interrupted view. A finished parent update survives a later
\* interruption while advancing the child.
Interrupt == /\ Rebasing \/ Merging \/ ParentSaved
             /\ phase' = "repair"
             /\ UNCHANGED <<parent, child, base, conflicts, busy>>
Recover == /\ Repair /\ phase' = "work"
           /\ UNCHANGED <<parent, child, base, conflicts, busy>>

Next == Edit \/ Git \/ Resolve \/ Begin \/ Rebase \/ Merge \/ Advance \/ Interrupt \/ Recover
Spec == Init /\ [][Next]_vars /\ WF_vars(Recover)

Publishable == /\ {parent, child, base} \subseteq Files
               /\ ((busy \/ conflicts) => Working)
               /\ (Merging => ~Diverged)
               /\ (ParentSaved => parent = child \/ child = base)
Safe ==
  /\ (~Working /\ parent' # parent => Merging /\ parent = base /\ parent' = child)
  /\ (Rebasing /\ Working' =>
        /\ parent' = parent /\ base' = parent
        /\ (child # base => child' = child)
        /\ (child = base => child' = parent)
        /\ (conflicts' <=> Diverged))
  /\ (ParentSaved /\ Working' => child' = parent /\ base' = parent)
  /\ ((Repair \/ Repair') => UNCHANGED <<parent, child, base>>)
  /\ (conflicts /\ ~conflicts' => Unresolved)
MergeProperty == [][Safe]_vars
RecoveryCompletes == Repair ~> Working
====
