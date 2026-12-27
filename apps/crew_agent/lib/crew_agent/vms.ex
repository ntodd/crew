defmodule CrewAgent.VMs do
  @moduledoc """
  This box's job VMs: a DynamicSupervisor of `CrewAgent.VM` servers, and
  what commands and reports need from them (§10.3, §10.6, §10.7).
  """

  require Logger

  alias CrewAgent.{Config, Driver, VM}
  alias CrewAgent.VMs.Cleanup

  @sup CrewAgent.VMs.Supervisor

  def child_spec(_),
    do: %{
      id: @sup,
      start: {DynamicSupervisor, :start_link, [[strategy: :one_for_one, name: @sup]]},
      type: :supervisor
    }

  @doc """
  `vm.start`, idempotent by `vm_id` (§10.3): a VM whose directory exists
  answers ok if it's alive, and `duplicate` if not. Nothing starts while
  a lease is held twice (`CrewAgent.VMs.Cleanup.conflicts/0`): a new VM
  could be given a tap that's still another's.
  """
  def start(cmd) do
    vm_id = cmd.payload.vm_id
    dir = Config.vm_dir(Config.get(), vm_id)

    conflicts = Cleanup.conflicts()

    cond do
      conflicts != [] ->
        {:error, "lease_conflict",
         "leases held twice: " <> Enum.map_join(conflicts, ", ", fn {id, n} -> "#{n} (#{id})" end)}

      File.exists?(dir) ->
        existing(vm_id)

      true ->
        start_new(cmd, vm_id)
    end
  end

  # A VM that has exited is a duplicate even while its server is still
  # registered: it holds unacked logs, or hasn't stopped yet after
  # writing exited.json and emitting vm.exited.
  defp existing(vm_id) do
    cond do
      exited?(vm_id) -> start_result({:error, :duplicate}, vm_id)
      pid = VM.whereis(vm_id) -> await_existing(pid, vm_id)
      Driver.impl().alive?(vm_id) -> :ok
      true -> start_result({:error, :duplicate}, vm_id)
    end
  end

  defp start_new(cmd, vm_id) do
    ref = make_ref()

    case DynamicSupervisor.start_child(@sup, {VM, {:start, cmd, {self(), ref}}}) do
      {:ok, pid} ->
        monitor = Process.monitor(pid)

        result =
          receive do
            {^ref, result} -> result
            {:DOWN, ^monitor, :process, ^pid, reason} -> {:error, reason}
          end

        Process.demonitor(monitor, [:flush])
        start_result(result, vm_id)

      {:error, {:already_started, pid}} ->
        await_existing(pid, vm_id)

      {:error, reason} ->
        start_result({:error, reason}, vm_id)
    end
  end

  # A second caller arriving during the start waits behind handle_continue.
  defp await_existing(pid, vm_id) do
    start_result(GenServer.call(pid, :started, :infinity), vm_id)
  catch
    :exit, {{:shutdown, {:start_failed, reason}}, _} -> start_result({:error, reason}, vm_id)
    :exit, _ -> start_result({:error, :duplicate}, vm_id)
  end

  defp start_result(:ok, _id), do: :ok

  defp start_result({:error, :duplicate}, id),
    do: {:error, "duplicate", "VM #{id} was started before"}

  defp start_result({:error, :no_capacity}, _id),
    do: {:error, "no_capacity", "the Mac's free disk cannot cover the outstanding VM sizes"}

  defp start_result({:error, :image_not_ready}, _id),
    do: {:error, "image_not_ready", "the image isn't ready on this box"}

  defp start_result({:error, reason}, _id) when is_binary(reason),
    do: {:error, "start_failed", reason}

  defp start_result({:error, reason}, _id), do: {:error, "start_failed", inspect(reason)}

  @doc "`vm.stop`: graceful through the guest, or force."
  def stop(vm_id, force, grace_s) do
    case VM.call(vm_id, {:stop, force, grace_s}) do
      :ok ->
        :ok

      {:error, :no_vm} ->
        # No server (it ended, or adoption failed) but the driver may
        # still have it: a forced stop always goes through.
        driver = Driver.impl()
        if driver.alive?(vm_id), do: driver.stop(vm_id, true), else: :ok
    end
  end

  @doc """
  Kills a VM now, recording why in its `vm.exited` detail. A VM the
  agent holds no server for, but the driver has, is killed through the
  driver.
  """
  def kill(vm_id, detail) do
    case VM.call(vm_id, {:kill, detail}) do
      :ok -> :ok
      {:error, :no_vm} -> Driver.impl().stop(vm_id, true)
    end
  end

  @doc "The VMs this agent holds that haven't exited."
  def running_ids, do: Enum.filter(vm_ids(), &(VM.whereis(&1) != nil and not exited?(&1)))

  def image_in_use?(image_id) do
    Enum.any?(vm_ids(), fn id ->
      not exited?(id) and get_in(read_json(id, "vm.json"), ["image", "id"]) == image_id
    end)
  end

  def log_ack(vm_id, epoch, seq) do
    case VM.whereis(vm_id) do
      nil -> :ok
      pid -> GenServer.cast(pid, {:log_ack, epoch, seq})
    end
  end

  @doc "A resend for a VM the agent no longer holds: those lines are gone (§16.2)."
  def log_resend(vm_id, epoch, from_seq) do
    case VM.whereis(vm_id) do
      nil ->
        {:ok, event} =
          CrewProtocol.Event.new("vm.log.gone", %{vm_id: vm_id, epoch: epoch, up_to_seq: from_seq})

        CrewAgent.Outbox.push(event)
        :ok

      pid ->
        GenServer.cast(pid, {:log_resend, epoch, from_seq})
    end
  end

  @doc """
  Adoption on agent start (§10.7), before joining: every VM directory
  without `exited.json` gets its server back.
  """
  def adopt_all do
    for vm_id <- vm_ids(), not exited?(vm_id), is_nil(VM.whereis(vm_id)) do
      case DynamicSupervisor.start_child(@sup, {VM, {:adopt, vm_id}}) do
        {:ok, _} -> :ok
        :ignore -> :ok
        {:error, reason} -> Logger.error("adopting #{vm_id}: #{inspect(reason)}")
      end
    end

    :ok
  end

  @doc """
  Before the agent stops (an update, a service restart): every VM sends
  the lines it holds for its next batch, and while a connection is
  attached, this waits up to `timeout_ms` for the control plane to ack
  every batch. Lines live only in the VMs' servers until then (§16.2),
  and their guests, which had a 204 for them, won't send them again.
  `:ok`, or `:timeout`. `vm_ids` limits it to those VMs (tests).
  """
  def drain_logs(timeout_ms, vm_ids \\ nil) do
    deadline = System.monotonic_time(:millisecond) + timeout_ms

    pids =
      case vm_ids do
        nil -> for {_, pid, _, _} <- DynamicSupervisor.which_children(@sup), is_pid(pid), do: pid
        ids -> ids |> Enum.map(&VM.whereis/1) |> Enum.reject(&is_nil/1)
      end

    drain_logs(pids, deadline, CrewAgent.Outbox.attached?())
  end

  defp drain_logs(pids, deadline, attached?) do
    unacked = Enum.reject(pids, &drained?/1)

    cond do
      unacked == [] or not attached? ->
        :ok

      System.monotonic_time(:millisecond) >= deadline ->
        :timeout

      true ->
        Process.sleep(50)
        drain_logs(unacked, deadline, attached?)
    end
  end

  defp drained?(pid) do
    GenServer.call(pid, :drain_logs, 2_000)
  catch
    :exit, _ -> true
  end

  @doc "A (re)connect: each VM sends its unacknowledged log batches again."
  def connected do
    for {_, pid, _, _} <- DynamicSupervisor.which_children(@sup),
        is_pid(pid),
        do: GenServer.cast(pid, :resend_unacked)

    :ok
  end

  @doc "VMs whose VMM is running: a VM that exited keeps its server while its logs drain."
  def running_count, do: length(running_ids())

  @doc """
  VMs in `starting`: running, but their guest hasn't fetched its payload,
  which only this process holds. The updater waits for none (§10.7).
  """
  def starting_count, do: Enum.count(vm_ids(), &(VM.call(&1, :starting?) == true))

  # box.inventory carries at most this many VMs (CrewProtocol.Event).
  @inventory_max 1000

  @doc "`box.inventory`'s VMs: every live one, then the most recently exited, within the protocol's bound."
  def inventory do
    {live, exited} =
      vm_ids()
      |> Enum.map(&inventory_entry/1)
      |> Enum.split_with(& &1.alive)

    exited = Enum.sort_by(exited, &((&1.exited && &1.exited.at) || 0), :desc)
    Enum.take(live ++ exited, @inventory_max)
  end

  defp inventory_entry(vm_id) do
    exited = read_json(vm_id, "exited.json")
    meta = read_json(vm_id, "vm.json") || %{}

    %{
      vm_id: vm_id,
      alive: is_nil(exited) and (VM.whereis(vm_id) != nil or Driver.impl().alive?(vm_id)),
      since: meta["created_at"],
      exited:
        exited &&
          %{
            reason: exited["reason"],
            exit_status: exited["code"] || 0,
            at: exited["at"] || 0,
            cleanup: if(Cleanup.pending?(vm_id), do: "error", else: "ok")
          }
          |> VM.with_stalled(exited["stalled_flows"])
    }
  end

  defp vm_ids do
    case File.ls(Config.vms_dir(Config.get())) do
      {:ok, names} -> Enum.filter(names, &CrewProtocol.uuid?/1)
      _ -> []
    end
  end

  defp exited?(vm_id),
    do: File.exists?(Path.join(Config.vm_dir(Config.get(), vm_id), "exited.json"))

  defp read_json(vm_id, name) do
    with {:ok, body} <- File.read(Path.join(Config.vm_dir(Config.get(), vm_id), name)),
         {:ok, map} <- Jason.decode(body),
         do: map,
         else: (_ -> nil)
  end

  @doc "Removes the directories of VMs that exited over an hour ago."
  def sweep_exited(max_age_ms \\ 3_600_000) do
    now = System.os_time(:millisecond)

    # A VM whose cleanup is still to finish keeps its record (and lease).
    for vm_id <- vm_ids(),
        not Cleanup.pending?(vm_id),
        exited = read_json(vm_id, "exited.json"),
        now - (exited["at"] || now) > max_age_ms do
      File.rm_rf(Config.vm_dir(Config.get(), vm_id))
    end

    :ok
  end
end
