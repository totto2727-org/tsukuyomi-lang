------------------------ MODULE mn_scheduler_wakeup ------------------------
EXTENDS FiniteSets

CONSTANTS
    Workers,    \* Set of OS worker threads, e.g. {w1, w2}
    Main,       \* Main fiber running @fiber.zip(Child1, Child2)
    Child1,     \* Left child fiber
    Child2      \* Right child fiber

Fibers == {Main, Child1, Child2}
Children == {Child1, Child2}
OtherChild(c) == IF c = Child1 THEN Child2 ELSE Child1

VARIABLES
    wState,      \* [Workers -> {"Idle", "Running", "PostSwitch", "Parked", "Shutdown"}]
    wFiber,      \* [Workers -> Fibers \cup {"None"}]
    fState,      \* [Fibers -> {"Init", "Queued", "Running", "Yielding", "ParkedTimer", "WaitingJoin", "Done"}]
    fParkKind,   \* [Fibers -> {"None", "Requeue", "Timer", "Join", "Done"}]
    fJoinTarget, \* [Fibers -> Fibers \cup {"None"}]
    fWaiter,     \* [Fibers -> Fibers \cup {"None"}]
    fFinished,   \* [Fibers -> BOOLEAN]
    fCancelled,  \* [Fibers -> BOOLEAN]
    fFailed,     \* [Fibers -> BOOLEAN]
    fYielded,    \* [Fibers -> BOOLEAN]
    fSlept,      \* [Fibers -> BOOLEAN]
    mainPhase,   \* {"Start", "Join1", "Join2", "Complete"}
    runQueue,    \* SUBSET Fibers
    timerHeap,   \* SUBSET Fibers
    shutdown     \* BOOLEAN

vars == <<
    wState, wFiber, fState, fParkKind, fJoinTarget, fWaiter,
    fFinished, fCancelled, fFailed, fYielded, fSlept,
    mainPhase, runQueue, timerHeap, shutdown
>>

Init ==
    /\ wState = [w \in Workers |-> "Idle"]
    /\ wFiber = [w \in Workers |-> "None"]
    /\ fState = [f \in Fibers |-> IF f = Main THEN "Queued" ELSE "Init"]
    /\ fParkKind = [f \in Fibers |-> "None"]
    /\ fJoinTarget = [f \in Fibers |-> "None"]
    /\ fWaiter = [f \in Fibers |-> "None"]
    /\ fFinished = [f \in Fibers |-> FALSE]
    /\ fCancelled = [f \in Fibers |-> FALSE]
    /\ fFailed = [f \in Fibers |-> FALSE]
    /\ fYielded = [f \in Fibers |-> FALSE]
    /\ fSlept = [f \in Fibers |-> FALSE]
    /\ mainPhase = "Start"
    /\ runQueue = {Main}
    /\ timerHeap = {}
    /\ shutdown = FALSE

\* Worker parks on run_cv when runQueue is empty and not shutting down.
WorkerPark(w) ==
    /\ wState[w] = "Idle"
    /\ runQueue = {}
    /\ ~shutdown
    /\ wState' = [wState EXCEPT ![w] = "Parked"]
    /\ UNCHANGED <<wFiber, fState, fParkKind, fJoinTarget, fWaiter,
                   fFinished, fCancelled, fFailed, fYielded, fSlept,
                   mainPhase, runQueue, timerHeap, shutdown>>

\* Worker dequeues a runnable fiber and switches onto its stack.
WorkerWakeAndDequeue(w, f) ==
    /\ wState[w] \in {"Idle", "Parked"}
    /\ f \in runQueue
    /\ wState' = [wState EXCEPT ![w] = "Running"]
    /\ wFiber' = [wFiber EXCEPT ![w] = f]
    /\ runQueue' = runQueue \ {f}
    /\ fState' = [fState EXCEPT ![f] = "Running"]
    /\ fParkKind' = [fParkKind EXCEPT ![f] = "None"]
    /\ UNCHANGED <<fJoinTarget, fWaiter, fFinished, fCancelled, fFailed,
                   fYielded, fSlept, mainPhase, timerHeap, shutdown>>

