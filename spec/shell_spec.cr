require "./spec_helper"

class ShellTest < Minitest::Test
  def test_a_plain_word_is_single_quoted
    assert_equal "'/srv/src/'", Ssm::Shell.quote("/srv/src/")
  end

  # The only way to put a single quote inside a single-quoted word: close,
  # escape, reopen.
  def test_an_embedded_quote_is_closed_escaped_and_reopened
    assert_equal %q('it'\''s'), Ssm::Shell.quote("it's")
  end

  # Everything a shell would act on must arrive inert: a name from an operand
  # is not allowed to become syntax on the target.
  def test_shell_metacharacters_are_inert
    ["$(id)", "`id`", "a; rm -rf /", "a\nb", "*"].each do |word|
      quoted = Ssm::Shell.quote(word)

      assert quoted.starts_with?("'")
      assert quoted.ends_with?("'")
      assert_equal word, quoted[1..-2].gsub("'\\''", "'")
    end
  end
end
