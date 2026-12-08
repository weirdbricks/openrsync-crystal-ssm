module OpenRsyncCrystalSsm
  # Something this transport could not do: no session, a target that cannot
  # stage the bridge, a pipe that died before it carried the protocol. The
  # message is meant for a user, and ssh's 255 is the status a caller turns one
  # into, because that is what a broken transport means to rsync.
  class Error < Exception
  end
end