\* Worker observes shutdown with empty runQueue and exits cleanly.
WorkerShutdown(w) ==
    /\ wState[w] \in {"Idle", "Parked"}
    /\ shutdown
    /\ runQueue = {}
    /\ wState' = [wState EXCEPT ![w] = "Shutdown"]
    /\ UNCHANGED <<wFiber, fState, fParkKind, fJoinTarget, fWaiter,
                   fFinished, fCancelled, fFailed, fYielded, fSlept,
                   mainPhase, runQueue, timerHeap, shutdown>>

\* Main spawns Child1 and Child2 via @fiber.zip and enqueues both.
MainSpawnChildren(w) ==
    /\ wState[w] = "Running"
    /\ wFiber[w] = Main
    /\ mainPhase = "Start"
    /\ fState' = [fState EXCEPT ![Child1] = "Queued", ![Child2] = "Queued"]
    /\ runQueue' = runQueue \cup {Child1, Child2}
    /\ mainPhase' = "Join1"
    /\ UNCHANGED <<wState, wFiber, fParkKind, fJoinTarget, fWaiter,
                   fFinished, fCancelled, fFailed, fYielded, fSlept,
                   timerHeap, shutdown>>

\* Main checks target->finished under join_mu: fast path when target already finished.
MainJoinFast(w, target) ==
    /\ wState[w] = "Running"
    /\ wFiber[w] = Main
    /\ ((mainPhase = "Join1" /\ target = Child1) \/ (mainPhase = "Join2" /\ target = Child2))
    /\ fFinished[target]
    /\ mainPhase' = IF mainPhase = "Join1" THEN "Join2" ELSE "Complete"
    /\ UNCHANGED <<wState, wFiber, fState, fParkKind, fJoinTarget, fWaiter,
                   fFinished, fCancelled, fFailed, fYielded, fSlept,
                   runQueue, timerHeap, shutdown>>

\* Main checks target->finished: not done, yields to scheduler with PARK_JOIN.
MainJoinSlow(w, target) ==
    /\ wState[w] = "Running"
    /\ wFiber[w] = Main
    /\ ((mainPhase = "Join1" /\ target = Child1) \/ (mainPhase = "Join2" /\ target = Child2))
    /\ ~fFinished[target]
    /\ fState' = [fState EXCEPT ![Main] = "Yielding"]
    /\ fParkKind' = [fParkKind EXCEPT ![Main] = "Join"]
    /\ fJoinTarget' = [fJoinTarget EXCEPT ![Main] = target]
    /\ wState' = [wState EXCEPT ![w] = "PostSwitch"]
    /\ UNCHANGED <<wFiber, fWaiter, fFinished, fCancelled, fFailed,
                   fYielded, fSlept, mainPhase, runQueue, timerHeap, shutdown>>

\* Main finishes after joining both children.
MainFinish(w) ==
    /\ wState[w] = "Running"
    /\ wFiber[w] = Main
    /\ mainPhase = "Complete"
    /\ fState' = [fState EXCEPT ![Main] = "Yielding"]
    /\ fParkKind' = [fParkKind EXCEPT ![Main] = "Done"]
    /\ wState' = [wState EXCEPT ![w] = "PostSwitch"]
    /\ UNCHANGED <<wFiber, fJoinTarget, fWaiter, fFinished, fCancelled, fFailed,
                   fYielded, fSlept, mainPhase, runQueue, timerHeap, shutdown>>

\* Child yields cooperatively (safepoint) to scheduler stack with PARK_REQUEUE.
ChildYieldRequeue(w, c) ==
    /\ wState[w] = "Running"
    /\ wFiber[w] = c
    /\ c \in Children
    /\ ~fCancelled[c]
    /\ ~fYielded[c]
    /\ fYielded' = [fYielded EXCEPT ![c] = TRUE]
    /\ fState' = [fState EXCEPT ![c] = "Yielding"]
    /\ fParkKind' = [fParkKind EXCEPT ![c] = "Requeue"]
    /\ wState' = [wState EXCEPT ![w] = "PostSwitch"]
    /\ UNCHANGED <<wFiber, fJoinTarget, fWaiter, fFinished, fCancelled, fFailed,
                   fSlept, mainPhase, runQueue, timerHeap, shutdown>>

