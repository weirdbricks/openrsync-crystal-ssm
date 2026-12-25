module OpenRsyncCrystalSsm
  # The smux path: one forwarded stream to the target's own rsync daemon.
  #
  # A port-forwarding session carries smux streams over the same data channel
  # as a shell session, and each stream the agent accepts is a TCP connection
  # it dials to the document's port on the target. Opened on an rsync daemon's
  # port, a stream *is* a daemon connection: no bridge binary is staged, no
  # shell is prepared, and protocol bytes are plain socket bytes in both
  # directions. The daemon-mode exchange itself - banner, module line,
  # `@ERROR:` refusal, server words, then the flags/version/lists/seed
  # exchange - is the core's `Handshake.daemon_client`, settling a `Session`
  # exactly as the ssh-mode `Handshake.client` does. This shard only carries
  # the stream and supplies the words: `ServerArgs.daemon_words` builds them
  # from the transfer's `Options`, the module name and the path below it, so
  # no `--server` flag is ever spelled here.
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
    # role, as `ServerArgs.daemon_words` takes it), runs the core's
    # daemon-mode handshake on it, yields the settled session, then finishes
    # and reports. A daemon that refuses the handshake - an `@ERROR:` line,
    # EOF, a listen port with nothing behind it - never reaches the block:
    # the refusal text the core raised with is reported at ssh's 255, as
    # `finish` reports it. Errors inside the block are the caller's and
    # propagate.
    def self.connect(settings : Settings, options : OpenRsyncCrystalCore::Options,
                     mode : Symbol = :sender, protocol : Int32 = OpenRsyncCrystalCore::Session::DEFAULT_PROTOCOL, & : OpenRsyncCrystalCore::Session ->) : Outcome
      transport = new(settings)
      run_connect(transport, options, mode, protocol) { |session| yield session }
    end

    # The same, over a mux a caller opened itself - the seam a spec stands
    # on, and the seam a caller who already holds a port-forwarding session
    # would use.
    def self.connect(settings : Settings, factory : MuxFactory,
                     options : OpenRsyncCrystalCore::Options,
                     mode : Symbol = :sender, protocol : Int32 = OpenRsyncCrystalCore::Session::DEFAULT_PROTOCOL, & : OpenRsyncCrystalCore::Session ->) : Outcome
      transport = new(settings, &factory)
      run_connect(transport, options, mode, protocol) { |session| yield session }
    end

    private def self.run_connect(transport : PortTransport,
                                 options : OpenRsyncCrystalCore::Options,
                                 mode : Symbol, protocol : Int32, &) : Outcome
      begin
        session = transport.open_session(options, mode, protocol)
      rescue OpenRsyncCrystalCore::ProtocolError
        return transport.finish
      rescue Error
        return transport.finish
      end
      yield session
      transport.finish
    ensure
      transport.close
    end

    # Opens the session and stream, runs the daemon-mode handshake for the
    # transfer and returns the settled session, ready for the core's
    # `Sender` or `Receiver` to run on it. Configuration is validated
    # before any session is opened. A refused handshake raises as core
    # raised it (the daemon's `@ERROR:` text as a `ProtocolError`), or as
    # this shard's `Error` for a dial that never connected; `finish`
    # reports both at 255, which is how `connect` reports them.
    def open_session(options : OpenRsyncCrystalCore::Options,
                     mode : Symbol = :sender,
                     protocol : Int32 = OpenRsyncCrystalCore::Session::DEFAULT_PROTOCOL) : OpenRsyncCrystalCore::Session
      mod = @settings.daemon_module
      raise Error.new("the smux daemon path needs a module; name one in Settings#daemon_module") unless mod
      role = transfer_role(mode)
      mux, port_session = open_mux
      @session = port_session
      stream = mux.open_stream
      @stream = stream
      daemon_session(stream, options, mode, mod, role, protocol)
    rescue ex : OpenRsyncCrystalCore::ProtocolError
      @stderr = refused_text(ex)
      raise ex
    rescue ex : IO::Error
      @stderr = refused_text(ex)
      raise Error.new(@stderr)
    end

    # Closes the stream (its FIN is the daemon's end of input, exactly the
    # goodbye a socket close sends) and reports. A refused dial leaves the
    # stream spent before any byte moved, so that case reports 255 with the
    # reason instead of pretending the daemon answered.
    def finish : Outcome
      stream = @stream
      unless stream
        return Outcome.new(Transport::SSH_FAILURE, @stderr.empty? ? "the smux transfer was never opened" : @stderr)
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

    # The settled session for one daemon transfer: the core builds the
    # session from the options (compression and the named choices travel
    # with it, as they do on the bridge path's line) and the core's
    # daemon-mode handshake owns the whole exchange over the stream.
    private def daemon_session(stream : IO, options : OpenRsyncCrystalCore::Options,
                               mode : Symbol, mod : String,
                               role : OpenRsyncCrystalCore::TransferRole,
                               protocol : Int32) : OpenRsyncCrystalCore::Session
      path = @settings.daemon_path || ""
      inc = OpenRsyncCrystalCore::ServerArgs.asks_for_inc_recurse?(options, protocol, role)
      session = OpenRsyncCrystalCore::Session.new(
        OpenRsyncCrystalCore::Wire.new(stream),
        local_version: protocol,
        wants_compression: options.compression?,
        compression_choice: options.compress_choice,
        compression_level_request: options.compress_level,
        inc_recurse_requested: inc,
        checksum_choice: options.checksum_choice,
        generator_messages: reports_per_file?(options, role))
      words = daemon_words(options, mode, mod, path, protocol, inc)
      OpenRsyncCrystalCore::Handshake.daemon_client(session, module: mod, words: words)
      session
    end

    # The core's server words for this transfer, daemon-shaped: the module
    # path as the final word instead of a bare sink/source, exactly as
    # stock's remote line for a daemon carries it. A push names the sink
    # below the module; a pull names the sources below it.
    private def daemon_words(options : OpenRsyncCrystalCore::Options, mode : Symbol,
                             mod : String, path : String, protocol : Int32,
                             inc : Bool) : Array(String)
      if mode == :receiver
        OpenRsyncCrystalCore::ServerArgs.daemon_words(options, mode,
          module_name: mod, sources: [path], protocol: protocol, inc_recurse: inc)
      else
        OpenRsyncCrystalCore::ServerArgs.daemon_words(options, mode,
          module_name: mod, sink: path, protocol: protocol, inc_recurse: inc)
      end
    end

    # Whether this receiving client must read per-file success messages:
    # the core's own test (`Server.reports_per_file?` for its sending
    # server; `Session#generator_messages?` frames the client's writes
    # below protocol 30 on the same answer). This side receiving a pull
    # is a sender in the protocol's terms, so it reads them.
    private def reports_per_file?(options : OpenRsyncCrystalCore::Options,
                                  role : OpenRsyncCrystalCore::TransferRole) : Bool
      role.receiver? && options.removes_sources?
    end

    private def transfer_role(mode : Symbol) : OpenRsyncCrystalCore::TransferRole
      case mode
      when :sender   then OpenRsyncCrystalCore::TransferRole::Sender
      when :receiver then OpenRsyncCrystalCore::TransferRole::Receiver
      else                raise Error.new("the smux daemon mode must be :sender or :receiver, not #{mode.inspect}")
      end
    end

    private def open_mux : {KrikriAwsSsm::Smux::Mux, KrikriAwsSsm::PortForwardingSession?}
      @factory.call
    rescue ex : Exception
      raise Error.new("cannot open an SSM port-forwarding session to #{@settings.target}: #{ex.message}")
    end

    # The text a refusal left behind: the agent's dial failure when the
    # stream was refused before a byte moved, the daemon's own words when
    # it sent any (an `@ERROR:` line names the module it refused), and the
    # greeting's end when nothing answered at all.
    private def refused_text(ex : Exception) : String
      stream = @stream
      if stream && stream.refused?
        return "the SSM agent could not connect to port #{@settings.daemon_port} on #{@settings.target}"
      end
      text = ex.message.to_s.strip
      return text unless text.empty?
      "the rsync daemon on port #{@settings.daemon_port} closed the connection during its greeting"
    end
  end
end
