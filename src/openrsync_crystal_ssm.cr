require "json"
require "openrsync-crystal-core/openrsync_crystal_core"
require "krikri-aws-ssm"
require "ssm-pipe-bridge"

require "./openrsync_crystal_ssm/errors"
require "./openrsync_crystal_ssm/shell"
require "./openrsync_crystal_ssm/command"
require "./openrsync_crystal_ssm/settings"
require "./openrsync_crystal_ssm/session"
require "./openrsync_crystal_ssm/runner"
require "./openrsync_crystal_ssm/staging"
require "./openrsync_crystal_ssm/pipe"
require "./openrsync_crystal_ssm/port_transport"
require "./openrsync_crystal_ssm/transport"

# The AWS SSM transport for the openrsync Crystal port.
#
# An SSH target needs nothing from a transport beyond `ssh`: rsync builds its
# own remote command. An SSM target has no ssh path, so this shard opens a
# Session Manager session, stages a small bridge on the target and carries the
# rsync protocol over it. The protocol is byte-oriented and a session's pty is
# not, so the bridge gives the remote command real pipes and both directions
# are framed (see `ssm-pipe-bridge` for why the output direction needs a pad).
#
# The core speaks the protocol on any `IO`; this shard hands it one and reports
# the session's exit status, ssh's way. `Command` is the one place the two meet
# at build time: it asks the core what the remote `rsync --server` command line
# is and quotes it for the target's shell.
module OpenRsyncCrystalSsm
  VERSION = "0.2.2"
end
