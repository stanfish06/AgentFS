---- MODULE Replica ----
EXTENDS Naturals, Sequences

\* Proposed protocol (D21). Ownership alternates A, B, A. Old transfers may
\* finish after revocation. Only the current generation may move the pointer.
CONSTANTS Generations, Limit
VARIABLES generation, grants, transfers, head, local
vars == <<generation, grants, transfers, head, local>>
Chunks == {"project", "git"}
Active == grants # {}
Fenced == grants = {}
Current == Active /\ local = head
Pending == Active /\ local # head
Available(i) == transfers[i].verified /\ transfers[i].objects = Chunks
Authorized(i) == transfers[i].owner \in grants

Init == /\ generation = 1 /\ grants = {1}
        /\ transfers = <<>> /\ head = 0 /\ local = 0

Save == /\ Active /\ Len(transfers) < Limit
        /\ transfers' = Append(transfers,
             [owner |-> generation, prev |-> head, objects |-> {}, verified |-> FALSE])
        /\ local' = Len(transfers')
        /\ UNCHANGED <<generation, grants, head>>
Upload(i) ==
  /\ \E part \in Chunks \ transfers[i].objects :
       transfers' = [transfers EXCEPT ![i].objects = @ \cup {part}]
  /\ UNCHANGED <<generation, grants, head, local>>
Verify(i) ==
  /\ transfers[i].objects = Chunks /\ ~transfers[i].verified
  /\ transfers' = [transfers EXCEPT ![i].verified = TRUE]
  /\ UNCHANGED <<generation, grants, head, local>>
Publish(i) ==
  /\ Authorized(i) /\ i > head /\ Available(i) /\ transfers[i].prev = head
  /\ head' = i /\ UNCHANGED <<generation, grants, transfers, local>>
Retry(i) ==
  /\ Authorized(i) /\ i > head /\ transfers[i].prev # head
  /\ transfers' = [transfers EXCEPT ![i].prev = head]
  /\ UNCHANGED <<generation, grants, head, local>>

Revoke == /\ Active /\ generation < Generations /\ grants' = {}
          /\ UNCHANGED <<generation, transfers, head, local>>
Acquire == /\ Fenced /\ generation < Generations
           /\ generation' = generation + 1 /\ grants' = grants \cup {generation'}
           /\ local' = head /\ UNCHANGED <<head, transfers>>

\* With the last generation and last local ID in use, reads can continue.
Read == /\ Active /\ generation = Generations /\ Len(transfers) = Limit
        /\ UNCHANGED vars
Next == Save \/ Revoke \/ Acquire \/ Read
        \/ \E i \in DOMAIN transfers : Upload(i) \/ Verify(i) \/ Publish(i) \/ Retry(i)
Spec == Init /\ [][Next]_vars /\ WF_vars(Acquire)

Fencing ==
  /\ grants \subseteq {generation} /\ generation \in 1..Generations
  /\ head <= local /\ local <= Len(transfers) /\ Len(transfers) <= Limit
  /\ (head # 0 => Available(head))
  /\ (Pending => transfers[local].owner = generation)
  /\ \A i \in DOMAIN transfers : transfers[i].verified => transfers[i].objects = Chunks
Step ==
  /\ (head' # head =>
       /\ Active /\ head' > head /\ transfers[head'].prev = head
       /\ transfers[head'].owner = generation /\ Available(head'))
  /\ (generation' # generation =>
       /\ Fenced /\ generation' = generation + 1 /\ local' = head)
  /\ (Len(transfers') > Len(transfers) => Active)
  /\ \A i \in DOMAIN transfers :
       /\ transfers[i].objects \subseteq transfers'[i].objects
       /\ transfers[i].owner = transfers'[i].owner
       /\ (transfers[i].verified => transfers'[i].verified)
PublishProperty == [][Step]_vars
RecoveryCompletes == Fenced ~> Current
====
