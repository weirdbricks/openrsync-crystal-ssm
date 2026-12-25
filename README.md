# openrsync-crystal-ssm

The AWS [SSM][ssm] transport for
[`openrsync-crystal-core`][core]: it opens a Session Manager session, stages a
bridge on the target and carries the rsync protocol over it.

An ssh target needs nothing from a transport beyond `ssh`. An SSM target has no
ssh path, so this shard does what ssh would have: it runs the remote
`rsync --server` command and hands the protocol a byte stream. A session's
terminal cannot carry that protocol, which is what [`ssm-pipe-bridge`][bridge]
exists for: the target-side binary gives the command real pipes and frames both
directions.

## What it does, in order

1. **Open a session** through [`krikri-aws-ssm`][session], a native Session
   Manager client (no AWS CLI, no `session-manager-plugin`), with the bulk
   framing that shard measured: 16 KiB chunks and a 256 KiB send window,
   because the service limits messages per second, not bytes.
2. **Prepare the shell**: no echo, no prompt, no history, no CR/LF translation,
   then a marker. Nothing binary may be written before that marker, because
   until then the pty is canonical and would truncate at `MAX_CANON` and split
   every LF. The history file is sent away here because every later line is a
   line typed at this interactive shell, and a shell keeps those: with stock
   defaults a couple of transfers fill `~/.bash_history` and evict the target
   user's own commands.
3. **Stage the bridge and the runner** in a per-user tree under a directory that
   survives a `/tmp` remount, base64 over the session, content-hashed so a newer
   controller never runs a stale bridge. Symlinks and foreign ownership are
   refused before a byte is written.
4. **Launch the runner**, which probes the bridge, switches the pty to raw mode
   and prints the start marker — the signal that protocol bytes may flow.
5. **Pump the protocol**: writes are the client's frames (a 4-byte big-endian
   length and the bytes), reads are the bridge's padded frames, and a
   zero-length frame closes the child's stdin.
6. **Report the status** the runner's `EXIT` trap wrote to a file, read over a
   fresh session: not every agent delivers an `ExitCode` payload. A missing file
   falls back to ssh's 255, and the idle cap reports rsync's own 124.

## The smux path

Against a target running its own `rsync --daemon`, none of the pty work is
needed: a port-forwarding session carries multiplexed smux streams over the
same data channel, and the agent dials the daemon's port for each one. No
binary is staged, no shell is prepared, no exit status is read from a file —
the stream *is* a daemon connection. This shard runs the daemon preamble
(banner answered with itself, module name, the core's `--server` words,
`@RSYNCD: OK`) — captured byte-for-byte from stock rsync 3.5.0 and pinned
in `spec/port_transport_spec.cr` against a real local daemon — and the
bridge path remains the fallback for targets with no daemon listening.
One boundary is measured, not assumed: a daemon does not speak the
ssh-mode version exchange the core's `Handshake.client` implements (it
sends its flag varint first and reads the client's version after), and
the core has no daemon-mode client handshake yet. Adding protocol logic
here would break this shard's hard rule, so the bytes after
`@RSYNCD: OK` are core's to grow; until then this path carries the
preamble and the stream, and issue #2's live push/pull acceptance stays
owed on a core daemon handshake, not claimed here.

```crystal
settings = OpenRsyncCrystalSsm::Settings.new("i-0123456789abcdef0",
  region: "eu-west-1", daemon_port: 873, daemon_module: "tree", daemon_path: "dl/")

outcome = OpenRsyncCrystalSsm::PortTransport.connect(settings, options, :sender) do |io|
  # io is a plain forwarded stream, preamble already exchanged; the caller
  # drives the protocol on it (see the boundary above).
end
```

Naming a `daemon_module` selects this path; `transport_mode: :bridge` or
`:smux` says it outright. A refused dial or an `@ERROR:` answer reports at
ssh's 255 with the daemon's own text. `--rsh` mode carries the same choice
as `"transport_mode":"smux"` (or just the module) in its settings JSON.

## Usage

```crystal
require "openrsync-crystal-ssm"

settings = OpenRsyncCrystalSsm::Settings.new("i-0123456789abcdef0", region: "eu-west-1")

# What the remote end runs, built by the core and quoted for the target's
# shell: `:receiver` is *this* side's role, so a pull names the remote sources.
line = OpenRsyncCrystalSsm::Command.build(options, :receiver,
  sources: ["/srv/src/"], protocol: 31)

outcome = OpenRsyncCrystalSsm::Transport.connect(settings, line.command) do |io|
  # io is the stream the core speaks on; a Receiver writes to it, a Sender reads.
end

raise "rsync failed: #{outcome.stderr}" unless outcome.ok?
```

`Settings` carries the target, region, profile, SSM document, endpoint override,
the idle timeout, and the two bulk values (`chunk_size`,
`send_window_bytes`). `bridge_path` names the target binary to upload, which is
`bin/ssm-pipe-bridge` beside this program by default.

## The remote command line

