require "./openrsync_crystal_ssm"

# A hidden remote-shell mode, the way rsync's `--rsh` expects one: the first
# word is the target, the rest is the command rsync would have run remotely.
#
# The connection options arrive through the environment, because rsync spawns
# its `--rsh` with no arguments of ours: the caller puts them in rsync's
# environment and this process inherits them, so nothing secret reaches a
# command line or a log.
module OpenRsyncCrystalSsm
  # argv[0] dispatch string for the mode.
  DISPATCH = "__ssm_rsync_rsh"

  # Environment variable carrying the JSON settings blob.
  ENV_SETTINGS = "OPENRSYNC_SSM_SETTINGS"

  # Runs the hidden mode and returns its status, ssh's way.
  def self.rsh_main(argv : Array(String), input : IO = STDIN,
                    output : IO = STDOUT, error : IO = STDERR) : Int32
    payload = ENV[ENV_SETTINGS]?
    unless payload
      error.puts "openrsync-crystal-ssm: #{ENV_SETTINGS} is not set"
      return Transport::SSH_FAILURE
    end
    if argv.size < 2
      error.puts "openrsync-crystal-ssm: no remote command was passed by rsync"
      return Transport::SSH_FAILURE
    end

    settings = settings_from_json(payload)
    command = argv[1..].join(" ")
    outcome = Transport.connect(settings, command) do |io|
      # rsync drives this the way it drives ssh: it writes the protocol to our
      # stdin and reads the answers from our stdout, and it closes stdin when
      # it is done. So one fiber forwards what it writes, and this one carries
      # what the target sends back until the stream ends.
      spawn do
        forward(input, io)
        # rsync closes its side when it has said everything; the transport
        # closes the pipe's own writing side once the forwarding is done.
        # On the bridge path that is the zero-length closing frame; on the
        # smux path a stream's close is its FIN, and `close` says the same.
        close_transport_write(io)
      end
      drain_to(io, output)
    end
    error.puts outcome.stderr unless outcome.stderr.empty?
    outcome.status
  rescue ex : Error
    error.puts ex.message
    Transport::SSH_FAILURE
  end

  # The bridge pipe takes the closing frame; a forwarded stream takes its
  # FIN. Both are the goodbye the far end is waiting for.
  private def self.close_transport_write(io : IO) : Nil
    if io.is_a?(Pipe)
      io.close_write
    else
      io.close
    end
  rescue IO::Error
  end

  # rsync's bytes into the pipe, until it closes its own side.
  private def self.forward(input : IO, io : IO) : Nil
    buffer = Bytes.new(64 * 1024)
    while (count = input.read(buffer)) > 0
      io.write(buffer[0, count])
      io.flush
    end
  rescue IO::Error
    # The session went away; the outcome reports what happened.
  end

  # The target's bytes out to rsync, until the pipe ends.
  private def self.drain_to(io : IO, output : IO) : Nil
    buffer = Bytes.new(64 * 1024)
    while (count = io.read(buffer)) > 0
      output.write(buffer[0, count])
      output.flush
    end
  rescue IO::Error
  end

  private def self.settings_from_json(payload : String) : Settings
    json = JSON.parse(payload)
    Settings.new(
      json["target"].as_s,
      region: json["region"]?.try(&.as_s?) || "us-east-1",
      profile: json["profile"]?.try(&.as_s?),
      document: json["document"]?.try(&.as_s?),
      endpoint_url: json["endpoint_url"]?.try(&.as_s?),
      timeout: json["timeout"]?.try(&.as_i?) || Settings::DEFAULT_TIMEOUT,
      retries: json["retries"]?.try(&.as_i?) || Settings::DEFAULT_RETRIES,
      chunk_size: json["chunk_size"]?.try(&.as_i?) || Settings::CHUNK_SIZE,
      send_window_bytes: json["send_window_bytes"]?.try(&.as_i64?) || Settings::SEND_WINDOW_BYTES,
      staging_dir: json["staging_dir"]?.try(&.as_s?),
      bridge_path: json["bridge_path"]?.try(&.as_s?),
      transport_mode: mode_from_json(json["transport_mode"]?.try(&.as_s?)),
      daemon_port: json["daemon_port"]?.try(&.as_i?) || Settings::DEFAULT_DAEMON_PORT,
      daemon_module: json["daemon_module"]?.try(&.as_s?),
      daemon_path: json["daemon_path"]?.try(&.as_s?),
    )
  end

  private def self.mode_from_json(word : String?) : Symbol?
    case word
    when nil, "bridge" then word.nil? ? nil : :bridge
    when "smux"        then :smux
    else                    raise Error.new("unknown transport_mode #{word.inspect}; want \"bridge\" or \"smux\"")
    end
  end
end

if ARGV.first? == OpenRsyncCrystalSsm::DISPATCH
  exit(OpenRsyncCrystalSsm.rsh_main(ARGV[1..]))
end
