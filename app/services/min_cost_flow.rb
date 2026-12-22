#
# Finds the largest flow through a network and, of the flows that size, the one
# with the lowest total cost.
#
# Nodes can be any value usable as a hash key. Costs may be negative as long as no
# loop of edges has a negative total cost. The same edges added in the same order
# always give the same answer.
#
class MinCostFlow
  # flow is how much of the edge is in use. reverse is the edge that undoes this one.
  class Edge
    attr_reader :from, :to, :capacity, :cost
    attr_accessor :flow, :reverse

    def initialize(from, to, capacity, cost)
      @from = from
      @to = to
      @capacity = capacity
      @cost = cost
      @flow = 0
    end

    def spare
      capacity - flow
    end

    def push(amount)
      self.flow += amount
      reverse.flow -= amount
    end
  end

  def initialize
    @node_numbers = {}
    @edges_from = []
  end

  # Returns the edge, so its flow can be read after run
  def add_edge(from, to, capacity:, cost: 0)
    from = node_number(from)
    to = node_number(to)
    edge = Edge.new(from, to, capacity, cost)
    # Pushing flow along the reverse edge takes it back off this one, which is how
    # a later path can change an earlier choice
    edge.reverse = Edge.new(to, from, 0, -cost)
    edge.reverse.reverse = edge
    @edges_from[from] << edge
    @edges_from[to] << edge.reverse
    edge
  end

  # Sends flow down the cheapest path with room until no path has any
  def run(source, sink)
    source = node_number(source)
    sink = node_number(sink)
    @base_costs = Array.new(@edges_from.size, 0)
    costs, edge_into = search(source)

    # Measured against what each node cost to reach last time, no edge with room has
    # a negative cost. That lets the searches from here on stop at the sink. Nodes
    # that cannot be reached now never will be, so their base cost does not matter.
    @base_costs = costs.map { |cost| cost.finite? ? cost : 0 }

    while edge_into[sink]
      path = trace_path(edge_into, source, sink)
      amount = path.map(&:spare).min
      path.each { |edge| edge.push(amount) }

      costs, edge_into = search(source, stop_at: sink)
      # Nodes the search did not follow cost at least as much as the sink
      costs.each_with_index { |cost, node| @base_costs[node] += [cost, costs[sink]].min }
    end
  end

  private

  def node_number(node)
    @node_numbers[node] ||= begin
      @edges_from << []
      @edges_from.size - 1
    end
  end

  # The cheapest way to each node from source along edges with room: its cost above
  # the base costs, and the edge it arrives by. This is Bellman-Ford with a queue.
  # With stop_at, nodes that cost at least as much as that node are not followed.
  def search(source, stop_at: nil)
    costs = Array.new(@edges_from.size, Float::INFINITY)
    edge_into = Array.new(@edges_from.size)
    queued = Array.new(@edges_from.size, false)
    costs[source] = 0
    queue = [source]

    until queue.empty?
      node = queue.shift
      queued[node] = false
      next if stop_at && costs[node] >= costs[stop_at]

      @edges_from[node].each do |edge|
        next unless edge.spare.positive?

        to = edge.to
        cost = costs[node] + edge.cost + @base_costs[node] - @base_costs[to]
        next unless cost < costs[to]

        costs[to] = cost
        edge_into[to] = edge
        next if queued[to]

        queue << to
        queued[to] = true
      end
    end

    [costs, edge_into]
  end

  def trace_path(edge_into, source, sink)
    path = []
    node = sink
    until node == source
      path << edge_into[node]
      node = edge_into[node].from
    end
    path
  end
end
