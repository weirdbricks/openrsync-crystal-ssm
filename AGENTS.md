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
- **The command line is the core's, quoted here.** `Command` asks
  `ServerArgs.build` for the words and adds only the quoting the target's shell
  needs. Never spell `--server` flags in this shard, and never re-spell a word
  the core wrote: rsync's own line, which arrives through `--rsh`, is spliced
  byte for byte.
- **A transport forwards framing, not metadata.** The options that change how
  the connection is carried are this shard's business and are forwarded as stock
  rsync 3.5.0 writes them: `--inc-recursive` (the `i` letter, paired with
  `Session.new(inc_recurse_requested:)` through `Command::Line#inc_recurse?`)
  and `--secluded-args` (which stops the line at `-s` and moves the rest onto
  the connection, into `Command::Line#arguments`). A named
  `--checksum-choice` is the core's word. Everything else the core gained -
  `--files-from`, xattr filters, `--fsync`/`--preallocate`/`--open-noatime`/
  `--max-alloc`/`--log-file`/`--out-format`, the file-list shape options,
  `--append`, `--delay-updates`, batch files, the ACL half of `--fake-super` -
  is a file's business and crosses this shard as opaque bytes.
- **No session client here.** The Session Manager wire protocol, credentials
  and encryption are `krikri-aws-ssm`'s. `AwsChannel` is a thin adapter and must
  stay thin.
- **Order is the protocol.** prepare (echo off, prompt off, no history, no CR/LF,
  marker) → stage → launch (probe, `stty raw`, start marker) → pump. Binary
  bytes may not be written before the start marker: until `stty raw` the pty is
  canonical and would truncate at `MAX_CANON` and split every LF. Never
  "simplify" the order. The prepare line is written first because every later
  line is a line typed at an interactive shell; it is where `HISTFILE` is sent
  away, so nothing this shard types lands in the target user's `~/.bash_history`.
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
crystal run spec/all_spec.cr          # the suite (minitest fork); the bridge is
                                      # found beside this checkout or named in
                                      # OPENRSYNC_SSM_BRIDGE
lib/ameba/bin/ameba --no-color        # must be fully clean
crystal tool format --check src spec
shards build                          # bin/openrsync-crystal-ssm
```

Tests use `weirdbricks/minitest.cr` (`v1.8.2-weirdbricks.1`, bumped together
with krikri), **not** std `Spec`. minitest registers tests in-process and runs
them from an `at_exit` hook, so a new spec file has to be required from
`spec/all_spec.cr`.

The suite is hermetic: `spec/spec_helper.cr` carries a `LocalChannel` that stands
a local pty in front of the same scripts a real target runs, so preparing the
shell, staging through it, launching the runner and pumping framed bytes are all
real. It needs the bridge binary built (above) and nothing else - no AWS
credentials, no gateway. `spec/remote_line_spec.cr` also runs the stock `rsync`
binary locally (through a logging stand-in for ssh) and skips itself when there
is none. The one live spec is `spec/live_target_spec.cr`; it skips silently
without its environment variables.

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
- The chunked file list `--inc-recursive` asks for has not been run over a live
  session yet. It is carried the same way as everything else - opaque protocol
  bytes - and the remote command line and the session's own answer are paired
  through `Command::Line#inc_recurse?`, but the measurement over a real agent is
  still owed.
- `spec/remote_line_spec.cr` measures the remote command lines stock rsync
  writes with a logging stand-in for ssh and drives them through a stand-in
  session; it skips itself when `rsync` is not on `PATH`. The suite still needs
  no gateway.
- `shard.lock` pins the core by branch (`main`) until a release carries
  the daemon-mode handshake (core #298); switch the pin to that release's
  version when it publishes.

[core]: https://github.com/weirdbricks/openrsync-crystal-core
[bridge]: https://github.com/weirdbricks/ssm-pipe-bridge
[session]: https://github.com/weirdbricks/krikri-aws-ssm

- The smux path (`PortTransport`) is the daemon variant of the same
  transport: a port-forwarding session's stream to the target's rsync daemon
  port, no bridge staged and nothing uploaded. It is selected by naming a
  `daemon_module` (or `transport_mode: :smux`); the bridge path stays the
  fallback and the default. The daemon-mode exchange itself is the core's
  `Handshake.daemon_client` (core #298, on `main` - this shard pins the core
  by branch until a release carries it); this shard supplies only the words
  (`ServerArgs.daemon_words`) and the stream. The hermetic spec pushes and
  pulls against a local stock daemon over a mux pair, plain and `-z`. The
  live half has now been measured too (2026-12-25): `spec/live_target_spec.cr`'s
  smux test, gated on `OPENRSYNC_SSM_LIVE_SMUX=1` with `OPENRSYNC_SSM_TARGET`,
  `OPENRSYNC_SSM_DAEMON_MODULE` and optional `OPENRSYNC_SSM_DAEMON_PORT`,
  pushed and pulled compressed against stock rsync 3.5.2's daemon on the
  krikri terraform target (AL2023, us-east-2) over a real port-forwarding
  session, contents identical, nothing staged on the target. The terraform
  there now installs the daemon in user_data; note its module tree must be
  writable by the daemon's dropped user (`nobody`) or transfers fail with
  Permission denied. There is no staging on this path to assert against.
