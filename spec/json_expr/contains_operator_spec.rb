# frozen_string_literal: true

require "json_expr/json_expr"

# `contains` is the `in` operator under another name: the same [haystack, needle] operands, the
# same list membership (through the evaluator's compare), substring, map-key and null results.
RSpec.describe "contains operator" do
  let(:expr) { JsonExpr.new }

  def value(v)
    { value: v }
  end

  # [haystack, needle, vars], covering every case of the in operator specs.
  CASES = [
    # String haystack: substring of the needle's string form.
    ["abcdefghijk", "abc"], ["abcdefghijk", "def"], ["abcdefghijk", "xxx"], ["abcdefghijk", nil],
    [nil, "abc"], ["abc1", 1], ["abc", [1]], ["", ""], ["true", true], ["1.5", 1.5],
    # Array haystack: membership through the evaluator's compare.
    [[], 1], [[], "1"], [[], true], [[], false], [[], nil], [[0, 1], 2], [[1, 2], 0], [[1, 2], 1],
    [[1, 2], 2], [%w[1 2], 1], [[1, 2], "1"], [[true], true], [[nil], nil], [[[1]], [1]], [["a"], "A"],
    # Map haystack: key of the needle's string form, String or Symbol.
    [{ "a" => 1, "b" => 2 }, "c"], [{ "b" => 2, "c" => 3, "0" => 100 }, "a"],
    [{ "b" => 2, "c" => 3, "0" => 100 }, "b"], [{ "b" => 2, "c" => 3, "0" => 100 }, "c"],
    [{ "b" => 2, "c" => 3, "0" => 100 }, 0], [{ "a" => 1 }, nil],
    # Any other haystack: null.
    [5, 1], [true, true], [1.5, 1]
  ].freeze

  it "returns what in returns for every haystack and needle" do
    CASES.each do |haystack, needle|
      via_in = expr.evaluate_expr({ in: [value(haystack), value(needle)] }, {})
      via_contains = expr.evaluate_expr({ contains: [value(haystack), value(needle)] }, {})
      expect(via_contains).to eq(via_in), [haystack, needle].inspect
    end
  end

  it "reads map keys from variables, symbolized audience attributes included" do
    vars = { h: { a: 1 } }
    [["a", true], ["b", false]].each do |needle, expected|
      expect(expr.evaluate_expr({ contains: [{ var: "h" }, value(needle)] }, vars)).to be(expected)
      expect(expr.evaluate_expr({ in: [{ var: "h" }, value(needle)] }, vars)).to be(expected)
    end
  end

  it "is haystack first, as in is" do
    expect(expr.evaluate_expr({ contains: [value("abc1"), value(1)] }, {})).to be(true)
    expect(expr.evaluate_expr({ contains: [value(1), value("abc1")] }, {})).to be_nil
    expect(expr.evaluate_expr({ contains: [value(%w[a b]), value("a")] }, {})).to be(true)
    expect(expr.evaluate_expr({ contains: [value("a"), value(%w[a b])] }, {})).to be(false)
  end

  it "evaluates as a boolean audience filter exactly like in" do
    CASES.each do |haystack, needle|
      via_in = expr.evaluate_boolean_expr({ in: [value(haystack), value(needle)] }, {})
      via_contains = expr.evaluate_boolean_expr({ contains: [value(haystack), value(needle)] }, {})
      expect(via_contains).to eq(via_in), [haystack, needle].inspect
    end
  end

  it "keeps in unchanged and maps contains to the same operator" do
    expect(expr.operators[:in]).to be_a(InOperator)
    expect(expr.operators[:contains]).to equal(expr.operators[:in])
  end

  # A null or missing operand list gives null for both names.
  it "gives null for malformed operands, as in does" do
    [nil, [], [value("a")], "x"].each do |operands|
      expect(expr.evaluate_expr({ contains: operands }, {})).to eq(expr.evaluate_expr({ in: operands }, {})),
                                                                 operands.inspect
    end
  end
end
