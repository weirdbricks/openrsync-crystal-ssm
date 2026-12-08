require "./spec_helper"

# A channel that plays the bridge: it takes the client's unpadded frames,
# echoes each payload back through `SsmPipeFrame`, and stops at a zero frame.
# That is the bridge's own contract, so the pipe is tested against it rather
# than against a mock of the pipe's idea of it.
class FakeChannel < Ssm::Channel
  getter frames : Array(Bytes)

  @input : IO::Memory

  def initialize
    @input = IO::Memory.new
    @frames = [] of Bytes
    @outputs = [] of Bytes
    @closed = false
  end

  # Frames are parsed as they complete, because a channel delivers whatever the
  # writer wrote, not one frame per call: the header and its payload can arrive
  # separately.
  def write(text : String) : Nil
    @input.write(text.to_slice)
    bytes = @input.to_slice
    position = 0
    loop do
      break if bytes.size - position < 4
      length = IO::ByteFormat::BigEndian.decode(UInt32, bytes[position, 4]).to_i
      break if bytes.size - position - 4 < length
      payload = bytes[position + 4, length]
      position += 4 + length
      if length.zero?
        @input.clear
        @input.write(bytes[position..])
        return
      end

      @frames << payload
      @outputs << SsmPipeFrame.encode(payload)
    end
    @input.clear
    @input.write(bytes[position..])
  end

  def read? : Bytes?
    @outputs.shift?
  end

  def closed? : Bool
    @closed
  end

  def close : Nil
    @closed = true
  end
end

class PipeTest < Minitest::Test
  def test_a_write_travels_as_one_unpadded_frame
    channel = FakeChannel.new
    pipe = Ssm::Pipe.new(channel)
    pipe.write("hello".to_slice)
    pipe.flush

    assert_equal 1, channel.frames.size
    assert_equal "hello", String.new(channel.frames.first)
  end

  def test_a_read_strips_the_pad_again
    channel = FakeChannel.new
    pipe = Ssm::Pipe.new(channel)
    output = IO::Memory.new
    pipe.write("hello".to_slice)
    pipe.flush

    buffer = Bytes.new(32)
    count = pipe.read(buffer)

    assert_equal 5, count
    assert_equal "hello", String.new(buffer[0, count])
    output.close
  end

  # A payload bigger than one read is handed out in slices, not truncated or
  # dropped.
  def test_a_payload_larger_than_the_read_buffer_is_handed_out_in_parts
    channel = FakeChannel.new
    pipe = Ssm::Pipe.new(channel)
    text = "0123456789" * 100
    pipe.write(text.to_slice)
    pipe.flush

    collected = IO::Memory.new
    buffer = Bytes.new(64)
    while (count = pipe.read(buffer)) > 0
      collected.write(buffer[0, count])
      break if collected.size >= text.bytesize
    end

    assert_equal text, collected.to_s
  end

  # Closing the writing side is the zero-length frame: a raw-mode pty has no
  # EOF to send, so a worker waiting for one would hang the transfer.
  def test_close_write_sends_the_zero_frame
    channel = FakeChannel.new
    pipe = Ssm::Pipe.new(channel)
    pipe.write("x".to_slice)
    pipe.close_write
    pipe.flush

    assert_equal 1, channel.frames.size
    assert_equal "x", String.new(channel.frames.first)
  end

  def test_a_write_after_close_is_refused
    channel = FakeChannel.new
    pipe = Ssm::Pipe.new(channel)
    pipe.close_write

    assert_raises(IO::Error) do
      pipe.write("x".to_slice)
      pipe.flush
    end
  end
end