\* Child sleeps on timer heap via PARK_TIMER.
ChildYieldTimer(w, c) ==
    /\ wState[w] = "Running"
    /\ wFiber[w] = c
    /\ c \in Children
    /\ ~fCancelled[c]
    /\ ~fSlept[c]
    /\ fSlept' = [fSlept EXCEPT ![c] = TRUE]
    /\ fState' = [fState EXCEPT ![c] = "Yielding"]
    /\ fParkKind' = [fParkKind EXCEPT ![c] = "Timer"]
    /\ wState' = [wState EXCEPT ![w] = "PostSwitch"]
    /\ UNCHANGED <<wFiber, fJoinTarget, fWaiter, fFinished, fCancelled, fFailed,
                   fYielded, mainPhase, runQueue, timerHeap, shutdown>>

\* Child completes Ok or Cancelled and yields with PARK_DONE.
ChildFinishOkOrCancelled(w, c) ==
    /\ wState[w] = "Running"
    /\ wFiber[w] = c
    /\ c \in Children
    /\ fState' = [fState EXCEPT ![c] = "Yielding"]
    /\ fParkKind' = [fParkKind EXCEPT ![c] = "Done"]
    /\ wState' = [wState EXCEPT ![w] = "PostSwitch"]
    /\ UNCHANGED <<wFiber, fJoinTarget, fWaiter, fFinished, fCancelled, fFailed,
                   fYielded, fSlept, mainPhase, runQueue, timerHeap, shutdown>>

\* Child completes Err, sets sibling's cancel flag, and yields with PARK_DONE.
ChildFinishErr(w, c) ==
    /\ wState[w] = "Running"
    /\ wFiber[w] = c
    /\ c \in Children
    /\ ~fCancelled[c]
    /\ fFailed' = [fFailed EXCEPT ![c] = TRUE]
    /\ fCancelled' = [fCancelled EXCEPT ![OtherChild(c)] = TRUE]
    /\ fState' = [fState EXCEPT ![c] = "Yielding"]
    /\ fParkKind' = [fParkKind EXCEPT ![c] = "Done"]
    /\ wState' = [wState EXCEPT ![w] = "PostSwitch"]
    /\ UNCHANGED <<wFiber, fJoinTarget, fWaiter, fFinished,
                   fYielded, fSlept, mainPhase, runQueue, timerHeap, shutdown>>

\* Post-switch on worker scheduler stack: PARK_REQUEUE.
WorkerPostSwitchRequeue(w) ==
    /\ wState[w] = "PostSwitch"
    /\ LET f == wFiber[w] IN
       /\ fParkKind[f] = "Requeue"
       /\ wState' = [wState EXCEPT ![w] = "Idle"]
       /\ wFiber' = [wFiber EXCEPT ![w] = "None"]
       /\ fState' = [fState EXCEPT ![f] = "Queued"]
       /\ fParkKind' = [fParkKind EXCEPT ![f] = "None"]
       /\ runQueue' = runQueue \cup {f}
       /\ UNCHANGED <<fJoinTarget, fWaiter, fFinished, fCancelled, fFailed,
                      fYielded, fSlept, mainPhase, timerHeap, shutdown>>

\* Post-switch on worker scheduler stack: PARK_TIMER (checks cancel under timer_mu).
WorkerPostSwitchTimer(w) ==
    /\ wState[w] = "PostSwitch"
    /\ LET f == wFiber[w] IN
       /\ fParkKind[f] = "Timer"
       /\ wState' = [wState EXCEPT ![w] = "Idle"]
       /\ wFiber' = [wFiber EXCEPT ![w] = "None"]
       /\ fParkKind' = [fParkKind EXCEPT ![f] = "None"]
       /\ IF fCancelled[f]
          THEN /\ fState' = [fState EXCEPT ![f] = "Queued"]
               /\ runQueue' = runQueue \cup {f}
               /\ UNCHANGED timerHeap
          ELSE /\ fState' = [fState EXCEPT ![f] = "ParkedTimer"]
               /\ timerHeap' = timerHeap \cup {f}
               /\ UNCHANGED runQueue
       /\ UNCHANGED <<fJoinTarget, fWaiter, fFinished, fCancelled, fFailed,
                      fYielded, fSlept, mainPhase, shutdown>>

