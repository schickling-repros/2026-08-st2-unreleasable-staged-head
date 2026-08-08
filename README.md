# st2 — a staged DING head that is not an archived message is never released

`flush_pending` releases a staged head whose payload a maintained adapter has positively proven gone
only when that head is archived — the fix from #152. Every other head kind reaching the same state
stays staged for the life of the sidecar, is never re-pasted, and holds the FIFO behind it.

The escape that would otherwise cover this is unreachable in production: `retry_staged_with_window`
returns only `Delivered`, `Staged` or `NotRetained`, so `flush_pending`'s `Deferred if was_staged`
arm — the one that pops a head which is not in the inbox — is dead code for `PtyPoker`.

Put the other way round: **positive proof that the payload is gone is the terminal state, while
ambiguity would have released it.** That is inverted with respect to the fail-closed handling
elsewhere in the file.

## Reproduction

```sh
nix run github:schickling-repros/2026-08-st2-unreleasable-staged-head
```

About three minutes. Private `PTY_ROOT`, bus root and `XDG_STATE_HOME` under `$TMPDIR`, removed on
exit.

## What it runs

One synthetic Claude-shaped pane whose composer is empty and parseable — the state that makes the
adapter return `NotRetained` rather than the fail-closed `Unproven`. Two arms at one pinned
revision. **The only variable is the kind of head.**

| arm | head | after the payload is gone | control: archive the head |
| --- | --- | --- | --- |
| 1 | unread `Message` | sealed, later message never transported | **releases** — #152 working |
| 2 | `Adopted` | sealed | **still sealed** |

Arm 2's head is produced the way the field produces one: the message exists, its exact notice is
already on screen, and a sidecar starts. `adopt_staged` matches the on-screen text and
`push_front`es an `Adopted` notice. `Adopted::is_archived()` returns `false` unconditionally, so the
release arm can never fire for it no matter what the agent archives. That is not a contrived setup —
it is what any sidecar restart produces when the previous generation left a payload in the composer.

## Expected

Either the head is released and the queue advances, or the sidecar records why it will not.

## Actual

```
ARM=1-unread-message-head
ARM1_BASELINE_LATER_TRANSPORTS=0
ARM1_BASELINE_HEAD_REPASTES=0
ARM1_BASELINE_RESULT=RED
ARM1_CONTROL_ARCHIVED_LATER_TRANSPORTS=1
ARM1_CONTROL_ARCHIVED_RESULT=GREEN_RELEASES

ARM=2-adopted-head
ARM2_BASELINE_RECOVERY_TRANSPORTS=0
ARM2_BASELINE_LATER_TRANSPORTS=0
ARM2_BASELINE_RESULT=RED
ARM2_CONTROL_ARCHIVED_LATER_TRANSPORTS=0
ARM2_CONTROL_ARCHIVED_RESULT=RED_STILL_SEALED
ARM2_POSITIVE_CONTROL_RESTARTED_TRANSPORTS=1
ARM2_POSITIVE_CONTROL_RESULT=GREEN_PANE_ACCEPTS_PASTE
```

## Three controls, because two zeros are not evidence on their own

- **Arm 1's archive releases.** The instrument can see a release when one happens, so arm 2's
  silence is a property of the head kind and not of a blind harness.
- **Arm 2's setup is asserted before anything downstream is read.** If adoption had not happened the
  head would be the Recovery notice, which is not staged and *would* be pasted against a positively
  empty idle composer. A recovery transport there aborts the run as `INCONCLUSIVE` — a null from a
  setup that never took is not a refutation.
- **Arm 2 ends by restarting the sidecar** against the same pane, the same screen and the same
  still-undelivered message. The queue advances immediately. So the pane was always paste-accepting
  and the head's ownership was the entire obstacle.

Each arm also fails closed if the sidecar made fewer than two composer observations during its
window, if the realized `st2` is not the pinned revision, or if the sidecar log contains any error
line — the last of which would mean the run took some other path, such as a `pty` command timeout.

## What this does not show

- The fixture does not read its stdin, so it never renders a pasted notice and never accepts one.
  Assertions are on **transport** — whether st2 pastes at all — not on end-to-end delivery.
- It does not identify a first-bad commit and does not test any proposed fix.
- It reproduces the queue-policy behaviour. It is not evidence about how often real panes lose a
  staged payload; that is a separate question this repository does not answer.

## Versions

- st2: `3e0129434ac214d46fc4cace94c7086ec486302f`
- pty: `504ac7332895fe1fa3767b530dcd99f091f56cda`
- platform: `x86_64-linux`

## Related issues

- Filed as https://github.com/compoundingtech/st2/issues/206
- Neighbour, a different defect: https://github.com/compoundingtech/st2/issues/200
- Closed precursor, the archived case arm 1 shows working: #151 / #152
