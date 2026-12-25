# Single entry point for the spec suite.
#
# minitest registers tests in-process and runs them from an `at_exit` hook, so
# one file has to require every spec: add a require here when adding a spec.
require "./spec_helper"
require "./shell_spec"
require "./command_spec"
require "./settings_spec"
require "./runner_spec"
require "./staging_spec"
require "./pipe_spec"
require "./transport_spec"
require "./port_transport_spec"
require "./history_spec"
require "./remote_line_spec"
require "./live_target_spec"
