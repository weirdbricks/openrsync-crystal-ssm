module OpenRsyncCrystalSsm
  # Everything a caller configures about one SSM target, mapped onto the
  # session client's own settings.
  #
  # The two bulk values are the shard's measured ones: an SSM session limits
  # *messages* per second, not bytes, so the client's 1 KiB default frames cap
  # throughput. 16 KiB frames with a 256 KiB send window measured about 2x over
  # a home uplink and about 30x in-region, which is why they are the defaults
  # here rather than the session client's.
  struct Settings
    # Chunk size the session client frames its writes with.
    CHUNK_SIZE = 16_384

    # Bytes a writer may have in flight without an acknowledgement.
    SEND_WINDOW_BYTES = 262_144_i64

    # Seconds a pipe may sit idle in both directions before it is declared
    # dead. Traffic either way resets it, like rsync's own `--timeout`.
    DEFAULT_TIMEOUT = 3600

    # Retries for the session client's control-plane calls.
    DEFAULT_RETRIES = 3

    # Where the bridge and the runner are staged on the target. The default is
    # per-user under /var/tmp, which survives the /tmp remounts hardened
    # targets do.
    DEFAULT_STAGING_DIR = "/var/tmp"

    # Port an rsync daemon listens on by default, the smux path's operand when
    # the caller names none.
    DEFAULT_DAEMON_PORT = 873

    getter target : String
    getter region : String
    getter profile : String?
    getter document : String?
    getter endpoint_url : String?
    getter timeout : Int32
    getter retries : Int32
    getter chunk_size : Int32
    getter send_window_bytes : Int64
    getter staging_dir : String?
    getter bridge_path : String?
    # Smux path, chosen explicitly. nil follows the default: bridge path unless
    # a daemon module is named.
    getter transport_mode : Symbol?
    # Port the target's rsync daemon listens on. Read only on the smux path.
    getter daemon_port : Int32
    # Daemon module the transfer belongs to (`rsync://host/module/path`).
    # Naming one selects the smux path by default.
    getter daemon_module : String?
    # Path inside the daemon module (`rsync://host/module/path`'s tail). The
    # daemon takes it as the last word it is sent, replacing the module's
    # own name, so it travels whole rather than split.
    getter daemon_path : String?

    def initialize(@target : String, @region : String = "us-east-1",
                   @profile : String? = nil, @document : String? = nil,
                   @endpoint_url : String? = nil, @timeout : Int32 = DEFAULT_TIMEOUT,
                   @retries : Int32 = DEFAULT_RETRIES,
                   @chunk_size : Int32 = CHUNK_SIZE,
                   @send_window_bytes : Int64 = SEND_WINDOW_BYTES,
                   @staging_dir : String? = nil, @bridge_path : String? = nil,
                   @transport_mode : Symbol? = nil, @daemon_port : Int32 = DEFAULT_DAEMON_PORT,
                   @daemon_module : String? = nil, @daemon_path : String? = nil)
      raise ArgumentError.new("target must not be empty") if @target.empty?
      raise ArgumentError.new("chunk size must be positive") unless @chunk_size > 0

      unless @send_window_bytes >= @chunk_size
        raise ArgumentError.new(
          "send window #{@send_window_bytes} cannot hold one #{@chunk_size}-byte frame")
      end
      raise ArgumentError.new("timeout must be positive") unless @timeout > 0
      validate_transport
    end

    private def validate_transport : Nil
      case @transport_mode
      when nil, :bridge, :smux
      else
        raise ArgumentError.new("transport_mode must be :bridge or :smux")
      end
      unless @daemon_port > 0 && @daemon_port <= 65_535
        raise ArgumentError.new("daemon port must be between 1 and 65535")
      end
      if (mod = @daemon_module) && (mod.empty? || mod.includes?('/') || mod.includes?('\n') || mod.includes?('\r') || mod.includes?('@'))
        raise ArgumentError.new("daemon module must be one word without '/', '@' or a newline")
      end
      validate_daemon_path
    end

    private def validate_daemon_path : Nil
      if (path = @daemon_path) && (path.includes?('\n') || path.includes?('\r') || path.includes?('\0'))
        raise ArgumentError.new("daemon path must not contain a newline or NUL")
      end
      if @daemon_path && @daemon_module.nil?
        raise ArgumentError.new("a daemon path needs a daemon module")
      end
    end

    # The smux path runs unless the bridge was asked for, and a caller who
    # names a daemon module means the smux path even when saying nothing else.
    def smux? : Bool
      case @transport_mode
      when :smux   then true
      when :bridge then false
      else              !@daemon_module.nil?
      end
    end

    # The session client's view of the same target.
    def session_settings : KrikriAwsSsm::Settings
      KrikriAwsSsm::Settings.new(
        @target,
        region: @region,
        profile: @profile,
        endpoint_url: @endpoint_url,
        document: @document,
        retries: @retries,
        chunk_size: @chunk_size,
        send_window_bytes: @send_window_bytes,
        min_retransmission_timeout: 10.milliseconds,
        retransmit_on_deadline: true,
      )
    end

    # The port-forwarding client's view of the same target. Only read on the
    # smux path, where the session type is port forwarding instead of a shell.
    def port_forwarding_settings : KrikriAwsSsm::PortForwardingSettings
      KrikriAwsSsm::PortForwardingSettings.new(
        @target, @daemon_port,
        region: @region, profile: @profile, endpoint_url: @endpoint_url,
        retries: @retries, chunk_size: @chunk_size,
        send_window_bytes: @send_window_bytes,
        min_retransmission_timeout: 10.milliseconds,
        retransmit_on_deadline: true)
    end
  end
end
