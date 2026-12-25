require "./spec_helper"
require "file_utils"
require "socket"

# The smux path, stood in locally the way `TransportTest`'s pty stands in the
# bridge path: a mux pair over pipes, with the far end a real rsync daemon on
# a local port - the exact thing the agent dials through on a real target.
# What is pinned here is this shard's part only: the session factory, the
# daemon preamble bytes as stock rsync 3.5.0 writes them (captured through
# a logging proxy against `rsync --daemon`), and the refusal reporting. The
# core handshake after `@RSYNCD: OK` is core's, and a daemon-mode client
# handshake does not exist there yet - see `PortTransport`'s module note.
# That is why the push/pull acceptance in issue #2 cannot be claimed from
# this spec: it needs the core's daemon handshake first, which is core work
# outside this shard's transport-only scope.
class PortTransportTest < Minitest::Test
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

  # The preamble, byte for byte as stock rsync 3.5.0 writes it to a daemon
  # (captured through a logging proxy): the daemon's banner answered with
  # itself, the module name, then `--server`, the flag word, `.` and the
  # `testmod/<path>` word as NUL-terminated words with an empty word ending
  # the list. The daemon accepts it - `@RSYNCD: OK` - so the words are
  # right even though the core's daemon handshake does not exist yet.
  def test_the_preamble_is_stock_rsyncs_and_the_daemon_accepts_it
    skip "no stock rsync on PATH" unless daemon?
    root = File.join(Dir.tempdir, "openrsync-ssm-smux-#{Random::Secure.hex(6)}")
    Dir.mkdir_p(root)
    begin
      with_daemon(root) do |port|
        client, server, cr, cw, sr, sw = mux_pair
        sent = IO::Memory.new
        spawn forward(server, port, sent)
        settings = Ssm::Settings.new("i-test", transport_mode: :smux,
          daemon_port: port, daemon_module: "testmod", daemon_path: "dl/")
        transport = Ssm::PortTransport.new(settings) { {client, nil.as(KrikriAwsSsm::PortForwardingSession?)} }
        begin
          transport.open(transfer_options(false))
          outcome = transport.finish
          assert_equal 0, outcome.status, outcome.stderr
        ensure
          transport.close
        end
        client.close rescue nil
        server.close rescue nil
        cr.close rescue nil
        cw.close rescue nil
        sr.close rescue nil
        sw.close rescue nil
        sleep 100.milliseconds
        expected = "@RSYNCD: 32.0 sha512 sha256 sha1 md5 md4\ntestmod\n" \
                   "--server\0-p\0-r\0-t\0.\0testmod/dl/\0\0"
        assert_equal expected, sent.to_s
      end
    ensure
      FileUtils.rm_rf(root)
    end
  end

  # A module that does not exist answers `@ERROR:` where the preamble
  # expects `@RSYNCD: OK`; that text is the outcome's stderr at 255, and no
  # protocol byte is ever written.
  def test_a_refused_module_is_reported_at_255
    skip "no stock rsync on PATH" unless daemon?
    root = File.join(Dir.tempdir, "openrsync-ssm-smux-#{Random::Secure.hex(6)}")
    Dir.mkdir_p(root)
    begin
      with_daemon(root) do |port|
        client, server, cr, cw, sr, sw = mux_pair
        sent = IO::Memory.new
        spawn forward(server, port, sent)
        settings = Ssm::Settings.new("i-test", transport_mode: :smux,
          daemon_port: port, daemon_module: "nosuch", daemon_path: "dl/")
        transport = Ssm::PortTransport.new(settings) { {client, nil.as(KrikriAwsSsm::PortForwardingSession?)} }
        begin
          transport.open(transfer_options(false))
          outcome = transport.finish
        ensure
          transport.close
        end
        assert_equal Ssm::Transport::SSH_FAILURE, outcome.status
        assert_includes outcome.stderr, "@ERROR"
        client.close rescue nil
        server.close rescue nil
        cr.close rescue nil
        cw.close rescue nil
        sr.close rescue nil
        sw.close rescue nil
      end
    ensure
      FileUtils.rm_rf(root)
    end
  end
end
