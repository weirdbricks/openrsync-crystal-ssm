require "./spec_helper"
require "file_utils"

# A session replaced by a local pty running the same shell a real target runs.
# Everything the transport does to a session - preparing it, uploading through
# it, launching the runner, pumping framed bytes - happens here for real, only
# without a gateway in between.
class LocalChannel < Ssm::Channel
  getter master : IO::FileDescriptor

  def initialize(@pty : KrikriAwsSsm::Testing::Pty, @process : Process)
    @master = pty.master
    @buffer = Bytes.new(64 * 1024)
  end

  def self.open : LocalChannel
    pty = KrikriAwsSsm::Testing::Pty.new
    process = Process.new("/bin/bash",
      input: pty.slave, output: pty.slave, error: pty.slave)
    pty.close_slave
    new(pty, process)
  end

  def write(text : String) : Nil
    @master.write(text.to_slice)
    @master.flush
  end

  def read? : Bytes?
    count = @master.read(@buffer)
    return if count.zero?

    @buffer[0, count].dup
  rescue IO::Error
    nil
  end

  def closed? : Bool
    @master.closed?
  end

  # An interactive shell ignores SIGTERM, so ending this stand-in session
  # needs the signal that cannot be ignored.
  def close : Nil
    @process.signal(Signal::KILL) rescue nil
    @process.wait rescue nil
    @pty.close unless @pty.master.closed?
  end
end

class TransportTest < Minitest::Test
  # A staging root under the test's own temp tree, so nothing is left in
  # /var/tmp, and the bridge this repository's sibling shard builds.
  private def with_transport(&)
    root = File.join(Dir.tempdir, "openrsync-ssm-#{Random::Secure.hex(6)}")
    Dir.mkdir_p(root)
    bridge = File.expand_path(File.join(__DIR__, "..", "..", "ssm-pipe-bridge", "bin", "ssm-pipe-bridge"))
    unless File.exists?(bridge)
      raise "build the bridge first: (cd ../ssm-pipe-bridge && shards build)"
    end

    settings = Ssm::Settings.new("i-test", staging_dir: File.join(root, "stage"), bridge_path: bridge)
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
end
