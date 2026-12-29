---- MODULE Sessions ----
EXTENDS Naturals, FiniteSets

\* One pathname, its adjacent Git lockfile, and an independent advisory lock.
\* Each file version names a new inode after a rename over the old one.
CONSTANTS Clients, None, Orphan, Limit
VARIABLES live, handles, advisory, indexLock, version
vars == <<live, handles, advisory, indexLock, version>>

Detached == live = {}
Mounted == live # {} /\ indexLock = None
Publishing == live # {} /\ indexLock \in Clients
LeftBehind == live # {} /\ indexLock = Orphan

Init == /\ live = {}
        /\ handles = [c \in Clients |-> None]
        /\ advisory = {}
        /\ indexLock = None
        /\ version = 0

Connect(c) == /\ c \notin live /\ live' = live \cup {c}
              /\ UNCHANGED <<handles, advisory, indexLock, version>>
Disconnect(c) ==
  /\ c \in live /\ live' = live \ {c}
  /\ handles' = [handles EXCEPT ![c] = None]
  /\ advisory' = advisory \ {c}
  /\ indexLock' = IF indexLock = c THEN Orphan ELSE indexLock
  /\ UNCHANGED version

Reopen(c) == /\ c \in live
             /\ handles' = [handles EXCEPT ![c] = version]
             /\ UNCHANGED <<live, advisory, indexLock, version>>
Lock(c) == /\ c \in live /\ advisory = {}
           /\ advisory' = advisory \cup {c}
           /\ UNCHANGED <<live, handles, indexLock, version>>
Unlock(c) == /\ c \in advisory /\ advisory' = advisory \ {c}
             /\ UNCHANGED <<live, handles, indexLock, version>>

CreateExclusive(c) == /\ c \in live /\ indexLock = None
                      /\ indexLock' = c
                      /\ UNCHANGED <<live, handles, advisory, version>>
Cancel(c) == /\ c \in live /\ indexLock = c /\ indexLock' = None
             /\ UNCHANGED <<live, handles, advisory, version>>
Rename(c) == /\ c \in live /\ indexLock = c /\ version < Limit
             /\ version' = version + 1 /\ indexLock' = None
             /\ UNCHANGED <<live, handles, advisory>>
\* Model an explicit cleanup by the host after checking the dead writer.
Clear == /\ "host" \in live /\ indexLock = Orphan /\ indexLock' = None
         /\ UNCHANGED <<live, handles, advisory, version>>

Next == Clear \/ \E c \in Clients :
          Connect(c) \/ Disconnect(c) \/ Reopen(c) \/ Lock(c) \/ Unlock(c)
          \/ CreateExclusive(c) \/ Cancel(c) \/ Rename(c)
Spec == Init /\ [][Next]_vars

Exclusive == /\ Cardinality(advisory) <= 1 /\ advisory \subseteq live
             /\ indexLock \in live \cup {None, Orphan}
Isolated == /\ live \subseteq Clients /\ version \in 0..Limit
            /\ \A c \in Clients :
                 /\ handles[c] \in (0..version) \cup {None}
                 /\ (c \notin live => handles[c] = None)
SafeStep ==
  /\ (version' # version =>
       /\ indexLock \in live /\ indexLock' = None
       /\ version' = version + 1 /\ handles' = handles)
  /\ (indexLock \in Clients /\ indexLock \notin live' => indexLock' = Orphan)
  /\ (indexLock # None /\ indexLock' \in Clients => indexLock' = indexLock)
  /\ \A c \in Clients : handles'[c] \in {handles[c], None, version}
SessionProperty == [][SafeStep]_vars
====
