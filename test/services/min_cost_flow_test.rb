require 'test_helper'

class MinCostFlowTest < ActiveSupport::TestCase
  def test_uses_the_cheapest_path
    flow = MinCostFlow.new
    dear = flow.add_edge(:source, :sink, capacity: 1, cost: 5)
    cheap = flow.add_edge(:source, :middle, capacity: 1, cost: 2)
    flow.add_edge(:middle, :sink, capacity: 1, cost: 1)
    flow.add_edge(:start, :source, capacity: 1)
    flow.run(:start, :sink)

    assert_equal 1, cheap.flow
    assert_equal 0, dear.flow
  end

  def test_sends_as_much_as_it_can_even_when_that_costs_more
    flow = MinCostFlow.new
    edges = [1, 50].map { |cost| flow.add_edge(:source, :sink, capacity: 2, cost: cost) }
    flow.run(:source, :sink)

    assert_equal [2, 2], edges.map(&:flow)
  end

  def test_a_later_path_can_change_an_earlier_choice
    # a takes x first because it is cheapest, but then b, who can only use x, needs it
    edges = match({ %i[a x] => 1, %i[a y] => 5, %i[b x] => 2 })

    assert_equal [%i[a y], %i[b x]], chosen(edges)
  end

  def test_nothing_flows_when_there_is_no_path
    flow = MinCostFlow.new
    edge = flow.add_edge(:source, :middle, capacity: 1)
    flow.run(:source, :sink)

    assert_equal 0, edge.flow
  end

  # Matches people to things and compares with trying every possible matching
  def test_finds_the_best_matching_for_random_inputs
    rng = Random.new(2027)

    200.times do
      people = (1..rng.rand(1..4)).to_a
      things = %i[w x y z].take(rng.rand(1..4))
      costs = people.product(things).select { rng.rand < 0.6 }.index_with { rng.rand(-20..20) }

      picked = chosen(match(costs))

      assert_equal picked.map(&:first).uniq, picked.map(&:first)
      assert_equal picked.map(&:last).uniq, picked.map(&:last)
      assert_equal best_by_trying_all(people, costs), [picked.size, picked.sum { |pair| costs.fetch(pair) }]
    end
  end

  private

  # costs: { [person, thing] => cost }. Returns { [person, thing] => edge }.
  def match(costs)
    flow = MinCostFlow.new
    costs.keys.map(&:first).uniq.each { |person| flow.add_edge(:source, [:person, person], capacity: 1) }
    costs.keys.map(&:last).uniq.each { |thing| flow.add_edge([:thing, thing], :sink, capacity: 1) }
    edges = costs.to_h { |(person, thing), cost| [[person, thing], flow.add_edge([:person, person], [:thing, thing], capacity: 1, cost: cost)] }
    flow.run(:source, :sink)
    edges
  end

  def chosen(edges)
    edges.select { |_, edge| edge.flow.positive? }.keys
  end

  # [most pairs possible, lowest cost of a matching with that many pairs]
  def best_by_trying_all(people, costs)
    matchings = people.reduce([[]]) do |partial, person|
      partial + partial.flat_map do |pairs|
        costs.keys.select { |who, thing| who == person && pairs.none? { |_, used| used == thing } }.map { |pair| pairs + [pair] }
      end
    end

    most = matchings.map(&:size).max
    [most, matchings.select { |pairs| pairs.size == most }.map { |pairs| pairs.sum { |pair| costs.fetch(pair) } }.min]
  end
end
