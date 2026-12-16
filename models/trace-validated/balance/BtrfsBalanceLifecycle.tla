------------------------- MODULE BtrfsBalanceLifecycle -------------------------
(***************************************************************************)
(* The btrfs balance lifecycle: start, pause, resume and cancel, read from *)
(* fs/btrfs/volumes.c, ioctl.c and fs.c of btrfs-devel for-next at         *)
(* d175eb4783a2 (7.4-rc6). Line numbers in comments are at that commit.    *)
(*                                                                         *)
(* What is modelled:                                                       *)
(*   - fs_info->balance_mutex. It is held from btrfs_try_lock_balance      *)
(*     through the first part of btrfs_balance, dropped around             *)
(*     __btrfs_balance (volumes.c:5115-5119), and taken in short sections  *)
(*     by pause and cancel. Each stretch between two lock operations or    *)
(*     two traced events is one action.                                    *)
(*   - fs_info->balance_ctl (set or NULL), BTRFS_FS_BALANCE_RUNNING,       *)
(*     balance_pause_req and balance_cancel_req. The two counters change   *)
(*     only under the mutex and are read without it by __btrfs_balance.    *)
(*   - fs_info->exclusive_operation, restricted to NONE, BALANCE and       *)
(*     BALANCE_PAUSED. It is protected by super_lock, not by the mutex.    *)
(*   - wait_event(balance_wait_q, !RUNNING) as a guard on ~running. The    *)
(*     only wake_up (volumes.c:5158) follows the clear_bit under the       *)
(*     mutex, so a lost wakeup is not possible and is not modelled.        *)
(*                                                                         *)
(* What is not modelled, and why:                                          *)
(*   - Relocation. __btrfs_balance is "runs until it finishes or sees a    *)
(*     request".                                                           *)
(*   - Mount, remount and the btrfs-balance kthread (btrfs_recover_balance,*)
(*     btrfs_resume_balance_async, balance_kthread). A trace with a        *)
(*     remount will diverge; that is the signal to add them.               *)
(*   - Unmount as its own operation. close_ctree calls btrfs_pause_balance *)
(*     (disk-io.c:4411) once no ioctl is in flight, which is PauseEnter    *)
(*     from one more task; the btrfs_fs_closing test at volumes.c:4995 can *)
(*     only be true for the kthread.                                       *)
(*   - Other exclusive operations (device add over a paused balance,       *)
(*     resize, the reclaim worker) and the read-only test in cancel        *)
(*     (volumes.c:5329).                                                   *)
(*   - Errors of __btrfs_balance other than -ECANCELED, a fatal signal,    *)
(*     argument validation failures in btrfs_balance (5001-5093) and a     *)
(*     failing insert_balance_item (5095-5097). On a resume the last two   *)
(*     are further routes into reset_balance_state through out:.           *)
(*   - fs_info->reloc_cancel_req, the third term of                        *)
(*     btrfs_should_cancel_balance (relocation.c:2885-2887). It is raised  *)
(*     only by the cancel of a device shrink or removal (ioctl.c:1028).    *)
(*   - The exits of btrfs_ioctl_balance before and around the dispatch:    *)
(*     -EPERM, mnt_want_write_file and memdup_user failing (ioctl.c:       *)
(*     3517-3529, before the exclusive operation is tried), unknown flags  *)
(*     (3552-3554) and -ENOMEM (3562-3566). BalanceIoctl_Done carries no   *)
(*     return class, so a trace of such a call replays as one of the       *)
(*     modelled no-event exits; which one is not checked.                  *)
(*   - The on-disk balance item. It exists exactly while balance_ctl is    *)
(*     set, so insert_balance_item's -EEXIST is "balance_ctl was set".     *)
(*                                                                         *)
(* The bug that must emerge: b19c98f237cd ("btrfs: fix race between        *)
(* balance and cancel/pause", v6.5-rc3). Before it, btrfs_balance decided  *)
(* whether to clean up from the request counters instead of from what it   *)
(* had just done. If a pause request arrives after __btrfs_balance's last  *)
(* check and the balance then finishes, the old test skips the cleanup     *)
(* although the balance was not paused: balance_ctl stays set, RUNNING is  *)
(* clear and the exclusive operation is still BALANCE. A later resume      *)
(* trips ASSERT(exclusive_operation == BTRFS_EXCLOP_BALANCE_PAUSED) in     *)
(* btrfs_exclop_balance (fs.c:244). No action sets a "bug" flag: the       *)
(* invariants below state the kernel's own BUG_ONs and ASSERTs.            *)
(*                                                                         *)
(* Why some steps with a probe-able symbol are internal:                   *)
(*   - btrfs_exclop_start and btrfs_exclop_finish (fs.c:177, 221) are      *)
(*     symbols, but every exclusive operation and the background reclaim   *)
(*     worker (block-group.c:2109) call them, and btrfs_exclop_finish has  *)
(*     no argument that says whose operation ends. Their events would have *)
(*     to be filtered by caller. So the five actions that write exclop     *)
(*     through them are internal, including BI_OutExclopFinish, the one    *)
(*     write made without the mutex; replay does not check where it falls. *)
(*   - btrfs_update_ioctl_balance_args (called at volumes.c:5149, between  *)
(*     the clear_bit and the cleanup decision) is also the body of the     *)
(*     progress ioctl, and insert_balance_item exists only as an .isra     *)
(*     clone. Neither is traced.                                           *)
(*   - The mutex operations, the wait_events and the atomic counters have  *)
(*     no probe point of their own, and __btrfs_balance is inlined into    *)
(*     btrfs_balance.                                                      *)
(*                                                                         *)
(* Observable actions carry the names emitted by                           *)
(* tracing/bpftrace/btrfs_balance.bt; BtrfsBalanceTrace.tla replays real   *)
(* traces against this module.                                             *)
(***************************************************************************)
EXTENDS Naturals, FiniteSets

CONSTANTS
    UserTasks,              \* threads calling into the balance lifecycle
    FixCleanupUnlessPaused  \* TRUE: kernel with b19c98f237cd

Tasks  == UserTasks
NoTask == "none"

VARIABLES
    mutex,      \* owner of fs_info->balance_mutex, or NoTask
    ctl,        \* fs_info->balance_ctl != NULL
    running,    \* BTRFS_FS_BALANCE_RUNNING
    pauseReq,   \* atomic balance_pause_req
    cancelReq,  \* atomic balance_cancel_req
    exclop,     \* fs_info->exclusive_operation: "none", "balance", "paused"
    pc,         \* per task: where it is
    exclAcq,    \* per task: btrfs_try_lock_balance's *excl_acquired
    isResume,   \* per task: bctl->flags & BTRFS_BALANCE_RESUME
    bret,       \* per task: what btrfs_balance will return
    paused      \* per task: btrfs_balance's local "paused"

vars == <<mutex, ctl, running, pauseReq, cancelReq, exclop,
          pc, exclAcq, isResume, bret, paused>>

PCs == {"idle",
        "bi_try", "bi_lock", "bi_chk", "bi_recheck", "bi_dispatch",
        "bi_exclop_resume", "bi_call", "bi_unlock", "bi_out_unlock",
        "bi_out_finish", "bi_ret",
        "b_check", "b_out_reset", "b_out_reset_done", "b_out_finish",
        "b_setup", "b_unlock", "b_run", "b_relock", "b_exclop_paused",
        "b_clear", "b_reset", "b_reset_done", "b_finish", "b_ret",
        "p_check", "p_wait", "p_relock", "p_ret_ok", "p_ret_nc",
        "c_check", "c_wait", "c_relock_waited", "c_relock_idle", "c_reset",
        "c_reset_done", "c_finish", "c_fin", "c_ret_ok", "c_ret_nc"}

TypeOK ==
    /\ mutex \in Tasks \cup {NoTask}
    /\ ctl \in BOOLEAN /\ running \in BOOLEAN
    /\ pauseReq \in 0..Cardinality(Tasks) /\ cancelReq \in 0..Cardinality(Tasks)
    /\ exclop \in {"none", "balance", "paused"}
    /\ pc \in [Tasks -> PCs]
    /\ exclAcq \in [Tasks -> BOOLEAN] /\ isResume \in [Tasks -> BOOLEAN]
    /\ bret \in [Tasks -> {"none", "ok", "canceled", "einval"}]
    /\ paused \in [Tasks -> BOOLEAN]

Init ==
    /\ mutex = NoTask
    /\ ctl = FALSE /\ running = FALSE
    /\ pauseReq = 0 /\ cancelReq = 0
    /\ exclop = "none"
    /\ pc = [t \in Tasks |-> "idle"]
    /\ exclAcq = [t \in Tasks |-> FALSE]
    /\ isResume = [t \in Tasks |-> FALSE]
    /\ bret = [t \in Tasks |-> "none"]
    /\ paused = [t \in Tasks |-> FALSE]

(***************************************************************************)
(* The cleanup decision of btrfs_balance, the one thing b19c98f237cd       *)
(* changed. Fixed (volumes.c:5153):  if (!paused)                          *)
(* Before:  if ((ret && ret != -ECANCELED && ret != -ENOSPC) ||            *)
(*              balance_need_close(fs_info))                               *)
(* with balance_need_close() = cancel_req || (pause_req == 0 &&            *)
(* cancel_req == 0). The model has no ret for which the first disjunct is  *)
(* true, so the old test is the second one.                                *)
(***************************************************************************)
Cleanup(t) ==
    IF FixCleanupUnlessPaused
        THEN ~paused[t]
        ELSE cancelReq > 0 \/ pauseReq = 0

(***************************************************************************)
(* btrfs_ioctl_balance and btrfs_try_lock_balance (ioctl.c:3454-3598)      *)
(***************************************************************************)

BalanceIoctlEnter(t) ==
    \* observable: BalanceIoctl_Enter. btrfs_ioctl with cmd
    \* BTRFS_IOC_BALANCE_V2 (ioctl.c:5709). r is bargs->flags &
    \* BTRFS_BALANCE_RESUME (ioctl.c:3537): start or resume.
    \E r \in BOOLEAN :
      /\ pc[t] = "idle"
      /\ pc' = [pc EXCEPT ![t] = "bi_try"]
      /\ isResume' = [isResume EXCEPT ![t] = r]
      /\ UNCHANGED <<mutex, ctl, running, pauseReq, cancelReq, exclop,
                     exclAcq, bret, paused>>

BI_ExclopStart(t) ==
    \* internal: btrfs_exclop_start(BALANCE), ioctl.c:3464; the test and
    \* set are one super_lock section (fs.c:182-187). No mutex held.
    /\ pc[t] = "bi_try"
    /\ exclop' = IF exclop = "none" THEN "balance" ELSE exclop
    /\ pc' = [pc EXCEPT ![t] = IF exclop = "none" THEN "bi_lock" ELSE "bi_chk"]
    /\ exclAcq' = [exclAcq EXCEPT ![t] = (exclop = "none")]
    /\ UNCHANGED <<mutex, ctl, running, pauseReq, cancelReq, isResume,
                   bret, paused>>

BI_Lock(t) ==
    \* internal: mutex_lock after a successful exclop_start, ioctl.c:3466.
    \* The mutex stays held into btrfs_balance.
    /\ pc[t] = "bi_lock"
    /\ mutex = NoTask
    /\ mutex' = t
    /\ pc' = [pc EXCEPT ![t] = "bi_dispatch"]
    /\ UNCHANGED <<ctl, running, pauseReq, cancelReq, exclop, exclAcq,
                   isResume, bret, paused>>

BI_Check(t) ==
    \* internal: the exclusive op is taken; one balance_mutex section,
    \* ioctl.c:3470-3479 or 3470-3503. Running: -EINPROGRESS. No
    \* balance_ctl: another operation owns it. Otherwise the balance looks
    \* paused: drop the mutex and look again (BI_Recheck).
    /\ pc[t] = "bi_chk"
    /\ mutex = NoTask
    /\ pc' = [pc EXCEPT ![t] = IF ctl /\ ~running THEN "bi_recheck" ELSE "bi_ret"]
    /\ UNCHANGED <<mutex, ctl, running, pauseReq, cancelReq, exclop,
                   exclAcq, isResume, bret, paused>>

BI_Recheck(t) ==
    \* internal: mutex_lock again, ioctl.c:3484-3499. Still paused: keep
    \* the mutex, excl_acquired = false (case 3, resume). Otherwise unlock
    \* and go round the while (1) loop.
    /\ pc[t] = "bi_recheck"
    /\ mutex = NoTask
    /\ mutex' = IF ctl /\ ~running THEN t ELSE NoTask
    /\ pc' = [pc EXCEPT ![t] = IF ctl /\ ~running THEN "bi_dispatch" ELSE "bi_try"]
    /\ UNCHANGED <<ctl, running, pauseReq, cancelReq, exclop, exclAcq,
                   isResume, bret, paused>>

BI_Dispatch(t) ==
    \* internal: under the mutex, ioctl.c:3537-3560. Resume needs a
    \* balance_ctl (-ENOTCONN without one); a new start must not find one
    \* (-EINPROGRESS).
    /\ pc[t] = "bi_dispatch"
    /\ mutex = t
    /\ pc' = [pc EXCEPT ![t] = IF isResume[t]
                                  THEN (IF ctl THEN "bi_exclop_resume" ELSE "bi_out_unlock")
                                  ELSE (IF ctl THEN "bi_out_unlock" ELSE "bi_call")]
    /\ UNCHANGED <<mutex, ctl, running, pauseReq, cancelReq, exclop,
                   exclAcq, isResume, bret, paused>>

BI_ExclopResume(t) ==
    \* observable: ExclopBalance_Resume. btrfs_exclop_balance(BALANCE),
    \* ioctl.c:3547. fs.c:244 asserts the state was BALANCE_PAUSED: the
    \* invariant NoResumeAssert.
    /\ pc[t] = "bi_exclop_resume"
    /\ mutex = t
    /\ exclop' = "balance"
    /\ pc' = [pc EXCEPT ![t] = "bi_call"]
    /\ UNCHANGED <<mutex, ctl, running, pauseReq, cancelReq, exclAcq,
                   isResume, bret, paused>>

(***************************************************************************)
(* btrfs_balance (volumes.c:4981-5169)                                     *)
(***************************************************************************)

BalanceEnter(t) ==
    \* observable: Balance_Enter. btrfs_balance, called at ioctl.c:3582
    \* with the mutex held.
    /\ pc[t] = "bi_call"
    /\ mutex = t
    /\ pc' = [pc EXCEPT ![t] = "b_check"]
    /\ UNCHANGED <<mutex, ctl, running, pauseReq, cancelReq, exclop,
                   exclAcq, isResume, bret, paused>>

B_EntryCheck(t) ==
    \* internal: volumes.c:4995-4999. A pending pause or cancel request
    \* makes the call fail with -EINVAL through out: (5161), which for a
    \* resume resets the balance state.
    /\ pc[t] = "b_check"
    /\ mutex = t
    /\ pc' = [pc EXCEPT ![t] = IF pauseReq > 0 \/ cancelReq > 0
                                  THEN (IF isResume[t] THEN "b_out_reset" ELSE "b_out_finish")
                                  ELSE "b_setup"]
    /\ bret' = [bret EXCEPT ![t] = IF pauseReq > 0 \/ cancelReq > 0 THEN "einval" ELSE "none"]
    /\ UNCHANGED <<mutex, ctl, running, pauseReq, cancelReq, exclop,
                   exclAcq, isResume, paused>>

B_OutResetEnter(t) ==
    \* observable: ResetBalanceState_Enter, from out: at volumes.c:5163
    \* (resume only). balance_ctl = NULL at 4133; 4130 asserts it was set.
    /\ pc[t] = "b_out_reset"
    /\ mutex = t
    /\ ctl' = FALSE
    /\ pc' = [pc EXCEPT ![t] = "b_out_reset_done"]
    /\ UNCHANGED <<mutex, running, pauseReq, cancelReq, exclop, exclAcq,
                   isResume, bret, paused>>

B_OutResetDone(t) ==
    \* observable: ResetBalanceState_Done (the balance item is deleted).
    /\ pc[t] = "b_out_reset_done"
    /\ mutex = t
    /\ pc' = [pc EXCEPT ![t] = "b_out_finish"]
    /\ UNCHANGED <<mutex, ctl, running, pauseReq, cancelReq, exclop,
                   exclAcq, isResume, bret, paused>>

B_OutExclopFinish(t) ==
    \* internal: btrfs_exclop_finish at volumes.c:5166, mutex held.
    /\ pc[t] = "b_out_finish"
    /\ mutex = t
    /\ exclop' = "none"
    /\ pc' = [pc EXCEPT ![t] = "b_ret"]
    /\ UNCHANGED <<mutex, ctl, running, pauseReq, cancelReq, exclAcq,
                   isResume, bret, paused>>

B_Setup(t) ==
    \* observable: BalanceRunning (describe_balance_start_or_resume,
    \* volumes.c:5114). Stands for 5095-5114: insert the balance item,
    \* publish balance_ctl on a new start (5103), set BALANCE_RUNNING
    \* (5113). The BUG_ONs and the ASSERT there are the invariant
    \* NoStartBugOn.
    /\ pc[t] = "b_setup"
    /\ mutex = t
    /\ ctl' = TRUE
    /\ running' = TRUE
    /\ pc' = [pc EXCEPT ![t] = "b_unlock"]
    /\ UNCHANGED <<mutex, pauseReq, cancelReq, exclop, exclAcq, isResume,
                   bret, paused>>

B_Unlock(t) ==
    \* internal: mutex_unlock, volumes.c:5115; __btrfs_balance runs
    \* without it.
    /\ pc[t] = "b_unlock"
    /\ mutex = t
    /\ mutex' = NoTask
    /\ pc' = [pc EXCEPT ![t] = "b_run"]
    /\ UNCHANGED <<ctl, running, pauseReq, cancelReq, exclop, exclAcq,
                   isResume, bret, paused>>

B_RunCanceled(t) ==
    \* internal: __btrfs_balance sees a request at its per-chunk check
    \* (volumes.c:4587-4590), or relocation sees the cancel request
    \* (btrfs_should_cancel_balance, relocation.c:2885), and returns
    \* -ECANCELED. Lockless reads of the two counters.
    /\ pc[t] = "b_run"
    /\ pauseReq > 0 \/ cancelReq > 0
    /\ pc' = [pc EXCEPT ![t] = "b_relock"]
    /\ bret' = [bret EXCEPT ![t] = "canceled"]
    /\ UNCHANGED <<mutex, ctl, running, pauseReq, cancelReq, exclop,
                   exclAcq, isResume, paused>>

B_RunFinished(t) ==
    \* internal: __btrfs_balance runs out of chunks and returns 0 (or
    \* -ENOSPC, which the code below treats the same way). No guard on
    \* the requests: one may arrive after the last check at 4587.
    /\ pc[t] = "b_run"
    /\ pc' = [pc EXCEPT ![t] = "b_relock"]
    /\ bret' = [bret EXCEPT ![t] = "ok"]
    /\ UNCHANGED <<mutex, ctl, running, pauseReq, cancelReq, exclop,
                   exclAcq, isResume, paused>>

B_Relock(t) ==
    \* internal: mutex_lock, volumes.c:5119, and the test at 5120:
    \* ret == -ECANCELED with a pause request pending means paused.
    /\ pc[t] = "b_relock"
    /\ mutex = NoTask
    /\ mutex' = t
    /\ pc' = [pc EXCEPT ![t] = IF bret[t] = "canceled" /\ pauseReq > 0
                                  THEN "b_exclop_paused" ELSE "b_clear"]
    /\ UNCHANGED <<ctl, running, pauseReq, cancelReq, exclop, exclAcq,
                   isResume, bret, paused>>

B_ExclopPaused(t) ==
    \* observable: ExclopBalance_Paused. btrfs_exclop_balance(
    \* BALANCE_PAUSED), volumes.c:5122, and paused = true (5123).
    /\ pc[t] = "b_exclop_paused"
    /\ mutex = t
    /\ exclop' = "paused"
    /\ pc' = [pc EXCEPT ![t] = "b_clear"]
    /\ paused' = [paused EXCEPT ![t] = TRUE]
    /\ UNCHANGED <<mutex, ctl, running, pauseReq, cancelReq, exclAcq,
                   isResume, bret>>

B_ClearRunning(t) ==
    \* internal: clear_bit(BALANCE_RUNNING), volumes.c:5145, and the
    \* cleanup decision at 5153. This is the line b19c98f237cd changed:
    \* see Cleanup above.
    /\ pc[t] = "b_clear"
    /\ mutex = t
    /\ running' = FALSE
    /\ pc' = [pc EXCEPT ![t] = IF Cleanup(t) THEN "b_reset" ELSE "b_ret"]
    /\ UNCHANGED <<mutex, ctl, pauseReq, cancelReq, exclop, exclAcq,
                   isResume, bret, paused>>

B_ResetEnter(t) ==
    \* observable: ResetBalanceState_Enter, volumes.c:5154.
    /\ pc[t] = "b_reset"
    /\ mutex = t
    /\ ctl' = FALSE
    /\ pc' = [pc EXCEPT ![t] = "b_reset_done"]
    /\ UNCHANGED <<mutex, running, pauseReq, cancelReq, exclop, exclAcq,
                   isResume, bret, paused>>

B_ResetDone(t) ==
    \* observable: ResetBalanceState_Done.
    /\ pc[t] = "b_reset_done"
    /\ mutex = t
    /\ pc' = [pc EXCEPT ![t] = "b_finish"]
    /\ UNCHANGED <<mutex, ctl, running, pauseReq, cancelReq, exclop,
                   exclAcq, isResume, bret, paused>>

B_ExclopFinish(t) ==
    \* internal: btrfs_exclop_finish, volumes.c:5155, mutex held.
    /\ pc[t] = "b_finish"
    /\ mutex = t
    /\ exclop' = "none"
    /\ pc' = [pc EXCEPT ![t] = "b_ret"]
    /\ UNCHANGED <<mutex, ctl, running, pauseReq, cancelReq, exclAcq,
                   isResume, bret, paused>>

BalanceDoneOk(t) ==
    \* observable: Balance_Done. btrfs_balance returned 0 or an error other than the two below.
    \* The wake_up at volumes.c:5158 needs no step: waiters are modelled
    \* as guards on ~running. The mutex is still held.
    /\ pc[t] = "b_ret"
    /\ bret[t] = "ok"
    /\ mutex = t
    /\ pc' = [pc EXCEPT ![t] = "bi_unlock"]
    /\ UNCHANGED <<mutex, ctl, running, pauseReq, cancelReq, exclop,
                   exclAcq, isResume, bret, paused>>

BalanceDoneCanceled(t) ==
    \* observable: Balance_DoneCanceled. btrfs_balance returned -ECANCELED.
    \* The wake_up at volumes.c:5158 needs no step: waiters are modelled
    \* as guards on ~running. The mutex is still held.
    /\ pc[t] = "b_ret"
    /\ bret[t] = "canceled"
    /\ mutex = t
    /\ pc' = [pc EXCEPT ![t] = "bi_unlock"]
    /\ UNCHANGED <<mutex, ctl, running, pauseReq, cancelReq, exclop,
                   exclAcq, isResume, bret, paused>>

BalanceDoneEinval(t) ==
    \* observable: Balance_DoneEinval. btrfs_balance returned -EINVAL from the entry check.
    \* The wake_up at volumes.c:5158 needs no step: waiters are modelled
    \* as guards on ~running. The mutex is still held.
    /\ pc[t] = "b_ret"
    /\ bret[t] = "einval"
    /\ mutex = t
    /\ pc' = [pc EXCEPT ![t] = "bi_unlock"]
    /\ UNCHANGED <<mutex, ctl, running, pauseReq, cancelReq, exclop,
                   exclAcq, isResume, bret, paused>>

(***************************************************************************)
(* btrfs_ioctl_balance, the way out (ioctl.c:3591-3597)                    *)
(***************************************************************************)

BI_Unlock(t) ==
    \* internal: mutex_unlock after btrfs_balance, ioctl.c:3592.
    \* need_unlock is false (3580): the exclusive op was handed over.
    /\ pc[t] = "bi_unlock"
    /\ mutex = t
    /\ mutex' = NoTask
    /\ pc' = [pc EXCEPT ![t] = "bi_ret"]
    /\ UNCHANGED <<ctl, running, pauseReq, cancelReq, exclop, exclAcq,
                   isResume, bret, paused>>

BI_OutUnlock(t) ==
    \* internal: out_unlock without calling btrfs_balance, ioctl.c:3592.
    /\ pc[t] = "bi_out_unlock"
    /\ mutex = t
    /\ mutex' = NoTask
    /\ pc' = [pc EXCEPT ![t] = IF exclAcq[t] THEN "bi_out_finish" ELSE "bi_ret"]
    /\ UNCHANGED <<ctl, running, pauseReq, cancelReq, exclop, exclAcq,
                   isResume, bret, paused>>

BI_OutExclopFinish(t) ==
    \* internal: btrfs_exclop_finish if this call took the exclusive op,
    \* ioctl.c:3593-3594. The mutex is already released.
    /\ pc[t] = "bi_out_finish"
    /\ exclop' = "none"
    /\ pc' = [pc EXCEPT ![t] = "bi_ret"]
    /\ UNCHANGED <<mutex, ctl, running, pauseReq, cancelReq, exclAcq,
                   isResume, bret, paused>>

BalanceIoctlDone(t) ==
    \* observable: BalanceIoctl_Done.
    /\ pc[t] = "bi_ret"
    /\ pc' = [pc EXCEPT ![t] = "idle"]
    /\ exclAcq' = [exclAcq EXCEPT ![t] = FALSE]
    /\ isResume' = [isResume EXCEPT ![t] = FALSE]
    /\ bret' = [bret EXCEPT ![t] = "none"]
    /\ paused' = [paused EXCEPT ![t] = FALSE]
    /\ UNCHANGED <<mutex, ctl, running, pauseReq, cancelReq, exclop>>

(***************************************************************************)
(* btrfs_pause_balance (volumes.c:5287-5314)                               *)
(***************************************************************************)

PauseEnter(t) ==
    \* observable: PauseBalance_Enter. Callers: the BALANCE_CTL ioctl
    \* (ioctl.c:3607), close_ctree (disk-io.c:4411) and remount read-only
    \* (super.c:1378; remount is not modelled).
    /\ pc[t] = "idle"
    /\ pc' = [pc EXCEPT ![t] = "p_check"]
    /\ UNCHANGED <<mutex, ctl, running, pauseReq, cancelReq, exclop,
                   exclAcq, isResume, bret, paused>>

P_Check(t) ==
    \* internal: one mutex section, volumes.c:5291-5299 (or to 5312).
    \* A running balance gets a pause request; anything else is
    \* -ENOTCONN.
    /\ pc[t] = "p_check"
    /\ mutex = NoTask
    /\ pauseReq' = IF ctl /\ running THEN pauseReq + 1 ELSE pauseReq
    /\ pc' = [pc EXCEPT ![t] = IF ctl /\ running THEN "p_wait" ELSE "p_ret_nc"]
    /\ UNCHANGED <<mutex, ctl, running, cancelReq, exclop, exclAcq,
                   isResume, bret, paused>>

P_Wait(t) ==
    \* internal: wait_event(!BALANCE_RUNNING), volumes.c:5301. No mutex.
    /\ pc[t] = "p_wait"
    /\ ~running
    /\ pc' = [pc EXCEPT ![t] = "p_relock"]
    /\ UNCHANGED <<mutex, ctl, running, pauseReq, cancelReq, exclop,
                   exclAcq, isResume, bret, paused>>

P_Relock(t) ==
    \* internal: one mutex section, volumes.c:5304-5312: BUG_ON(running)
    \* (the invariant NoPauseBugOn), drop the pause request.
    /\ pc[t] = "p_relock"
    /\ mutex = NoTask
    /\ pauseReq' = pauseReq - 1
    /\ pc' = [pc EXCEPT ![t] = "p_ret_ok"]
    /\ UNCHANGED <<mutex, ctl, running, cancelReq, exclop, exclAcq,
                   isResume, bret, paused>>

PauseDone(t) ==
    \* observable: PauseBalance_Done (returned 0).
    /\ pc[t] = "p_ret_ok"
    /\ pc' = [pc EXCEPT ![t] = "idle"]
    /\ UNCHANGED <<mutex, ctl, running, pauseReq, cancelReq, exclop,
                   exclAcq, isResume, bret, paused>>

PauseDoneNotConn(t) ==
    \* observable: PauseBalance_DoneNotConn (returned -ENOTCONN).
    /\ pc[t] = "p_ret_nc"
    /\ pc' = [pc EXCEPT ![t] = "idle"]
    /\ UNCHANGED <<mutex, ctl, running, pauseReq, cancelReq, exclop,
                   exclAcq, isResume, bret, paused>>

(***************************************************************************)
(* btrfs_cancel_balance (volumes.c:5316-5363)                              *)
(***************************************************************************)

CancelEnter(t) ==
    \* observable: CancelBalance_Enter (the BALANCE_CTL ioctl,
    \* ioctl.c:3609).
    /\ pc[t] = "idle"
    /\ pc' = [pc EXCEPT ![t] = "c_check"]
    /\ UNCHANGED <<mutex, ctl, running, pauseReq, cancelReq, exclop,
                   exclAcq, isResume, bret, paused>>

C_Check(t) ==
    \* internal: one mutex section, volumes.c:5318-5340 (or to 5345).
    \* No balance_ctl: -ENOTCONN. Otherwise raise the cancel request and
    \* drop the mutex on either branch.
    /\ pc[t] = "c_check"
    /\ mutex = NoTask
    /\ cancelReq' = IF ctl THEN cancelReq + 1 ELSE cancelReq
    /\ pc' = [pc EXCEPT ![t] = IF ~ctl THEN "c_ret_nc"
                                  ELSE IF running THEN "c_wait" ELSE "c_relock_idle"]
    /\ UNCHANGED <<mutex, ctl, running, pauseReq, exclop, exclAcq,
                   isResume, bret, paused>>

C_Wait(t) ==
    \* internal: wait_event(!BALANCE_RUNNING), volumes.c:5341.
    /\ pc[t] = "c_wait"
    /\ ~running
    /\ pc' = [pc EXCEPT ![t] = "c_relock_waited"]
    /\ UNCHANGED <<mutex, ctl, running, pauseReq, cancelReq, exclop,
                   exclAcq, isResume, bret, paused>>

C_RelockWaited(t) ==
    \* internal: mutex_lock after the wait, volumes.c:5343. The running
    \* balance did its own cleanup; nothing more to do here.
    /\ pc[t] = "c_relock_waited"
    /\ mutex = NoTask
    /\ mutex' = t
    /\ pc' = [pc EXCEPT ![t] = "c_fin"]
    /\ UNCHANGED <<ctl, running, pauseReq, cancelReq, exclop, exclAcq,
                   isResume, bret, paused>>

C_RelockIdle(t) ==
    \* internal: mutex_lock on the not-running branch, volumes.c:5350,
    \* and the recheck of balance_ctl at 5352.
    /\ pc[t] = "c_relock_idle"
    /\ mutex = NoTask
    /\ mutex' = t
    /\ pc' = [pc EXCEPT ![t] = IF ctl THEN "c_reset" ELSE "c_fin"]
    /\ UNCHANGED <<ctl, running, pauseReq, cancelReq, exclop, exclAcq,
                   isResume, bret, paused>>

C_ResetEnter(t) ==
    \* observable: ResetBalanceState_Enter, volumes.c:5353: cancel of a
    \* paused balance.
    /\ pc[t] = "c_reset"
    /\ mutex = t
    /\ ctl' = FALSE
    /\ pc' = [pc EXCEPT ![t] = "c_reset_done"]
    /\ UNCHANGED <<mutex, running, pauseReq, cancelReq, exclop, exclAcq,
                   isResume, bret, paused>>

C_ResetDone(t) ==
    \* observable: ResetBalanceState_Done.
    /\ pc[t] = "c_reset_done"
    /\ mutex = t
    /\ pc' = [pc EXCEPT ![t] = "c_finish"]
    /\ UNCHANGED <<mutex, ctl, running, pauseReq, cancelReq, exclop,
                   exclAcq, isResume, bret, paused>>

C_ExclopFinish(t) ==
    \* internal: btrfs_exclop_finish, volumes.c:5354, mutex held.
    /\ pc[t] = "c_finish"
    /\ mutex = t
    /\ exclop' = "none"
    /\ pc' = [pc EXCEPT ![t] = "c_fin"]
    /\ UNCHANGED <<mutex, ctl, running, pauseReq, cancelReq, exclAcq,
                   isResume, bret, paused>>

C_Finish(t) ==
    \* internal: volumes.c:5359-5361: ASSERT(!running) (the invariant
    \* NoCancelAssert), drop the cancel request, unlock.
    /\ pc[t] = "c_fin"
    /\ mutex = t
    /\ mutex' = NoTask
    /\ cancelReq' = cancelReq - 1
    /\ pc' = [pc EXCEPT ![t] = "c_ret_ok"]
    /\ UNCHANGED <<ctl, running, pauseReq, exclop, exclAcq, isResume, bret,
                   paused>>

CancelDone(t) ==
    \* observable: CancelBalance_Done (returned 0).
    /\ pc[t] = "c_ret_ok"
    /\ pc' = [pc EXCEPT ![t] = "idle"]
    /\ UNCHANGED <<mutex, ctl, running, pauseReq, cancelReq, exclop,
                   exclAcq, isResume, bret, paused>>

CancelDoneNotConn(t) ==
    \* observable: CancelBalance_DoneNotConn (returned -ENOTCONN).
    /\ pc[t] = "c_ret_nc"
    /\ pc' = [pc EXCEPT ![t] = "idle"]
    /\ UNCHANGED <<mutex, ctl, running, pauseReq, cancelReq, exclop,
                   exclAcq, isResume, bret, paused>>

(***************************************************************************)
(* Observable / internal partition (names match the bpftrace events)       *)
(***************************************************************************)

Observable(t, a) ==
    CASE a = "BalanceIoctl_Enter"        -> BalanceIoctlEnter(t)
      [] a = "ExclopBalance_Resume"      -> BI_ExclopResume(t)
      [] a = "Balance_Enter"             -> BalanceEnter(t)
      [] a = "ResetBalanceState_Enter"   -> B_OutResetEnter(t) \/ B_ResetEnter(t) \/ C_ResetEnter(t)
      [] a = "ResetBalanceState_Done"    -> B_OutResetDone(t) \/ B_ResetDone(t) \/ C_ResetDone(t)
      [] a = "BalanceRunning"            -> B_Setup(t)
      [] a = "ExclopBalance_Paused"      -> B_ExclopPaused(t)
      [] a = "Balance_Done"              -> BalanceDoneOk(t)
      [] a = "Balance_DoneCanceled"      -> BalanceDoneCanceled(t)
      [] a = "Balance_DoneEinval"        -> BalanceDoneEinval(t)
      [] a = "BalanceIoctl_Done"         -> BalanceIoctlDone(t)
      [] a = "PauseBalance_Enter"        -> PauseEnter(t)
      [] a = "PauseBalance_Done"         -> PauseDone(t)
      [] a = "PauseBalance_DoneNotConn"  -> PauseDoneNotConn(t)
      [] a = "CancelBalance_Enter"       -> CancelEnter(t)
      [] a = "CancelBalance_Done"        -> CancelDone(t)
      [] a = "CancelBalance_DoneNotConn" -> CancelDoneNotConn(t)
      [] OTHER                           -> FALSE

Internal(t) ==
    \/ BI_ExclopStart(t) \/ BI_Lock(t) \/ BI_Check(t) \/ BI_Recheck(t)
    \/ BI_Dispatch(t) \/ B_EntryCheck(t) \/ B_OutExclopFinish(t)
    \/ B_Unlock(t) \/ B_RunCanceled(t) \/ B_RunFinished(t) \/ B_Relock(t)
    \/ B_ClearRunning(t) \/ B_ExclopFinish(t) \/ BI_Unlock(t)
    \/ BI_OutUnlock(t) \/ BI_OutExclopFinish(t) \/ P_Check(t) \/ P_Wait(t)
    \/ P_Relock(t) \/ C_Check(t) \/ C_Wait(t) \/ C_RelockWaited(t)
    \/ C_RelockIdle(t) \/ C_ExclopFinish(t) \/ C_Finish(t)

ObservableNames == {"BalanceIoctl_Enter", "ExclopBalance_Resume",
                    "Balance_Enter", "ResetBalanceState_Enter",
                    "ResetBalanceState_Done", "BalanceRunning",
                    "ExclopBalance_Paused", "Balance_Done",
                    "Balance_DoneCanceled", "Balance_DoneEinval",
                    "BalanceIoctl_Done", "PauseBalance_Enter",
                    "PauseBalance_Done", "PauseBalance_DoneNotConn",
                    "CancelBalance_Enter", "CancelBalance_Done",
                    "CancelBalance_DoneNotConn"}

Next ==
    \E t \in Tasks :
        \/ Internal(t)
        \/ \E a \in ObservableNames : Observable(t, a)

Spec == Init /\ [][Next]_vars

(***************************************************************************)
(* Safety: the kernel's own assertions, stated on the state in which the   *)
(* asserting line is about to run. None of them is set by an action.       *)
(***************************************************************************)

\* fs.c:244, reached from the resume ioctl (ioctl.c:3547):
\* ASSERT(fs_info->exclusive_operation == BTRFS_EXCLOP_BALANCE_PAUSED)
NoResumeAssert ==
    \A t \in Tasks : pc[t] = "bi_exclop_resume" => exclop = "paused"

\* volumes.c:5101 BUG_ON(fs_info->balance_ctl) on a new start, 5106
\* BUG_ON(ret != -EEXIST) on a resume, 5112 ASSERT(!BALANCE_RUNNING)
NoStartBugOn ==
    \A t \in Tasks : pc[t] = "b_setup" => (ctl = isResume[t]) /\ ~running

\* volumes.c:4130 ASSERT(fs_info->balance_ctl) in reset_balance_state
NoResetAssert ==
    \A t \in Tasks : pc[t] \in {"b_out_reset", "b_reset", "c_reset"} => ctl

\* volumes.c:5306 BUG_ON(BALANCE_RUNNING) in pause, after its wait. Stated
\* for the whole time the task waits for the mutex, which is stronger.
NoPauseBugOn ==
    \A t \in Tasks : pc[t] = "p_relock" => ~running

\* volumes.c:5359 ASSERT(!BALANCE_RUNNING) at the end of cancel
NoCancelAssert ==
    \A t \in Tasks : pc[t] = "c_fin" => ~running

KernelAssertions ==
    /\ NoResumeAssert /\ NoStartBugOn /\ NoResetAssert
    /\ NoPauseBugOn /\ NoCancelAssert

\* Not an assertion in the kernel, but what b19c98f237cd restores: with
\* nobody inside a mutex section, a balance that exists and is not running
\* is a paused one, and the exclusive operation says so.
IdleStateConsistent ==
    (mutex = NoTask /\ ctl /\ ~running) => exclop = "paused"

(***************************************************************************)
(* Reachability witness (checked by _resumereset.cfg, expected to fail on  *)
(* the fixed kernel too): a resume that fails the entry check of           *)
(* btrfs_balance (volumes.c:4995-4999) because a pause or cancel request   *)
(* has not been dropped yet leaves through out: and resets the paused      *)
(* balance it was asked to continue. See                                   *)
(* findings/2026-12-balance-resume-during-pause.md.                        *)
(***************************************************************************)
NoResumeResetsPausedBalance ==
    \A t \in Tasks : pc[t] # "b_out_reset"

================================================================================
