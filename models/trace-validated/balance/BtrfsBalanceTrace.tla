--------------------------- MODULE BtrfsBalanceTrace ---------------------------
(***************************************************************************)
(* Trace replay: is a real kernel trace (BtrfsBalanceTraceData.tla, made   *)
(* by tracing/trace_to_tla.py) a behaviour of BtrfsBalanceLifecycle?       *)
(*                                                                         *)
(* Each step either matches the next trace event and advances idx, or is   *)
(* an unobserved step of any task. Consuming the whole trace violates the  *)
(* pseudo-invariant TraceNotDone:                                          *)
(*   "Invariant TraceNotDone is violated" => ACCEPTED                      *)
(*   "No error has been found"            => DIVERGENCE (every branch got  *)
(*                                           stuck before the trace ended) *)
(* TLC runs with -deadlock, see validate-trace.sh.                         *)
(*                                                                         *)
(* Unlike the qgroup replay, unobserved steps are not pinned to the task   *)
(* that owns the next event. They need not be: every operation here starts *)
(* with an observable event, so an idle task has no unobserved step to     *)
(* take, and only the two or three tasks that are inside an operation      *)
(* interleave. And they must not be: a task's steps after its last event   *)
(* (dropping a request and the mutex before its return probe fires, for    *)
(* one) are what other tasks wait for.                                     *)
(***************************************************************************)
EXTENDS BtrfsBalanceLifecycle, BtrfsBalanceTraceData, Sequences

VARIABLE idx
tvars == <<vars, idx>>

TInit == Init /\ idx = 1

TNext ==
    \/ /\ idx <= Len(Trace)
       /\ Observable(Trace[idx].task, Trace[idx].action)
       /\ idx' = idx + 1
    \/ /\ idx <= Len(Trace)
       /\ \E t \in UserTasks : Internal(t)
       /\ UNCHANGED idx

TSpec == TInit /\ [][TNext]_tvars

\* Violated exactly when the full trace has been replayed.
TraceNotDone == idx <= Len(Trace)

(***************************************************************************)
(* Witness probes (the *_probe_*.cfg files): negated reachability. "X is   *)
(* violated" means the trace is consistent with entering that window;      *)
(* "TraceNotDone is violated" means it replayed without entering it.       *)
(***************************************************************************)

\* The window of b19c98f237cd: __btrfs_balance has finished and a pause
\* request is pending. Replay cannot tell a request that arrived just
\* before the finish from one just after, so ENTERED means "possible".
NoFinishWithPausePending ==
    ~(\E t \in UserTasks : pc[t] = "b_relock" /\ bret[t] = "ok" /\ pauseReq > 0)

\* The second probe uses NoResumeResetsPausedBalance from the model.

================================================================================
