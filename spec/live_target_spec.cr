require "./spec_helper"
require "digest/sha256"
require "file_utils"

# The live half: the same transport against a real SSM target. Nothing here
# runs unless the operator names one, because a plain checkout has no AWS
# account and no managed node. The session, the shell preparation, the staged
# bridge, the runner and its status file are all the real ones; only the
# target differs from the hermetic suite.
#
#   OPENRSYNC_SSM_LIVE=1 OPENRSYNC_SSM_TARGET=i-0123456789abcdef0 \
#     OPENRSYNC_SSM_REGION=us-east-2 OPENRSYNC_SSM_PROFILE=test \
#     crystal run spec/all_spec.cr
#
# `OPENRSYNC_SSM_BRIDGE` names the bridge binary to upload (default: the
# sibling shard's `bin/ssm-pipe-bridge`), and `OPENRSYNC_SSM_STAGING_DIR` the
# target directory to stage into (default: /var/tmp).
#
# The smux half is gated separately and needs no bridge at all - that is the
# point of the path. It runs only with `OPENRSYNC_SSM_LIVE_SMUX=1`, a target
# running stock `rsync --daemon` on `OPENRSYNC_SSM_DAEMON_PORT` (default 873)
# serving `OPENRSYNC_SSM_DAEMON_MODULE`, and the usual target/region/profile.
class LiveTargetTest < Minitest::Test
  # Where a session's shell protocol and the bridge can live. A live target
  # must run an SSM agent that is registered as a managed node, and it must
  # carry `rsync` when a caller drives one.
  private def live_settings : Ssm::Settings
    unless ENV["OPENRSYNC_SSM_LIVE"]? == "1"
      skip "set OPENRSYNC_SSM_LIVE=1 and OPENRSYNC_SSM_TARGET to run against a real SSM target"
    end
    target = ENV["OPENRSYNC_SSM_TARGET"]?.presence
    skip "OPENRSYNC_SSM_LIVE=1 needs OPENRSYNC_SSM_TARGET" unless target

    bridge = Bridge.find
    skip "build the bridge first: (cd ../ssm-pipe-bridge && shards build)" unless bridge

    Ssm::Settings.new(target,
      region: ENV["OPENRSYNC_SSM_REGION"]? || "us-east-1",
      profile: ENV["OPENRSYNC_SSM_PROFILE"]?,
      staging_dir: ENV["OPENRSYNC_SSM_STAGING_DIR"]?,
      bridge_path: bridge)
  end

  # Drains the pipe until the target's side ends. Closing the writing side is
  # what tells the bridge the child's stdin is over, so a target that reads
  # until EOF exits and the session closes behind it.
  private def drain(io : Ssm::Pipe, into : IO) : Nil
    buffer = Bytes.new(64 * 1024)
    while (count = io.read(buffer)) > 0
      into.write(buffer[0, count])
    end
  end

  # The whole chain over a real session: prepare the shell, stage the bridge
  # and the runner, launch, and carry bytes in both directions.
  def test_a_stream_survives_a_real_session_in_both_directions
    settings = live_settings
    received = IO::Memory.new
    transport = Ssm::Transport.new(settings)
    begin
      io = transport.open("cat")
      io.write("hello live\n".to_slice)
      io.flush
      io.close_write
      drain(io, received)
      outcome = transport.finish

      assert_equal 0, outcome.status, outcome.stderr
      assert_equal "hello live\n", received.to_s
    ensure
      transport.close
    end
  end

  # The runner's status file is the authority, over a real session as over a
  # stand-in: not every agent delivers an `ExitCode` payload.
  def test_the_command_status_is_read_from_the_runner_file
    settings = live_settings
    transport = Ssm::Transport.new(settings)
    begin
      transport.open("sh -c 'exit 7'")
      outcome = transport.finish

      assert_equal 7, outcome.status
    ensure
      transport.close
    end
  end

  # The smux path against a real target: a port-forwarding session to the
  # daemon's own port, no bridge staged, no shell prepared. Skips silently
  # unless the operator opts in and names a daemon module.
  private def live_smux_settings(path : String?) : Ssm::Settings
    unless ENV["OPENRSYNC_SSM_LIVE_SMUX"]? == "1"
      skip "set OPENRSYNC_SSM_LIVE_SMUX=1 to run the smux path against a real target"
    end
    target = ENV["OPENRSYNC_SSM_TARGET"]?.presence
    skip "OPENRSYNC_SSM_LIVE_SMUX=1 needs OPENRSYNC_SSM_TARGET" unless target
    mod = ENV["OPENRSYNC_SSM_DAEMON_MODULE"]?.presence
    skip "OPENRSYNC_SSM_LIVE_SMUX=1 needs OPENRSYNC_SSM_DAEMON_MODULE" unless mod

    Ssm::Settings.new(target,
      region: ENV["OPENRSYNC_SSM_REGION"]? || "us-east-1",
      profile: ENV["OPENRSYNC_SSM_PROFILE"]?,
      transport_mode: :smux,
      daemon_port: (ENV["OPENRSYNC_SSM_DAEMON_PORT"]?.try(&.to_i?) || Ssm::Settings::DEFAULT_DAEMON_PORT),
      daemon_module: mod,
      daemon_path: path)
  end

  private def smux_options(compressed : Bool) : OpenRsyncCrystalCore::Options
    OpenRsyncCrystalCore::Options.new(recursive: true, preserve_times: true,
      preserve_perms: true, compress: compressed)
  end

  # One push and one pull against the target's stock daemon over smux,
  # compressed: the file that lands back is the file that was sent.
  def test_a_push_and_pull_over_smux_against_a_real_daemon
    settings = live_smux_settings("")
    root = Dir.tempdir
    local_dir = File.join(root, "openrsync-ssm-live-#{Random::Secure.hex(6)}")
    Dir.mkdir_p(local_dir)
    begin
      File.write(File.join(local_dir, "live.txt"), "pushed live over smux\n")
      options = smux_options(true)
      push = Ssm::PortTransport.connect(settings, options, :sender) do |session|
        OpenRsyncCrystalCore::Sender.new(session, options, [File.join(local_dir, "live.txt")]).run
      end
      assert_equal 0, push.status, push.stderr

      dest = File.join(local_dir, "dest")
      Dir.mkdir_p(dest)
      pull_settings = live_smux_settings("live.txt")
      pull = Ssm::PortTransport.connect(pull_settings, options, :receiver) do |session|
        OpenRsyncCrystalCore::Receiver.new(session, options, dest, sources: ["live.txt"]).run
      end
      assert_equal 0, pull.status, pull.stderr
      assert_equal "pushed live over smux\n", File.read(File.join(dest, "live.txt"))
    ensure
      FileUtils.rm_rf(local_dir)
    end
  end

  # The bulk framing the shard ships with is only worth calling measured if a
  # real session carries a stream larger than one frame through it intact.
  def test_the_framing_carries_a_multi_frame_stream_intact
    settings = live_settings
    sent = Bytes.new(1024 * 1024) { |index| (index % 251).to_u8 }
    received = IO::Memory.new
    transport = Ssm::Transport.new(settings)
    begin
      io = transport.open("cat")
      io.write(sent)
      io.flush
      io.close_write
      drain(io, received)
      outcome = transport.finish

      assert_equal 0, outcome.status, outcome.stderr
      assert_equal sent.size, received.size
      # Digests rather than the bytes: a mismatch on a megabyte should print a
      # number, not a megabyte of diff.
      assert_equal Digest::SHA256.hexdigest(sent), Digest::SHA256.hexdigest(received.to_slice)
    ensure
      transport.close
    end
  end
end
