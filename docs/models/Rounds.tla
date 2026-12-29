---- MODULE Rounds ----
EXTENDS Naturals

\* One edit/build/test round. Agent identities are interchangeable here.
\* Sessions checks individual lock owners and Capture checks the writer drain.
CONSTANT Teams
VARIABLES n, layout, work, sent, replied, drained, first, result
vars == <<n, layout, work, sent, replied, drained, first, result>>
io == <<sent, replied, drained, first>>
Goal == IF layout = "shared-once" THEN 1 ELSE n

Running == result = "run"
Editing == Running /\ work[1] < n
Status == Running /\ work[1] = n /\ work[2] < n
Building == Running /\ work[2] = n /\ work[3] < n
Testing == Running /\ work[3] = n /\ work[4] < n
Committing == Running /\ work[4] = n /\ work[5] < n
Saving == Running /\ work[5] = n /\ drained < Goal
Checking == Running /\ drained = Goal
Verified == result = "verified"
Recorded == result = "recorded"
Aborted == result = "aborted"

Init == /\ n \in Teams
        /\ layout \in {"independent", "shared", "shared-once"}
        /\ work = [i \in 1..5 |-> 0] /\ Running
        /\ sent = 0 /\ replied = 0 /\ drained = 0 /\ first = 0

\* Each phase must finish on all agents before the next one starts.
FinishOne == /\ Running
             /\ \E i \in 1..5 :
                  /\ work[i] < n
                  /\ IF i = 1 THEN TRUE ELSE work[i-1] = n
                  /\ work' = [work EXCEPT ![i] = @ + 1]
             /\ UNCHANGED <<io, result>>

\* Acknowledgement may precede completion of change-log processing.
Submit == /\ Running /\ work[5] = n /\ sent < Goal
          /\ sent' = sent + 1
          /\ first' = IF sent > 0 THEN first
                      ELSE IF layout = "independent" THEN 1 ELSE work[5]
          /\ UNCHANGED <<work, replied, drained, result>>
Reply == /\ Running /\ replied < sent /\ replied' = replied + 1
         /\ UNCHANGED <<work, sent, drained, first, result>>
Drain == /\ Running /\ drained < replied /\ drained' = drained + 1
         /\ UNCHANGED <<work, sent, replied, first, result>>

\* A failed command, restore check or cleanup cannot enter the report.
Check == /\ Checking /\ result' = "verified" /\ UNCHANGED <<work, io>>
Record == /\ Verified /\ result' = "recorded" /\ UNCHANGED <<work, io>>
Abort == /\ (Running \/ Verified) /\ result' = "aborted" /\ UNCHANGED <<work, io>>

Step == /\ UNCHANGED <<n, layout>>
        /\ (FinishOne \/ Submit \/ Reply \/ Drain \/ Check \/ Record \/ Abort)
Next == Step \/ ((Recorded \/ Aborted) /\ UNCHANGED vars)
Spec == Init /\ [][Next]_vars /\ WF_vars(Step)

Ordered ==
  /\ work \in [1..5 -> 0..n]
  /\ \A i \in 2..5 : work[i] > 0 => work[i-1] = n
  /\ drained \in 0..replied /\ replied \in 0..sent /\ sent \in 0..Goal
  /\ (sent > 0 => work[5] = n /\ first = (IF layout = "independent" THEN 1 ELSE n))
  /\ ((Recorded \/ Verified) => drained = Goal /\ work[5] = n)
  /\ (Recorded => IF layout = "shared-once" THEN sent = 1 ELSE sent = n)
RoundStep ==
  /\ (sent' > sent => work[5] = n)
  /\ (replied' > replied => sent > replied)
  /\ (drained' > drained => replied > drained)
  /\ (Recorded' /\ ~Recorded => Verified)
  /\ (Aborted => Aborted')
  /\ (sent > 0 => first' = first)
Publication == [][RoundStep]_vars
Completes == (Running \/ Verified) ~> (Recorded \/ Aborted)
====