Two things write one. rsync builds its own for a `--rsh` transport and hands it
over already quoted for a login shell, and that string is spliced verbatim. A
library caller has no rsync to do it, so `Command.build` asks the core for the
argv — `ServerArgs`, openrsync's `fargs_cmdline()` — and quotes each word for
the target's shell, because a session's shell is what splits it again.

Which options are this shard's business is decided by what a *session* is, not
by what a *file* is. The ones that change how the connection is framed travel
through here, spelled as stock rsync 3.5.0 spells them (measured through a
logging stand-in for ssh):

- **`--inc-recursive`** is the `i` letter in the `-e` capability string, and it
  is what asks the peer for a chunked file list. `Command.build` leaves the
  answer to `Options#inc_recurse?` — rsync's own `set_allow_inc_recurse()`,
  which disarms it for a delete timing or a file-list shape that cannot take a
  list arriving mid-transfer — and `Line#inc_recurse?` reports what was used,
  because the session has to be built with the same answer
  (`Session.new(inc_recurse_requested:)`).
- **`--secluded-args`** (`-s`) stops the command line at the letter: the full
  stop and the paths travel over the connection instead, which is
  `Line#arguments`, to be handed to the core's `Handshake.client(arguments:)`.
  Nothing about it reaches a target shell.
- **a named `--checksum-choice`** is a word the core writes from
  `Options#checksum_choice` (and naming one drops the `v` letter that would
  otherwise ask for the name lists); the transfer then sizes every digest from
  the name it settled on.

Everything else the core carries is a file's business, and crosses this shard as
opaque protocol bytes or as words the peer's own parser reads: far-end
`--files-from` lists, xattr filter rules, `--fsync`, `--preallocate`,
`--open-noatime`, `--max-alloc`, `--log-file`, `--out-format`, the file-list
shape options, `--append`, `--delay-updates`, batch files and the ACL half of
`--fake-super`. Two of them are worth knowing about because a session is what
makes them possible: `--secluded-args` and `--files-from=-` both read from the
server's own stdin, which is exactly the real pipe the bridge gives it — a
terminal alone could not carry them.

## Remote-shell mode

rsync builds its own remote command line, so it needs a `--rsh` value:

```sh
OPENRSYNC_SSM_SETTINGS='{"target":"i-0123456789abcdef0","region":"eu-west-1"}' \
  rsync -a --rsh 'openrsync-crystal-ssm __ssm_rsync_rsh' /srv/src/ host:/srv/dest/
```

The first word is the target, the rest is the command rsync would have run
remotely. The settings travel in the environment, because rsync spawns its rsh
with no arguments of ours — so nothing secret reaches a command line or a log.

## Commands

```sh
shards install                        # once per clone
make -C lib/ameba                     # builds lib/ameba/bin/ameba, once
crystal run spec/all_spec.cr          # the suite; needs the sibling bridge binary
lib/ameba/bin/ameba --no-color        # lint: must be fully clean
crystal tool format --check src spec  # format gate
shards build                          # bin/openrsync-crystal-ssm
```

The suite needs no gateway: it stands a local pty in front of the same scripts a
real target runs, so preparing the shell, staging through it, launching the
runner and pumping framed bytes are all exercised for real. It looks for the
bridge beside this checkout and beside the checkout a git worktree of it belongs
to; `OPENRSYNC_SSM_BRIDGE` names one anywhere else. The live half is
opt-in:

```sh
OPENRSYNC_SSM_LIVE=1 OPENRSYNC_SSM_TARGET=i-0123456789abcdef0 \
  OPENRSYNC_SSM_REGION=us-east-2 OPENRSYNC_SSM_PROFILE=test \
  crystal run spec/all_spec.cr
```

It opens real sessions against the named managed node: a stream round trip,
the runner's status file, and a 1 MiB stream through the bulk framing. It has
been run against the `krikri-aws-ssm` terraform target (AL2023, us-east-2).
`OPENRSYNC_SSM_BRIDGE` overrides the uploaded bridge (default: the sibling
shard's `bin/ssm-pipe-bridge`) and `OPENRSYNC_SSM_STAGING_DIR` the target
directory (default: `/var/tmp`). It skips silently without its variables.

The bridge binary is built by the sibling shard:

```sh
(cd ../ssm-pipe-bridge && shards build)
```

## Quality gates

Every commit must have the formatter clean, ameba clean (no exclusions, no
inline `# ameba:disable`) and be compiler-warning-free, deprecations included.
A pre-commit hook enforces all three; enable it once per clone with
`git config core.hooksPath .githooks`.

## License

ISC; see `LICENSE` and `NOTICE`. The dependencies keep their own licenses:
`krikri-aws-ssm` is MIT, `ssm-pipe-bridge` and the core are ISC.

[ssm]: https://docs.aws.amazon.com/systems-manager/latest/userguide/session-manager.html
[core]: https://github.com/weirdbricks/openrsync-crystal-core
[bridge]: https://github.com/weirdbricks/ssm-pipe-bridge
[session]: https://github.com/weirdbricks/krikri-aws-ssm
