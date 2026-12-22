mode induction
horizon 4

states empty, live, released
initial empty
roles caller
counter drops 2

transition acquire: empty -> live by caller
transition release: live -> released by caller inc drops
transition repeat_release: released -> released by caller

forbid drops > 1
forbid_state released when drops == 0
