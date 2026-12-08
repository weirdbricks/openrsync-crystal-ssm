require "./spec_helper"

class SettingsTest < Minitest::Test
  def test_the_bulk_values_are_the_measured_ones
    settings = Ssm::Settings.new("i-0123456789")

    assert_equal 16_384, settings.chunk_size
    assert_equal 262_144_i64, settings.send_window_bytes
    assert_equal 3600, settings.timeout
  end

  def test_the_session_settings_carry_the_bulk_values
    session = Ssm::Settings.new("i-1", region: "eu-west-1", profile: "work",
      chunk_size: 8_192, send_window_bytes: 65_536_i64).session_settings

    assert_equal "i-1", session.target
    assert_equal "eu-west-1", session.region
    assert_equal "work", session.profile
    assert_equal 8_192, session.chunk_size
    assert_equal 65_536_i64, session.send_window_bytes
    assert session.retransmit_on_deadline?
  end

  def test_an_empty_target_is_refused
    assert_raises(ArgumentError) { Ssm::Settings.new("") }
  end

  # A window that cannot hold one frame would deadlock the first write.
  def test_a_window_smaller_than_a_frame_is_refused
    assert_raises(ArgumentError) do
      Ssm::Settings.new("i-1", chunk_size: 16_384, send_window_bytes: 1_024_i64)
    end
  end

  def test_a_non_positive_timeout_is_refused
    assert_raises(ArgumentError) { Ssm::Settings.new("i-1", timeout: 0) }
  end
end
