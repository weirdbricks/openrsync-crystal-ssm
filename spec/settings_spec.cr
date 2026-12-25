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

  def test_the_bridge_path_is_the_default
    refute Ssm::Settings.new("i-1").smux?
    refute Ssm::Settings.new("i-1", transport_mode: :bridge).smux?
    assert Ssm::Settings.new("i-1", transport_mode: :smux).smux?
  end

  def test_a_named_daemon_module_selects_the_smux_path
    assert Ssm::Settings.new("i-1", daemon_module: "tree").smux?
    refute Ssm::Settings.new("i-1", transport_mode: :bridge, daemon_module: "tree").smux?
  end

  def test_the_port_settings_carry_the_daemon_endpoint
    ports = Ssm::Settings.new("i-1", daemon_port: 8730, daemon_module: "tree").port_forwarding_settings
    assert_equal "i-1", ports.target
    assert_equal 8730, ports.remote_port
  end

  def test_a_daemon_path_without_a_module_is_refused
    assert_raises(ArgumentError) { Ssm::Settings.new("i-1", daemon_path: "dl/") }
  end

  def test_an_unusable_daemon_endpoint_is_refused
    assert_raises(ArgumentError) { Ssm::Settings.new("i-1", daemon_port: 0) }
    assert_raises(ArgumentError) { Ssm::Settings.new("i-1", daemon_port: 99_000) }
    assert_raises(ArgumentError) { Ssm::Settings.new("i-1", daemon_module: "a/b") }
    assert_raises(ArgumentError) { Ssm::Settings.new("i-1", transport_mode: :carrier_pigeon) }
  end
end