\* Post-switch on worker scheduler stack: PARK_JOIN (double-checks target->finished under join_mu).
WorkerPostSwitchJoin(w) ==
    /\ wState[w] = "PostSwitch"
    /\ LET f == wFiber[w]
           t == fJoinTarget[f]
       IN
       /\ fParkKind[f] = "Join"
       /\ t \in Fibers
       /\ wState' = [wState EXCEPT ![w] = "Idle"]
       /\ wFiber' = [wFiber EXCEPT ![w] = "None"]
       /\ fParkKind' = [fParkKind EXCEPT ![f] = "None"]
       /\ fJoinTarget' = [fJoinTarget EXCEPT ![f] = "None"]
       /\ IF fFinished[t]
          THEN /\ fState' = [fState EXCEPT ![f] = "Queued"]
               /\ runQueue' = runQueue \cup {f}
               /\ UNCHANGED fWaiter
          ELSE /\ fState' = [fState EXCEPT ![f] = "WaitingJoin"]
               /\ fWaiter' = [fWaiter EXCEPT ![t] = f]
               /\ UNCHANGED runQueue
       /\ UNCHANGED <<fFinished, fCancelled, fFailed, fYielded, fSlept,
                      mainPhase, timerHeap, shutdown>>

\* Post-switch on worker scheduler stack: PARK_DONE (marks finished, wakes waiter, shuts down if Main).
WorkerPostSwitchDone(w) ==
    /\ wState[w] = "PostSwitch"
    /\ LET f == wFiber[w]
           waiter == fWaiter[f]
       IN
       /\ fParkKind[f] = "Done"
       /\ wState' = [wState EXCEPT ![w] = "Idle"]
       /\ wFiber' = [wFiber EXCEPT ![w] = "None"]
       /\ fParkKind' = [fParkKind EXCEPT ![f] = "None"]
       /\ fFinished' = [fFinished EXCEPT ![f] = TRUE]
       /\ IF waiter # "None"
          THEN /\ fState' = [fState EXCEPT ![f] = "Done", ![waiter] = "Queued"]
               /\ fWaiter' = [fWaiter EXCEPT ![f] = "None"]
               /\ runQueue' = runQueue \cup {waiter}
          ELSE /\ fState' = [fState EXCEPT ![f] = "Done"]
               /\ UNCHANGED <<fWaiter, runQueue>>
       /\ shutdown' = (shutdown \/ f = Main)
       /\ UNCHANGED <<fJoinTarget, fCancelled, fFailed, fYielded, fSlept,
                      mainPhase, timerHeap>>

\* Timer thread wakes a sleeping or cancelled fiber from timerHeap.
TimerThreadWake(f) ==
    /\ f \in timerHeap
    /\ timerHeap' = timerHeap \ {f}
    /\ fState' = [fState EXCEPT ![f] = "Queued"]
    /\ runQueue' = runQueue \cup {f}
    /\ UNCHANGED <<wState, wFiber, fParkKind, fJoinTarget, fWaiter,
                   fFinished, fCancelled, fFailed, fYielded, fSlept,
                   mainPhase, shutdown>>

\* Clean terminal stuttering once all fibers are done and all workers shut down.
TerminatedStutter ==
    /\ \A f \in Fibers : fState[f] = "Done"
    /\ \A w \in Workers : wState[w] = "Shutdown"
    /\ UNCHANGED vars

