module OpenRsyncCrystalSsm
  # The smux path: one forwarded stream to the target's own rsync daemon.
  #
  # A port-forwarding session carries smux streams over the same data channel
  # as a shell session, and each stream the agent accepts is a TCP connection
  # it dials to the document's port on the target. Opened on an rsync daemon's
  # port, a stream *is* a daemon connection: no bridge binary is staged, no
  # shell is prepared, and protocol bytes are plain socket bytes in both
  # directions. What the daemon still needs is its own preamble, captured
  # from stock rsync 3.5.0 in `spec/port_transport_spec.cr`: the client
  # answers the banner with its own, names the module, sends `--server` and
  # the rest of the server command as NUL-terminated words ending in an empty
  # word, and the daemon's `@RSYNCD: OK` is where the core's handshake takes
  # over - with one caveat measured against rsync 3.5.0: a daemon does not
  # speak the ssh-mode version exchange the core's `Handshake.client`
  # implements (it sends its flag varint first, then reads the client's
  # version as a varint, then the digest lists). The core has no daemon-mode
  # client handshake yet, and adding protocol logic here would break this
  # shard's hard rule, so the bytes after `@RSYNCD: OK` are the caller's to
  # drive once core grows one; until then this transport carries the
  # preamble and the stream, and `finish` reports the preamble's verdict.
  # Which words those are is the core's `ServerArgs.build` - the same
  # builder the bridge path's `Command` uses - with the module path in place
  # of the sink (or the sources, on a pull): a daemon takes
  # `testmod/<path>` as its last word and reads everything after it as
  # already inside the module.
  class PortTransport
    # What one smux transfer left behind, in rsync's and ssh's status words
    # exactly as the bridge path reports them.
    alias Outcome = Transport::Outcome

    # How a mux is opened, i.e. how a session is started. The default is a
    # real `AWS-StartPortForwardingSession`; a spec hands in a mux over a
    # local socket pair, so the sequencing is tested without a gateway. The
    # session rides beside the mux because ending it is ending the transfer.
    alias MuxFactory = -> {KrikriAwsSsm::Smux::Mux, KrikriAwsSsm::PortForwardingSession?}

    @settings : Settings
    @factory : MuxFactory
    @session : KrikriAwsSsm::PortForwardingSession?
    @stream : KrikriAwsSsm::Smux::Stream?
    @stderr : String

    def initialize(@settings : Settings, &@factory : MuxFactory)
      @stderr = ""
    end

    def initialize(@settings : Settings)
      @factory = -> do
        session = KrikriAwsSsm::PortForwardingSession.open(@settings.port_forwarding_settings)
        {session.mux, session.as(KrikriAwsSsm::PortForwardingSession?)}
      end
      @stderr = ""
    end

    # Opens one forwarded stream for the transfer *options* describe, in
    # *mode* (`:sender` for a push, `:receiver` for a pull - this side's
    # role, as `Command.build` takes it), yields it, finishes and reports.
    def self.connect(settings : Settings, options : OpenRsyncCrystalCore::Options,
                     mode : Symbol = :sender, & : IO ->) : Outcome
      transport = new(settings)
      begin
        io = transport.open(options, mode)
        yield io
        transport.finish
      ensure
        transport.close
      end
    end

    # Opens the session and stream, runs the daemon preamble for the
    # transfer and returns the stream. A daemon that refuses - an
    # `@ERROR:` line, EOF, a listen port with nothing behind it - is a
    # failed transfer whose text `finish` reports at ssh's 255, not an
    # exception: the caller reports statuses.
    def open(options : OpenRsyncCrystalCore::Options, mode : Symbol = :sender) : IO
      mux, session = open_mux
      @session = session
      stream = mux.open_stream
      @stream = stream
      daemon_preamble(stream, options, mode)
      stream
    end

    # Closes the stream (its FIN is the daemon's end of input, exactly the
    # goodbye a socket close sends) and reports. A refused dial leaves the
    # stream spent before any byte moved, so that case reports 255 with the
    # reason instead of pretending the daemon answered.
    def finish : Outcome
      stream = @stream
      unless stream
        return Outcome.new(Transport::SSH_FAILURE, "the smux transfer was never opened")
      end
      stderr = @stderr
      status = 0
      session = @session
      if !stderr.empty?
        status = Transport::SSH_FAILURE
      elsif stream.refused? || (session && session.connect_errors > 0)
        status = Transport::SSH_FAILURE
        stderr = "the SSM agent could not connect to port #{@settings.daemon_port} on #{@settings.target}"
      end
      stream.close rescue nil
      Outcome.new(status, stderr)
    end

    def close : Nil
      @stream.try do |stream|
        stream.close rescue nil
      end
      @stream = nil
      @session.try(&.terminate)
      @session = nil
    end

    # The daemon preamble, word stream and all. The words are the core's
    # server command for this transfer, with the module path where the
    # bridge path's shell would put the sink or source: stock's daemon form
    # is one word, `testmod/dl/`, and a path after it is read inside the
    # module. `Command.build` already put the sink at the end of its line;
    # the daemon form replaces that last word with the module-joined one,
    # because the daemon has no shell to join them and no second path word
    # to read.
    private def daemon_preamble(stream : IO, options : OpenRsyncCrystalCore::Options,
                                mode : Symbol) : Nil
      mod = @settings.daemon_module
      raise Error.new("the smux daemon path needs a module; name one in Settings#daemon_module") unless mod
      path = @settings.daemon_path || ""
      joined = path.empty? ? mod : "#{mod}/#{path}"
      banner = read_line(stream)
      unless banner
        @stderr = refused_text(stream)
        return
      end
      unless banner.starts_with?("@RSYNCD:")
        @stderr = banner.strip
        return
      end
      stream.write("#{banner}\n".to_slice)
      stream.write("#{mod}\n".to_slice)
      words = daemon_words(options, mode, joined)
      words.each do |word|
        stream.write(word.to_slice)
        stream.write(Bytes[0_u8])
      end
      stream.write(Bytes[0_u8])
      stream.flush
      answer = read_line(stream)
      unless answer && answer.strip == "@RSYNCD: OK"
        @stderr = answer ? answer.strip : refused_text(stream)
      end
    rescue ex : IO::Error
      @stderr = ex.message.to_s
    end

    # The core's server words for this transfer, daemon-shaped: the module
    # path as the final word instead of a bare sink/source, exactly as
    # stock's remote line for a daemon carries it. The core's builder leads
    # with the program name (`rsync`), which a daemon's argument parser
    # takes as its first argument - and stock's client never sends it, so
    # the words start at `--server`, as the capture in the spec shows.
    private def daemon_words(options : OpenRsyncCrystalCore::Options, mode : Symbol,
                             joined : String) : Array(String)
      argv = OpenRsyncCrystalCore::ServerArgs.build(options, mode,
        sources: [] of String, sink: joined)
      # A pull's sources are its paths; the daemon form names them as words
      # after the module word's path, so rebuild with them when pulling.
      if mode == :receiver
        argv = OpenRsyncCrystalCore::ServerArgs.build(options, mode,
          sources: [joined])
      end
      argv.reject(&.==("rsync"))
    end

    private def open_mux : {KrikriAwsSsm::Smux::Mux, KrikriAwsSsm::PortForwardingSession?}
      @factory.call
    rescue ex : Exception
      raise Error.new("cannot open an SSM port-forwarding session to #{@settings.target}: #{ex.message}")
    end

    # One LF-terminated line, byte at a time so nothing past it is consumed:
    # the bytes after `@RSYNCD: OK` are the handshake's, and a buffered
    # reader here would eat them.
    private def read_line(stream : IO) : String?
      buffer = Bytes.new(1)
      line = IO::Memory.new
      loop do
        count = stream.read(buffer)
        return if count.zero?
        char = buffer[0].chr
        return line.to_s if char == '\n'
        line.write_byte(buffer[0]) if line.size < 8192
      end
    end

    private def refused_text(stream : IO) : String
      if stream.is_a?(KrikriAwsSsm::Smux::Stream) && stream.refused?
        "the SSM agent could not connect to port #{@settings.daemon_port} on #{@settings.target}"
      else
        "the rsync daemon on port #{@settings.daemon_port} closed the connection during its greeting"
      end
    end
  end
end
