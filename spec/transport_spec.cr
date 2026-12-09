require "./spec_helper"
require "file_utils"

class TransportTest < Minitest::Test
  # A staging root under the test's own temp tree, so nothing is left in
  # /var/tmp, and the bridge this repository's sibling shard builds.
  private def with_transport(&)
    root = File.join(Dir.tempdir, "openrsync-ssm-#{Random::Secure.hex(6)}")
    Dir.mkdir_p(root)
    settings = Ssm::Settings.new("i-test", staging_dir: File.join(root, "stage"), bridge_path: Bridge.path)
    begin
      yield settings, root
    ensure
      FileUtils.rm_rf(root)
    end
  end

  # The whole chain: prepare the pty, stage the bridge and the runner, launch
  # the runner, and carry a byte stream to the command and back.
  def test_a_stream_survives_the_session_in_both_directions
    with_transport do |settings, _root|
      received = IO::Memory.new
      transport = Ssm::Transport.new(settings) { LocalChannel.open }
      io = transport.open("cat")
      io.write("hello ".to_slice)
      io.flush
      buffer = Bytes.new(64)
      # One frame carries the whole echo; a second read would wait for bytes
      # that never come.
      count = io.read(buffer)
      received.write(buffer[0, count])
      outcome = transport.finish
      transport.close

      assert_equal 0, outcome.status, outcome.stderr
      assert_equal "hello ", received.to_s
    end
  end

  # The runner records the command's status in a file, and the transport reads
  # it over a fresh session: not every agent delivers an ExitCode payload.
  def test_the_command_status_is_read_from_the_runner_file
    with_transport do |settings, _root|
      transport = Ssm::Transport.new(settings) { LocalChannel.open }
      transport.open("sh -c 'exit 7'")
      outcome = transport.finish
      transport.close

      assert_equal 7, outcome.status
    end
  end

  # A bridge that cannot execute is caught by the probe, before any protocol
  # byte is written, and its status reaches the caller.
  def test_an_unexecutable_bridge_is_reported_before_the_transfer
    with_transport do |settings, root|
      broken = File.join(root, "not-a-bridge")
      File.write(broken, "not a program\n")
      settings = Ssm::Settings.new("i-test", staging_dir: settings.staging_dir,
        bridge_path: broken)

      transport = Ssm::Transport.new(settings) { LocalChannel.open }
      transport.open("cat")
      outcome = transport.finish
      transport.close

      assert_equal Ssm::Transport::BRIDGE_UNEXECUTABLE, outcome.status
      assert_includes outcome.stderr, "cannot execute"
    end
  end

  # A remote command's own diagnostics arrive on stderr, which a session cannot
  # carry beside the protocol: the bridge writes them to a file and the
  # transport reports that file as the outcome's stderr. It is the only channel
  # a peer's refusal ("unknown option", a batch conflict) has, so it has to
  # survive the run.
  def test_the_target_stderr_is_reported_beside_the_status
    with_transport do |settings, _root|
      transport = Ssm::Transport.new(settings) { LocalChannel.open }
      transport.open("sh -c 'printf \"no such option\\n\" >&2; exit 1'")
      outcome = transport.finish
      transport.close

      assert_equal 1, outcome.status
      assert_includes outcome.stderr, "no such option"
    end
  end
end
