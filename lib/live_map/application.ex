defmodule LiveMap.Application do
  @moduledoc false
  # The process of the cache of the PMTiles archives (LiveMap.PMTiles).

  use Application

  @impl true
  def start(_type, _args) do
    Supervisor.start_link([LiveMap.PMTiles.Cache],
      strategy: :one_for_one,
      name: LiveMap.Supervisor
    )
  end
end

defmodule LiveMap.PMTiles.Cache do
  @moduledoc false
  # The owner of the ETS table of LiveMap.PMTiles: the headers, the root
  # directories and some leaf directories of the archives. It also knows which
  # process reads which part now, for the other processes that need it.

  use GenServer

  def start_link(_opts), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  # The result of `fun`. While a process runs the function of a key, the other
  # processes with the same key wait for its result. When that process ends or
  # raises with no result, one of the others runs its own function.
  def share(key, fun) do
    case join(key) do
      :run -> run(key, fun)
      {:result, result} -> result
      :again -> share(key, fun)
    end
  end

  # With no cache, each process works for itself.
  defp join(key) do
    GenServer.call(__MODULE__, {:join, key}, :infinity)
  catch
    :exit, _reason -> :run
  end

  defp run(key, fun) do
    result = fun.()
    GenServer.cast(__MODULE__, {:leave, key, self(), {:result, result}})
    result
  catch
    kind, reason ->
      GenServer.cast(__MODULE__, {:leave, key, self(), :again})
      :erlang.raise(kind, reason, __STACKTRACE__)
  end

  @impl true
  def init(nil) do
    :ets.new(LiveMap.PMTiles, [
      :named_table,
      :public,
      :set,
      read_concurrency: true,
      write_concurrency: true
    ])

    {:ok, %{}}
  end

  # The state has the work of each key: its process, and the processes that wait.
  @impl true
  def handle_call({:join, key}, {pid, _tag} = from, works) do
    case works do
      %{^key => work} ->
        {:noreply, %{works | key => %{work | waiting: [from | work.waiting]}}}

      _no_work ->
        work = %{pid: pid, monitor: Process.monitor(pid), waiting: []}
        {:reply, :run, Map.put(works, key, work)}
    end
  end

  @impl true
  def handle_cast({:leave, key, pid, reply}, works) do
    case works do
      %{^key => %{pid: ^pid} = work} ->
        Process.demonitor(work.monitor, [:flush])
        {:noreply, finish(works, key, reply)}

      _no_work ->
        {:noreply, works}
    end
  end

  @impl true
  def handle_info({:DOWN, monitor, :process, _pid, _reason}, works) do
    case Enum.find(works, fn {_key, work} -> work.monitor == monitor end) do
      {key, _work} -> {:noreply, finish(works, key, :again)}
      nil -> {:noreply, works}
    end
  end

  defp finish(works, key, reply) do
    {work, works} = Map.pop!(works, key)
    Enum.each(work.waiting, &GenServer.reply(&1, reply))
    works
  end
end