Next ==
    \/ \E w \in Workers :
        \/ WorkerPark(w)
        \/ WorkerShutdown(w)
        \/ MainSpawnChildren(w)
        \/ MainFinish(w)
        \/ WorkerPostSwitchRequeue(w)
        \/ WorkerPostSwitchTimer(w)
        \/ WorkerPostSwitchJoin(w)
        \/ WorkerPostSwitchDone(w)
        \/ \E f \in Fibers : WorkerWakeAndDequeue(w, f)
        \/ \E c \in Children :
            \/ MainJoinFast(w, c)
            \/ MainJoinSlow(w, c)
            \/ ChildYieldRequeue(w, c)
            \/ ChildYieldTimer(w, c)
            \/ ChildFinishOkOrCancelled(w, c)
            \/ ChildFinishErr(w, c)
    \/ \E f \in Fibers : TimerThreadWake(f)
    \/ TerminatedStutter

\* Weak fairness on all progress actions (excluding WorkerPark & TerminatedStutter).
Fairness ==
    /\ \A w \in Workers :
        /\ WF_vars(WorkerShutdown(w))
        /\ WF_vars(MainSpawnChildren(w))
        /\ WF_vars(MainFinish(w))
        /\ WF_vars(WorkerPostSwitchRequeue(w))
        /\ WF_vars(WorkerPostSwitchTimer(w))
        /\ WF_vars(WorkerPostSwitchJoin(w))
        /\ WF_vars(WorkerPostSwitchDone(w))
        /\ \A f \in Fibers : WF_vars(WorkerWakeAndDequeue(w, f))
        /\ \A c \in Children :
            /\ WF_vars(MainJoinFast(w, c))
            /\ WF_vars(MainJoinSlow(w, c))
            /\ WF_vars(ChildFinishOkOrCancelled(w, c))
    /\ \A f \in Fibers : WF_vars(TimerThreadWake(f))

Spec == Init /\ [][Next]_vars /\ Fairness

\* ---- Safety Invariants ----

TypeOK ==
    /\ wState \in [Workers -> {"Idle", "Running", "PostSwitch", "Parked", "Shutdown"}]
    /\ wFiber \in [Workers -> Fibers \cup {"None"}]
    /\ fState \in [Fibers -> {"Init", "Queued", "Running", "Yielding", "ParkedTimer", "WaitingJoin", "Done"}]
    /\ fParkKind \in [Fibers -> {"None", "Requeue", "Timer", "Join", "Done"}]
    /\ fJoinTarget \in [Fibers -> Fibers \cup {"None"}]
    /\ fWaiter \in [Fibers -> Fibers \cup {"None"}]
    /\ fFinished \in [Fibers -> BOOLEAN]
    /\ fCancelled \in [Fibers -> BOOLEAN]
    /\ fFailed \in [Fibers -> BOOLEAN]
    /\ fYielded \in [Fibers -> BOOLEAN]
    /\ fSlept \in [Fibers -> BOOLEAN]
    /\ mainPhase \in {"Start", "Join1", "Join2", "Complete"}
    /\ runQueue \subseteq Fibers
    /\ timerHeap \subseteq Fibers
    /\ shutdown \in BOOLEAN

\* At most one worker owns any fiber's stack at any instant, and no fiber is
\* queued or timer-parked while still owned by a worker.
NoStackRace ==
    /\ \A w1, w2 \in Workers :
        (w1 # w2 /\ wFiber[w1] # "None") => wFiber[w1] # wFiber[w2]
    /\ \A f \in Fibers :
        f \in runQueue => (\A w \in Workers : wFiber[w] # f)
    /\ \A f \in Fibers :
        f \in timerHeap => (\A w \in Workers : wFiber[w] # f)

\* Deadlock freedom / no lost wakeup: whenever no worker is executing or in
\* PostSwitch and both runQueue and timerHeap are empty, every fiber must be Done.
NoLostWakeup ==
    ((\A w \in Workers : wState[w] \in {"Idle", "Parked", "Shutdown"})
      /\ runQueue = {}
      /\ timerHeap = {})
    => (\A f \in Fibers : fState[f] = "Done")

\* Structured concurrency: Main never finishes before both children finish.
StructuredMainCompletion ==
    fFinished[Main] => (fFinished[Child1] /\ fFinished[Child2])

\* ---- Liveness Property ----

Termination ==
    <> ((\A f \in Fibers : fState[f] = "Done") /\ (\A w \in Workers : wState[w] = "Shutdown"))

=============================================================================
