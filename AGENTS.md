# AGENTS.md

Guidance for AI agents working in this repository.

## What this project is

`openrsync-crystal-ssm` is the AWS SSM transport for
[`openrsync-crystal-core`][core]. It opens a Session Manager session through
[`krikri-aws-ssm`][session], stages [`ssm-pipe-bridge`][bridge] on the target
and carries the rsync protocol over the framed pipe the bridge provides. The
workspace plan at `../OPENRSYNC_PLAN.md` (Phase 6) is where this shard's role is
decided.

It is not a native SSH client and not an SSM client: the session comes from
`krikri-aws-ssm`, and the framing comes from `ssm-pipe-bridge`.

## Hard rules

- **No protocol logic here.** The handshake, file list, checksums, sender,
  receiver and the remote argv builder are the core's. This shard carries bytes
  and reports statuses. If something needs to know what a frame means, it
  belongs in core.
- **No session client here.** The Session Manager wire protocol, credentials
  and encryption are `krikri-aws-ssm`'s. `AwsChannel` is a thin adapter and must
  stay thin.
- **Order is the protocol.** prepare (echo off, prompt off, no CR/LF, marker) →
  stage → launch (probe, `stty raw`, start marker) → pump. Binary bytes may not
  be written before the start marker: until `stty raw` the pty is canonical and
  would truncate at `MAX_CANON` and split every LF. Never "simplify" the order.
- **A marker is never one word.** The prepare line is written while the pty
  still echoes, and a launch line can be echoed too, so markers travel as two
  quoted halves and the caller waits for their concatenation.
- **Scripts run in a subshell.** A session's shell is the one the pipe replaces
  later, so an `exit` in a staged script must not end it.
- **Nothing on the protocol stream.** The runner's status goes to a file and the
  bridge's stderr to another; anything printed after the start marker is read as
  protocol data and would break the transfer.
- **Everything staged is checked before it runs.** Per-user tree, symlink and
  ownership checks, content-hashed bridge, `umask 077`, build-beside-and-rename.
  A path a local user planted must never become the binary this runs.
- **Statuses are rsync's and ssh's.** The runner's status file is
  authoritative (the agent does not always deliver `ExitCode`); a missing file
  is 255, the idle cap is 124, an unexecutable bridge 126, a pty that will not
  go raw 125. The reader waits up to 5 s for the file, because the runner
  writes it from its `EXIT` trap after a drain delay and rsync's server leaves
  that window open.
- **The closing frame is best-effort.** A zero-length frame tells the bridge
  its input is over, but rsync's server exits as soon as it has the goodbye and
  the agent then closes the session under it. A dead session there is ignored:
  the status file says how the run ended.
- **The staging check owns only the per-user directory.** `/var/tmp` is
  root-owned on every stock target, so requiring the base to be user-owned made
  the documented default unusable; the base is checked for a symlink only, and
  the per-user directory is checked (and chmodded) after `mkdir`.
- **No `# ameba:disable`, no exclusions.** The hook enforces this.

## Commands

```sh
shards install                        # once per clone
make -C lib/ameba                     # builds lib/ameba/bin/ameba, once
(cd ../ssm-pipe-bridge && shards build)  # the target binary the specs upload
crystal run spec/all_spec.cr          # the suite (minitest fork)
lib/ameba/bin/ameba --no-color        # must be fully clean
crystal tool format --check src spec
shards build                          # bin/openrsync-crystal-ssm
```

Tests use `weirdbricks/minitest.cr` (`v1.8.2-weirdbricks.1`, bumped together
with krikri), **not** std `Spec`. minitest registers tests in-process and runs
them from an `at_exit` hook, so a new spec file has to be required from
`spec/all_spec.cr`.

The suite is hermetic: `spec/transport_spec.cr` stands a local pty in front of
the same scripts a real target runs, so preparing the shell, staging through it,
launching the runner and pumping framed bytes are all real. It needs the bridge
binary built (above) and nothing else - no AWS credentials, no gateway. A live
target is what an opt-in spec would use; none exists yet, and adding one must
skip silently without its environment variable.

## Gates

`git config core.hooksPath .githooks` enables the pre-commit hook: a
`crystal tool format --check src spec` that reports no drift, ameba over the
whole repo, and a warning-free `crystal build --no-codegen` of
`src/openrsync_crystal_ssm.cr`, `src/cli.cr` and `spec/all_spec.cr`. No
exclusions, no inline `# ameba:disable`, deprecations included.

## What is not here yet

- The live half is `spec/live_target_spec.cr`, silent without its variables
  (`OPENRSYNC_SSM_LIVE=1`, `OPENRSYNC_SSM_TARGET`, `OPENRSYNC_SSM_REGION`,
  optional profile/bridge/staging dir). It has been run against the
  `krikri-aws-ssm` terraform target (AL2023, us-east-2) with three live tests
  green; the hermetic suite stays the CI gate.
- `--compress` over SSM: measured, not a gap any more. A 2 MiB repetitive
  tree pushed over a live session at 2,097,850 bytes plain and 455 bytes with
  `-z --compress-choice=zstd`; the pull was 2,097,854 and 459 bytes, contents
  identical. (Over ssh, 2026-12-08: 33.6 MB plain vs 113 KB zlibx on 32 MiB.)
- Resuming a dropped session mid-transfer; the current answer is to fail and let
  rsync's own retry ask again.

[core]: https://github.com/weirdbricks/openrsync-crystal-core
[bridge]: https://github.com/weirdbricks/ssm-pipe-bridge
[session]: https://github.com/weirdbricks/krikri-aws-ssm
