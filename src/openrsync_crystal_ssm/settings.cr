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

    def initialize(@target : String, @region : String = "us-east-1",
                   @profile : String? = nil, @document : String? = nil,
                   @endpoint_url : String? = nil, @timeout : Int32 = DEFAULT_TIMEOUT,
                   @retries : Int32 = DEFAULT_RETRIES,
                   @chunk_size : Int32 = CHUNK_SIZE,
                   @send_window_bytes : Int64 = SEND_WINDOW_BYTES,
                   @staging_dir : String? = nil, @bridge_path : String? = nil)
      raise ArgumentError.new("target must not be empty") if @target.empty?
      raise ArgumentError.new("chunk size must be positive") unless @chunk_size > 0

      unless @send_window_bytes >= @chunk_size
        raise ArgumentError.new(
          "send window #{@send_window_bytes} cannot hold one #{@chunk_size}-byte frame")
      end
      raise ArgumentError.new("timeout must be positive") unless @timeout > 0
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
  end
end
