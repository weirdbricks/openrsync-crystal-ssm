require "random/secure"
require "base64"

module OpenRsyncCrystalSsm
  # The protocol stream: an `IO` that carries rsync's bytes over a session.
  #
  # Writes go out as the client's frames (a 4-byte big-endian length and the
  # bytes, no pad), and a zero-length frame is how end of input is signalled,
  # because a raw-mode pty has no EOF to send. Reads are the bridge's padded
  # frames, decoded back into plain bytes.
  class Pipe < IO
    include IO::Buffered

    # The frames the bridge writes are at most this much payload.
    MAX_PAYLOAD = SsmPipeFrame::MAX_PAYLOAD

    @frames : SsmPipeFrame::Decoder
    @pending : Bytes?
    @closed_write : Bool

    def initialize(@channel : Channel)
      @frames = SsmPipeFrame::Decoder.new
      @pending = nil
      @closed_write = false
    end

    # Hands the pipe bytes that were already read from the session when the
    # stream was opened: everything the bridge wrote after the start marker
    # belongs to the protocol.
    def preload(bytes : Bytes?) : Nil
      return if bytes.nil? || bytes.empty?

      @frames.push(bytes)
    end

    # One frame per write: the bridge reads a length and exactly that many
    # bytes, so a frame may never straddle two writes.
    def unbuffered_write(slice : Bytes) : Nil
      raise IO::Error.new("write after the pipe was closed") if @closed_write
      return if slice.empty?

      offset = 0
      while offset < slice.size
        count = Math.min(MAX_PAYLOAD, slice.size - offset)
        header = Bytes.new(4)
        IO::ByteFormat::BigEndian.encode(count.to_u32, header)
        @channel.write(String.new(header))
        @channel.write(String.new(slice[offset, count]))
        offset += count
      end
    end

    # Closes the child's stdin: the zero-length frame the bridge waits for. A
    # worker that waits for end of input would otherwise hold the transfer
    # open until the idle cap fired.
    def close_write : Nil
      return if @closed_write

      # Anything still buffered goes out before the frame that closes the
      # child's stdin, or the child would be told the input is over while its
      # last bytes are still in this pipe.
      flush
      @closed_write = true
      header = Bytes.new(4)
      IO::ByteFormat::BigEndian.encode(0_u32, header)
      # A peer that has already ended the session has no stdin left to close:
      # rsync's server exits as soon as it has the goodbye, and the agent then
      # closes the session under this frame. The closing frame is best-effort,
      # and the runner's status file is what says how the run ended, so a dead
      # session here must not turn a finished transfer into a failure.
      begin
        @channel.write(String.new(header))
      rescue OpenRsyncCrystalSsm::Error
        # The session is gone; there is nothing to close.
      end
    end

    def unbuffered_read(slice : Bytes) : Int32
      return 0 if slice.empty?

      loop do
        # Hand out what was decoded but not delivered, then decode one more
        # payload, then take more bytes from the session.
        if pending = @pending
          count = Math.min(slice.size, pending.size)
          pending[0, count].copy_to(slice)
          @pending = count < pending.size ? pending[count..] : nil
          return count
        end

        if payload = @frames.next_payload
          @pending = payload unless payload.empty?
          next
        end

        bytes = @channel.read?
        # A session that ended and left no whole frame behind is the stream's
        # end: the runner's exit status is read afterwards, over a fresh
        # session.
        return 0 if bytes.nil?

        @frames.push(bytes)
      end
    end

    def unbuffered_flush : Nil
    end

    # A protocol stream is read forward only; a rewind would need the whole
    # transfer kept, which is exactly what the framing exists to avoid.
    def unbuffered_rewind : Nil
      raise IO::Error.new("the SSM pipe cannot rewind")
    end

    def unbuffered_close : Nil
      close_write
    end
  end
end
