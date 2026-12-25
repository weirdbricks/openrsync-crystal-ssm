require "./spec_helper"
require "file_utils"
require "socket"

# The smux path, stood in locally the way `TransportTest`'s pty stands in the
# bridge path: a mux pair over pipes, with the far end a real rsync daemon on
# a local port - the exact thing the agent dials through on a real target.
# Pinned here: the session factory, the daemon preamble bytes the core
# writes at its default protocol (27: the daemon's banner answered with
# itself, the module name, then `--server` and the rest of the server
# command as LF-terminated words ending in an empty word; at 31 and above
# the same words go NUL-terminated), the refusal reporting through
# `connect` at ssh's 255, and real pushes/pulls through the core's
# daemon-mode handshake over the forwarded stream, plain and `-z`, below
# and above protocol 30. No binary is staged anywhere on this path: the
# only thing the far end runs is the daemon.
class PortTransportTest < Minitest::Test
  MODULE_NAME = "testmod"

  # A smux client over one end of a pipe pair and a server over the other:
  # the shape `SmuxSpecData.pair` uses, so a real daemon can sit behind the
  # server mux the way the agent's dial sits behind a real one.
  private def mux_pair : {KrikriAwsSsm::Smux::Mux, KrikriAwsSsm::Smux::Mux, IO::FileDescriptor, IO::FileDescriptor, IO::FileDescriptor, IO::FileDescriptor}
    client_read, client_write = IO.pipe
    server_read, server_write = IO.pipe
    client = KrikriAwsSsm::Smux::Mux.new(KrikriAwsSsm::Smux::IOTransport.new(client_read, server_write),
      role: KrikriAwsSsm::Smux::Role::Client)
    server = KrikriAwsSsm::Smux::Mux.new(KrikriAwsSsm::Smux::IOTransport.new(server_read, client_write),
      role: KrikriAwsSsm::Smux::Role::Server)
    {client, server, client_read, client_write, server_read, server_write}
  end

  # Forwards every stream the server mux accepts into a TCP connection to
  # the daemon, the way the agent forwards a stream into its dial, and
  # records what the client sent first, for the capture assertion.
  private def forward(server : KrikriAwsSsm::Smux::Mux, port : Int32, sent : IO::Memory) : Nil
    while stream = server.accept_stream
      spawn do
        socket = TCPSocket.new("127.0.0.1", port)
        spawn do
          buffer = Bytes.new(64 * 1024)
          while (count = socket.read(buffer)) > 0
            stream.write(buffer[0, count])
          end
          stream.close
        rescue IO::Error
        end
        buffer = Bytes.new(64 * 1024)
        while (count = stream.read(buffer)) > 0
          sent.write(buffer[0, count])
          socket.write(buffer[0, count])
          socket.flush
        end
        socket.close
      rescue IO::Error
      end
    end
  end

  # A stock rsync daemon on a free port, serving `<root>/tree` as `testmod`.
  private def with_daemon(root : String, &)
    port = unused_port
    config = File.join(root, "rsyncd.conf")
    File.write(config, "[testmod]\n path = #{File.join(root, "tree")}\n read only = no\n")
    Dir.mkdir_p(File.join(root, "tree"))
    process = Process.new("rsync",
      ["--daemon", "--config=#{config}", "--port=#{port}", "--no-detach"],
      error: Process::Redirect::Close)
    begin
      wait_for_port(port)
      yield port
    ensure
      process.terminate rescue nil
      process.wait rescue nil
    end
  end

  private def unused_port : Int32
    server = TCPServer.new("127.0.0.1", 0)
    port = server.local_address.port
    server.close
    port
  end

  private def wait_for_port(port : Int32) : Nil
    deadline = Time.instant + 10.seconds
    loop do
      socket = TCPSocket.new("127.0.0.1", port)
      socket.close
      return
    rescue IO::Error
      raise "the daemon never listened" if Time.instant > deadline
      sleep 20.milliseconds
    end
  end

  # Stock rsync on PATH, or skip: the daemon half of this suite needs the
  # real thing, and a machine without it has nothing to measure.
  private def daemon? : Bool
    Process.find_executable("rsync") ? true : false
  end

  private def transfer_options(compressed : Bool) : OpenRsyncCrystalCore::Options
    OpenRsyncCrystalCore::Options.new(recursive: true, preserve_times: true,
      preserve_perms: true, compress: compressed)
  end

  # One mux pair with its forwarder running, torn down when the block
  # returns. The four pipe ends ride along so nothing leaks between tests.
  private def with_mux(port : Int32, sent : IO::Memory, &)
    client, server, cr, cw, sr, sw = mux_pair
    spawn forward(server, port, sent)
    begin
      yield client
    ensure
      client.close rescue nil
      server.close rescue nil
      cr.close rescue nil
      cw.close rescue nil
      sr.close rescue nil
      sw.close rescue nil
    end
  end

  private def smux_settings(port : Int32, module_name : String, path : String?) : Ssm::Settings
    Ssm::Settings.new("i-test", transport_mode: :smux,
      daemon_port: port, daemon_module: module_name, daemon_path: path)
  end

  private def smux_factory(client : KrikriAwsSsm::Smux::Mux) : Ssm::PortTransport::MuxFactory
    -> { {client, nil.as(KrikriAwsSsm::PortForwardingSession?)} }
  end

  private def smux_transport(settings : Ssm::Settings, client : KrikriAwsSsm::Smux::Mux, &)
    transport = Ssm::PortTransport.new(settings) { {client, nil.as(KrikriAwsSsm::PortForwardingSession?)} }
    begin
      yield transport
    ensure
      transport.close
    end
  end

  # The preamble at the core's default protocol, byte for byte: the
  # daemon's banner answered with itself, the module name, then
  # `--server`, the flag word, `.` and the `testmod/<path>` word as
  # LF-terminated words (protocol 27, below 30) with an empty word ending
  # the list. The daemon accepts it - `@RSYNCD: OK` - and the core's
  # daemon-mode handshake settles the session past it.
  def test_the_preamble_below_protocol_30_is_accepted_and_settles
    skip "no stock rsync on PATH" unless daemon?
    root = File.join(Dir.tempdir, "openrsync-ssm-smux-#{Random::Secure.hex(6)}")
    Dir.mkdir_p(root)
    begin
      with_daemon(root) do |port|
        sent = IO::Memory.new
        with_mux(port, sent) do |client|
          settings = smux_settings(port, "testmod", "dl/")
          smux_transport(settings, client) do |transport|
            session = transport.open_session(transfer_options(false))
            assert session.daemon?
            assert_equal 27, session.protocol
            assert_equal 0, transport.finish.status
          end
        end
        sleep 100.milliseconds
        expected = "@RSYNCD: 27.0 sha512 sha256 sha1 md5 md4\ntestmod\n" \
                   "--server\n-p\n-r\n-t\n.\ntestmod/dl/\n\n"
        assert_equal expected, sent.to_s
      end
    ensure
      FileUtils.rm_rf(root)
    end
  end

  # The same preamble from protocol 30: NUL-terminated words, the
  # daemon's flag varint answered with the version and name lists, and
  # the session settled at the negotiated protocol.
  def test_the_preamble_at_protocol_31_settles_at_31
    skip "no stock rsync on PATH" unless daemon?
    root = File.join(Dir.tempdir, "openrsync-ssm-smux-#{Random::Secure.hex(6)}")
    Dir.mkdir_p(root)
    begin
      with_daemon(root) do |port|
        sent = IO::Memory.new
        with_mux(port, sent) do |client|
          settings = smux_settings(port, "testmod", "dl/")
          smux_transport(settings, client) do |transport|
            session = transport.open_session(transfer_options(false), :sender, 31)
            assert session.daemon?
            assert_equal 31, session.protocol
            assert_equal 0, transport.finish.status
          end
        end
        sleep 100.milliseconds
        capture = sent.to_s
        assert capture.starts_with?("@RSYNCD: 31.0 sha512 sha256 sha1 md5 md4\ntestmod\n")
        assert_includes capture, "--server\0-p\0-r\0-t\0"
        assert_includes capture, "testmod/dl/\0\0"
      end
    ensure
      FileUtils.rm_rf(root)
    end
  end

  # A module that does not exist answers `@ERROR:` where the preamble
  # expects `@RSYNCD: OK`. `connect` reports it at ssh's 255 with the
  # daemon's text and never runs the caller's block; the low-level
  # `open_session` raises it as core raised it.
  def test_a_refused_module_is_reported_at_255_through_connect
    skip "no stock rsync on PATH" unless daemon?
    root = File.join(Dir.tempdir, "openrsync-ssm-smux-#{Random::Secure.hex(6)}")
    Dir.mkdir_p(root)
    begin
      with_daemon(root) do |port|
        sent = IO::Memory.new
        with_mux(port, sent) do |client|
          settings = smux_settings(port, "nosuch", "dl/")
          ran = false
          outcome = Ssm::PortTransport.connect(settings, smux_factory(client), transfer_options(false), :sender) do |_session|
            ran = true
          end
          refute ran
          assert_equal Ssm::Transport::SSH_FAILURE, outcome.status
          assert_includes outcome.stderr, "Unknown module 'nosuch'"

          smux_transport(settings, client) do |transport|
            error = assert_raises(OpenRsyncCrystalCore::ProtocolError) do
              transport.open_session(transfer_options(false))
            end
            assert_includes error.message.to_s, "Unknown module 'nosuch'"
            assert_equal Ssm::Transport::SSH_FAILURE, transport.finish.status
          end
        end
      end
    ensure
      FileUtils.rm_rf(root)
    end
  end

  # A whole push through the forwarded stream: the core's sender runs over
  # the session the daemon handshake settled, and the file lands inside the
  # module on the daemon's side.
  def test_a_push_over_smux_lands_inside_the_module
    skip "no stock rsync on PATH" unless daemon?
    root = File.join(Dir.tempdir, "openrsync-ssm-smux-#{Random::Secure.hex(6)}")
    Dir.mkdir_p(root)
    begin
      with_daemon(root) do |port|
        local = File.join(root, "local")
        Dir.mkdir_p(local)
        File.write(File.join(local, "up.txt"), "pushed by smux\n")
        sent = IO::Memory.new
        with_mux(port, sent) do |client|
          settings = smux_settings(port, MODULE_NAME, "")
          options = transfer_options(false)
          factory = smux_factory(client)
          outcome = Ssm::PortTransport.connect(settings, factory, options, :sender) do |session|
            OpenRsyncCrystalCore::Sender.new(session, options, ["#{local}/up.txt"]).run
          end
          assert_equal 0, outcome.status, outcome.stderr
        end
        assert_equal "pushed by smux\n", File.read(File.join(root, "tree", "up.txt"))
      end
    ensure
      FileUtils.rm_rf(root)
    end
  end

  # A whole pull through the forwarded stream, compressed: the core's
  # receiver runs over the session the daemon handshake settled.
  def test_a_pull_over_smux_with_compression_lands_locally
    skip "no stock rsync on PATH" unless daemon?
    root = File.join(Dir.tempdir, "openrsync-ssm-smux-#{Random::Secure.hex(6)}")
    Dir.mkdir_p(root)
    begin
      with_daemon(root) do |port|
        File.write(File.join(root, "tree", "file.txt"), "hello daemon\n")
        dest = File.join(root, "dest")
        Dir.mkdir_p(dest)
        sent = IO::Memory.new
        with_mux(port, sent) do |client|
          settings = smux_settings(port, MODULE_NAME, "file.txt")
          options = transfer_options(true)
          factory = smux_factory(client)
          outcome = Ssm::PortTransport.connect(settings, factory, options, :receiver) do |session|
            OpenRsyncCrystalCore::Receiver.new(session, options, dest, sources: ["file.txt"]).run
          end
          assert_equal 0, outcome.status, outcome.stderr
        end
        assert_equal "hello daemon\n", File.read(File.join(dest, "file.txt"))
      end
    ensure
      FileUtils.rm_rf(root)
    end
  end
end
