defmodule Crew.VMs.ServerTest do
  @moduledoc "A VM's life through its server (§8.6): GitHub stubbed, the test process as the agent."
  use Crew.VMCase

  alias Crew.Boxes

  setup %{repo: repo, box: box} do
    GitHubStub.stub(github_routes(repo))
    online(box)
    :ok
  end

  describe "flows a box reset as stalled" do
    test "are counted against the box once, and announced", %{box: box, repo: repo} do
      Crew.Activity.subscribe()
      since = DateTime.add(DateTime.utc_now(), -7, :day)
      id = place(box, repo)
      to_idle(box, id)
      assert VMs.stalled_flows(box.id, since) == 0

      exited = %{
        "vm_id" => id,
        "reason" => "poweroff",
        "cleanup" => "ok",
        "stalled_flows" => 2
      }

      agent_event(box, "vm.exited", exited)
      assert_receive {:activity, %{kind: "flows_stalled"} = event}
      assert event.box_id == box.id
      assert event.message =~ box.name
      assert event.message =~ "2 stalled connections"
      await_state(id, "destroyed")
      assert VMs.stalled_flows(box.id, since) == 2

      # vm.exited is resent until it's acknowledged.
      agent_event(box, "vm.exited", exited)
      refute_receive {:activity, %{kind: "flows_stalled"}}, 50
      assert VMs.stalled_flows(box.id, since) == 2
      assert VMs.stalled_flows(box.id, DateTime.add(DateTime.utc_now(), 1, :hour)) == 0
    end

    test "are counted from the inventory when their vm.exited never came", %{box: box, repo: repo} do
      Crew.Activity.subscribe()
      id = place(box, repo)
      to_idle(box, id)

      entry = %{
        "vm_id" => id,
        "alive" => false,
        "exited" => %{"reason" => "poweroff", "cleanup" => "ok", "at" => 5, "stalled_flows" => 3}
      }

      agent_event(box, "box.inventory", %{"vms" => [entry], "images" => []})
      assert_receive {:activity, %{kind: "flows_stalled"}}
      await_state(id, "destroyed")
      assert VMs.stalled_flows(box.id, DateTime.add(DateTime.utc_now(), -7, :day)) == 3
    end

    test "count by when they were reported, not when the VM was requested", %{
      box: box,
      repo: repo
    } do
      id = place(box, repo)
      to_idle(box, id)
      long_ago = DateTime.add(DateTime.utc_now(), -8, :day)

      Crew.Repo.update_all(from(v in Crew.VMs.VM, where: v.id == ^id),
        set: [requested_at: long_ago]
      )

      agent_event(box, "vm.exited", %{
        "vm_id" => id,
        "reason" => "poweroff",
        "cleanup" => "ok",
        "stalled_flows" => 1
      })

      await_state(id, "destroyed")
      assert VMs.stalled_flows(box.id, DateTime.add(DateTime.utc_now(), -7, :day)) == 1
    end

    test "aren't announced when there were none", %{box: box, repo: repo} do
      Crew.Activity.subscribe()
      id = place(box, repo)
      to_idle(box, id)
      agent_event(box, "vm.exited", %{"vm_id" => id, "reason" => "poweroff", "cleanup" => "ok"})
      await_state(id, "destroyed")
      refute_received {:activity, %{kind: "flows_stalled"}}
    end
  end

  describe "a placement" do
    test "registers a runner with the class's labels and sends vm.start with its JIT config", %{
      box: box,
      repo: repo,
      image: image
    } do
      id = place(box, repo)
      vm = VMs.get!(id)
      assert vm.state == "requested"
      assert vm.name =~ ~r/\Acrew-[a-z0-9]{4}-m4-[0-9a-f]{10}\z/

      assert_receive {:jit_requested, body}
      assert body["name"] == vm.name
      assert body["labels"] == ["crew-m"]

      cmd = assert_command("vm.start")
      refute Map.has_key?(cmd.payload, :strict_registry_cache)
      assert cmd.payload.vm_id == id
      assert cmd.payload.image.id == image.id
      assert cmd.payload.labels == ["crew-m"]
      assert cmd.payload.policy.fork_prs == "refuse"
      assert is_binary(cmd.payload.jit_config)
      # GitHub's JIT configs leave the runner free to update itself; the
      # guest refuses one that is (§13.5 step 7).
      files = cmd.payload.jit_config |> Base.decode64!() |> Jason.decode!()
      assert (files[".runner"] |> Base.decode64!() |> Jason.decode!())["DisableUpdate"] == true

      vm = eventually(fn -> VMs.get!(id).start_op_id && VMs.get!(id) end)
      assert vm.runner_id
      assert vm.start_op_id == cmd.op_id
      # The JIT config is never stored (§6.3).
      refute Repo.get!(Crew.Operations.Operation, cmd.op_id).args["jit_config"] ==
               cmd.payload.jit_config
    end

    test "requires cache-only pulls when the deployment opts in", %{box: box, repo: repo} do
      Repo.update_all(Crew.Caches.Config, set: [strict_registry_cache: true])
      place(box, repo)
      assert assert_command("vm.start").payload.strict_registry_cache
    end

    test "walks to idle on the agent's events, and a success clears the box's failures", %{
      box: box,
      repo: repo
    } do
      Repo.update!(Ecto.Changeset.change(box, consecutive_failures: 2))
      id = place(box, repo)
      cmd = assert_command("vm.start")
      ack_start(box, cmd)
      assert await_state(id, "starting").alive

      agent_event(box, "vm.state", %{"vm_id" => id, "state" => "booted", "at" => 1})
      await_state(id, "booted")
      agent_event(box, "vm.state", %{"vm_id" => id, "state" => "runner_listening", "at" => 2})
      vm = await_state(id, "idle")

      assert vm.started_at && vm.booted_at && vm.idle_at
      assert Boxes.get!(box.id).consecutive_failures == 0

      kinds =
        Repo.all(
          from e in Crew.VMs.VMEvent, where: e.vm_id == ^id, order_by: e.at, select: e.kind
        )

      assert "start_result" in kinds and "runner_listening" in kinds
    end

    test "a refused vm.start fails it and deletes the runner", %{box: box, repo: repo} do
      id = place(box, repo)
      cmd = assert_command("vm.start")
      ack_start(box, cmd, "error", "no_capacity")

      vm = await_state(id, "failed")
      assert vm.fail_reason == "start_error"

      assert_enqueued(
        worker: Crew.VMs.DeleteRunner,
        args: %{repo_id: repo.id, runner_id: vm.runner_id}
      )

      assert Boxes.get!(box.id).consecutive_failures == 1
    end

    test "image_not_ready takes the image off the box until it's prepared again", %{
      box: box,
      repo: repo
    } do
      id = place(box, repo)
      vm = VMs.get!(id)
      ack_start(box, assert_command("vm.start"), "error", "image_not_ready")
      assert await_state(id, "failed").fail_reason == "image_not_ready"
      assert Crew.Images.box_states()[{box.id, vm.image_id}] == "failed"
      # It's the box's word, so it counts as the box's failure; a box that
      # keeps saying it can't be placed on.
      assert Boxes.get!(box.id).consecutive_failures == 1
    end

    test "one stale image refused by a whole batch counts once", %{box: box, repo: repo} do
      ids = for _ <- 1..3, do: place(box, repo)
      cmds = for _ <- ids, do: assert_command("vm.start")
      Enum.each(cmds, &ack_start(box, &1, "error", "image_not_ready"))
      for id <- ids, do: await_state(id, "failed")

      assert Boxes.get!(box.id).consecutive_failures == 1
      refute Boxes.get!(box.id).quarantined_until
    end

    test "a refusal older than the box's newer ready report leaves the image ready", %{
      box: box,
      repo: repo
    } do
      id = place(box, repo)
      vm = VMs.get!(id)
      cmd = assert_command("vm.start")
      Crew.Images.put_box_state(box.id, vm.image_id, "ready")
      ack_start(box, cmd, "error", "image_not_ready")
      await_state(id, "failed")

      assert Crew.Images.box_states()[{box.id, vm.image_id}] == "ready"
    end

    test "a box can't dodge the strike by reporting ready again after each placement", %{
      box: box,
      repo: repo
    } do
      for _ <- 1..3 do
        id = place(box, repo)
        vm = VMs.get!(id)
        cmd = assert_command("vm.start")
        Crew.Images.put_box_state(box.id, vm.image_id, "ready")
        ack_start(box, cmd, "error", "image_not_ready")
        await_state(id, "failed")
        assert Crew.Images.box_states()[{box.id, vm.image_id}] == "ready"
      end

      assert Boxes.get!(box.id).quarantined_until
    end

    test "a refusal still counts after the box's inventory dropped the image", %{
      box: box,
      repo: repo
    } do
      id = place(box, repo)
      vm = VMs.get!(id)
      cmd = assert_command("vm.start")

      Repo.delete_all(
        from(bi in Crew.Images.BoxImage,
          where: bi.box_id == ^box.id and bi.image_id == ^vm.image_id
        )
      )

      ack_start(box, cmd, "error", "image_not_ready")
      await_state(id, "failed")
      assert Boxes.get!(box.id).consecutive_failures == 1
    end

    test "a batch counts once even when the inventory drops the image between refusals", %{
      box: box,
      repo: repo
    } do
      for _ <- 1..2, do: place(box, repo)
      [ca, cb] = for _ <- 1..2, do: assert_command("vm.start")
      {a, b} = {ca.payload.vm_id, cb.payload.vm_id}
      image_id = VMs.get!(a).image_id

      ack_start(box, ca, "error", "image_not_ready")
      await_state(a, "failed")

      Repo.delete_all(
        from(bi in Crew.Images.BoxImage, where: bi.box_id == ^box.id and bi.image_id == ^image_id)
      )

      ack_start(box, cb, "error", "image_not_ready")
      await_state(b, "failed")
      assert Boxes.get!(box.id).consecutive_failures == 1
    end

    test "a box that keeps answering image_not_ready is quarantined", %{box: box, repo: repo} do
      for _ <- 1..3 do
        Crew.Images.put_box_state(
          box.id,
          Repo.get_by!(Crew.Images.Image, arch: "arm64").id,
          "ready"
        )

        id = place(box, repo)
        ack_start(box, assert_command("vm.start"), "error", "image_not_ready")
        await_state(id, "failed")
      end

      assert Boxes.get!(box.id).quarantined_until
    end

    test "three failures in a row quarantine the box for 5 minutes", %{box: box, repo: repo} do
      Crew.Activity.subscribe()

      for _ <- 1..3 do
        id = place(box, repo)
        ack_start(box, assert_command("vm.start"), "error", "boom")
        await_state(id, "failed")
      end

      box = Boxes.get!(box.id)
      assert box.quarantined_until
      assert DateTime.diff(box.quarantined_until, DateTime.utc_now()) in 290..300
      assert_receive {:activity, %{kind: "box_quarantined"}}
    end

    test "another box's agent can't report on this VM", %{box: box, repo: repo} do
      id = place(box, repo)
      other = box_fixture(name: "other")

      assert {:error, _} =
               agent_event(other, "vm.state", %{
                 "vm_id" => id,
                 "state" => "runner_listening",
                 "at" => 1
               })

      assert VMs.get!(id).state == "requested"
    end
  end

  describe "jobs" do
    test "an in_progress naming the VM's runner makes it busy and links the job", %{
      box: box,
      repo: repo
    } do
      job = queued_job(repo, id: 501)
      id = place(box, repo)
      vm = to_idle(box, id)

      {:ok, _} =
        Jobs.handle_workflow_job(
          workflow_job_payload(repo,
            id: 501,
            run_id: job.github_run_id,
            status: "in_progress",
            runner_name: vm.name
          )
        )

      vm = await_state(id, "busy")
      assert vm.job_id == job.id

      # The link is written just after the VM's transition.
      job = eventually(fn -> (j = Jobs.get_job!(job.id)) && j.vm_id && j end)
      assert job.vm_id == id
      refute job.taken_cross_class
      assert eventually(fn -> Map.has_key?(Boxes.get!(box.id).last_repo_ran_at, repo.id) end)

      {:ok, _} =
        Jobs.handle_workflow_job(
          workflow_job_payload(repo,
            id: 501,
            run_id: job.github_run_id,
            status: "completed",
            conclusion: "success",
            runner_name: vm.name
          )
        )

      assert await_state(id, "finished").finished_at
    end

    test "a busy VM whose guest powers off is finished and then destroyed at once", %{
      box: box,
      repo: repo
    } do
      job = queued_job(repo, id: 505)
      id = place(box, repo)
      vm = to_idle(box, id)

      {:ok, _} =
        Jobs.handle_workflow_job(
          workflow_job_payload(repo,
            id: 505,
            run_id: job.github_run_id,
            status: "in_progress",
            runner_name: vm.name
          )
        )

      await_state(id, "busy")

      agent_event(box, "vm.exited", %{"vm_id" => id, "reason" => "poweroff", "cleanup" => "ok"})
      vm = await_state(id, "destroyed")
      assert vm.finished_at

      # The completed webhook after that changes nothing.
      {:ok, job} =
        Jobs.handle_workflow_job(
          workflow_job_payload(repo,
            id: 505,
            run_id: job.github_run_id,
            status: "completed",
            conclusion: "success",
            runner_name: vm.name
          )
        )

      assert job.vm_id == id
      assert VMs.get!(id).state == "destroyed"
    end

    test "the job's summary is final once its VM is destroyed, after its completed", %{
      box: box,
      repo: repo
    } do
      job = queued_job(repo, id: 506)
      id = place(box, repo)
      vm = to_idle(box, id)
      started = workflow_job_payload(repo, id: 506, run_id: job.github_run_id)

      {:ok, _} =
        Jobs.handle_workflow_job(
          put_in(started, ["workflow_job", "status"], "in_progress")
          |> put_in(["workflow_job", "runner_name"], vm.name)
        )

      await_state(id, "busy")
      t0 = DateTime.to_unix(~U[2026-11-03 10:00:05Z])
      vm_metric_fixture(VMs.get!(id), t0 + 5, mem_used_mib: 1500)

      {:ok, done} =
        Jobs.handle_workflow_job(
          workflow_job_payload(repo,
            id: 506,
            run_id: job.github_run_id,
            status: "completed",
            conclusion: "success",
            completed_at: "2026-11-03T10:00:20Z",
            runner_name: vm.name
          )
        )

      assert %{peak_mem_mib: 1500, coverage: nil} = Repo.get!(Jobs.Job, done.id)

      # The last reading lands before the VM goes.
      vm_metric_fixture(VMs.get!(id), t0 + 20, mem_used_mib: 4000)
      agent_event(box, "vm.exited", %{"vm_id" => id, "reason" => "poweroff", "cleanup" => "ok"})
      await_state(id, "destroyed")

      assert %{peak_mem_mib: 4000, coverage: coverage} =
               eventually(fn ->
                 j = Repo.get!(Jobs.Job, done.id)
                 j.coverage && j
               end)

      assert is_float(coverage)
    end

    test "a busy VM whose cleanup failed stays finished, holding its allocation", %{
      box: box,
      repo: repo
    } do
      job = queued_job(repo, id: 506)
      id = place(box, repo)
      vm = to_idle(box, id)

      {:ok, _} =
        Jobs.handle_workflow_job(
          workflow_job_payload(repo,
            id: 506,
            run_id: job.github_run_id,
            status: "in_progress",
            runner_name: vm.name
          )
        )

      await_state(id, "busy")

      agent_event(box, "vm.exited", %{"vm_id" => id, "reason" => "poweroff", "cleanup" => "error"})

      vm = await_state(id, "finished")
      refute vm.alive
      Process.sleep(50)
      assert VMs.get!(id).state == "finished"
    end

    test "a VM that exits before GitHub names its job holds its share until its runner is gone",
         %{box: box, repo: repo} do
      Application.put_env(:crew, :vm_timers_ms, %{delete_retry: 50})
      GitHubStub.stub(github_routes(repo, delete_status: 422))
      id = place(box, repo)
      to_idle(box, id)
      runner_id = VMs.get!(id).runner_id

      agent_event(box, "vm.state", %{"vm_id" => id, "state" => "job_started", "at" => 3})
      await_state(id, "busy")
      agent_event(box, "vm.exited", %{"vm_id" => id, "reason" => "poweroff", "cleanup" => "ok"})

      # 422: the runner is on a job somewhere. It stays counted, and the
      # delete is tried again.
      assert_receive {:runner_deleted, path}
      assert String.ends_with?(path, "/#{runner_id}")
      assert_receive {:runner_deleted, _}, 1_000
      assert %{state: "finished", alive: false} = VMs.get!(id)
      assert VMs.allocation(box.id).count == 1

      GitHubStub.stub(github_routes(repo, delete_status: 404))
      await_state(id, "destroyed")
      assert VMs.allocation(box.id).count == 0
    end

    @tag timers: %{delete_retry: 50}
    test "with a failed cleanup it waits for both the cleanup and its runner", %{
      box: box,
      repo: repo
    } do
      GitHubStub.stub(github_routes(repo, delete_status: 422))
      id = place(box, repo)
      to_idle(box, id)

      agent_event(box, "vm.state", %{"vm_id" => id, "state" => "job_started", "at" => 3})
      await_state(id, "busy")

      agent_event(box, "vm.exited", %{
        "vm_id" => id,
        "reason" => "poweroff",
        "cleanup" => "error"
      })

      assert_receive {:runner_deleted, _}
      agent_event(box, "vm.exited", %{"vm_id" => id, "reason" => "poweroff", "cleanup" => "ok"})

      # The cleanup has settled; the runner is still busy, so its delete
      # keeps being retried.
      eventually(fn -> VMs.get!(id).fail_reason == "unlinked" end)
      assert_receive {:runner_deleted, _}, 1_000
      assert %{state: "finished", fail_reason: "unlinked"} = VMs.get!(id)
      assert VMs.allocation(box.id).count == 1

      GitHubStub.stub(github_routes(repo, delete_status: 404))
      await_state(id, "destroyed")
    end

    @tag timers: %{finished_grace: 10, finished_force: 10, check: 50}
    test "with a failed cleanup and its runner gone, it asks the box until it's cleaned up", %{
      box: box,
      repo: repo
    } do
      GitHubStub.stub(github_routes(repo, delete_status: 404))
      id = place(box, repo)
      to_idle(box, id)
      agent_event(box, "vm.state", %{"vm_id" => id, "state" => "job_started", "at" => 3})
      await_state(id, "busy")

      agent_event(box, "vm.exited", %{
        "vm_id" => id,
        "reason" => "poweroff",
        "cleanup" => "error"
      })

      assert_receive {:runner_deleted, _}
      eventually(fn -> VMs.get!(id).fail_reason == nil end)
      assert VMs.allocation(box.id).count == 1
      assert_command("box.inventory", 1_000)

      entry = %{
        "vm_id" => id,
        "alive" => false,
        "exited" => %{"reason" => "poweroff", "cleanup" => "ok", "at" => 5}
      }

      agent_event(box, "box.inventory", %{"vms" => [entry], "images" => []})
      await_state(id, "destroyed")
    end

    @tag timers: %{delete_retry: 50}
    test "a later report of a failed cleanup keeps it until both settle", %{box: box, repo: repo} do
      GitHubStub.stub(github_routes(repo, delete_status: 422))
      id = place(box, repo)
      to_idle(box, id)
      agent_event(box, "vm.state", %{"vm_id" => id, "state" => "job_started", "at" => 3})
      await_state(id, "busy")
      agent_event(box, "box.inventory", %{"vms" => [], "images" => []})
      assert_receive {:runner_deleted, _}

      entry = %{
        "vm_id" => id,
        "alive" => false,
        "exited" => %{"reason" => "poweroff", "cleanup" => "error", "at" => 5}
      }

      agent_event(box, "box.inventory", %{"vms" => [entry], "images" => []})
      eventually(fn -> VMs.get!(id).fail_reason == "unlinked_cleanup" end)

      GitHubStub.stub(github_routes(repo, delete_status: 404))
      eventually(fn -> VMs.get!(id).fail_reason == nil end)
      assert %{state: "finished"} = VMs.get!(id)
      assert VMs.allocation(box.id).count == 1
    end

    test "a short job's exit can come before GitHub's webhooks", %{box: box, repo: repo} do
      job = queued_job(repo, id: 507)
      id = place(box, repo)
      vm = to_idle(box, id)

      agent_event(box, "vm.state", %{"vm_id" => id, "state" => "job_started", "at" => 3})
      await_state(id, "busy")
      agent_event(box, "vm.state", %{"vm_id" => id, "state" => "job_finished", "at" => 4})
      agent_event(box, "vm.exited", %{"vm_id" => id, "reason" => "poweroff", "cleanup" => "ok"})
      vm_after = await_state(id, "destroyed")
      assert vm_after.fail_reason == nil
      assert Boxes.get!(box.id).consecutive_failures == 0
      eventually(fn -> Server.whereis(id) == nil end)

      for status <- ["in_progress", "completed"] do
        {:ok, _} =
          Jobs.handle_workflow_job(
            workflow_job_payload(repo,
              id: 507,
              run_id: job.github_run_id,
              status: status,
              conclusion: if(status == "completed", do: "success"),
              runner_name: vm.name
            )
          )
      end

      assert Jobs.get_job!(job.id).vm_id == id
      assert VMs.get!(id).job_id == job.id
      assert VMs.get!(id).state == "destroyed"
    end

    test "a VM busy on the guest's hook that exits with a cleanup error still links its job",
         %{box: box, repo: repo} do
      job = queued_job(repo, id: 508)
      id = place(box, repo)
      vm = to_idle(box, id)

      agent_event(box, "vm.state", %{"vm_id" => id, "state" => "job_started", "at" => 3})
      await_state(id, "busy")

      agent_event(box, "vm.exited", %{"vm_id" => id, "reason" => "poweroff", "cleanup" => "error"})

      await_state(id, "finished")

      for status <- ["in_progress", "completed"] do
        {:ok, _} =
          Jobs.handle_workflow_job(
            workflow_job_payload(repo,
              id: 508,
              run_id: job.github_run_id,
              status: status,
              conclusion: if(status == "completed", do: "success"),
              runner_name: vm.name
            )
          )
      end

      assert eventually(fn -> VMs.get!(id).job_id end) == job.id
      assert eventually(fn -> Jobs.get_job!(job.id).vm_id end) == id
      assert VMs.get!(id).state == "finished"
    end

    test "a job taken across classes is flagged", %{box: box, repo: repo} do
      job = queued_job(repo, id: 502, labels: ["crew-m"])
      id = place(box, repo, label_key: ["crew-m", "self-hosted"])
      vm = to_idle(box, id)

      {:ok, _} =
        Jobs.handle_workflow_job(
          workflow_job_payload(repo,
            id: 502,
            run_id: job.github_run_id,
            status: "in_progress",
            runner_name: vm.name
          )
        )

      await_state(id, "busy")
      assert eventually(fn -> Jobs.get_job!(job.id).taken_cross_class end)
    end

    test "a spare VM that takes a regular alias job stays spare, and the job regular", %{
      box: box,
      repo: repo
    } do
      Repo.insert!(%Crew.Sizes.LabelAlias{
        labels: ["self-hosted"],
        labels_key: "self-hosted",
        size_id: size_m().id,
        arch: "any"
      })

      job = queued_job(repo, id: 504, labels: ["self-hosted"])
      assert job.classification == "ours" and job.aliased and not job.spare

      id = place(box, repo, label_key: ["crew-m-spare", "self-hosted"], spare: true)
      vm = to_idle(box, id)

      {:ok, _} =
        Jobs.handle_workflow_job(
          workflow_job_payload(repo,
            id: 504,
            run_id: job.github_run_id,
            status: "in_progress",
            runner_name: vm.name
          )
        )

      assert await_state(id, "busy").spare
      assert eventually(fn -> Jobs.get_job!(job.id).taken_cross_class end)
      refute Jobs.get_job!(job.id).spare
    end

    test "another deployment's runner name is left alone", %{repo: repo} do
      job = queued_job(repo, id: 503)

      {:ok, job} =
        Jobs.handle_workflow_job(
          workflow_job_payload(repo,
            id: 503,
            run_id: job.github_run_id,
            status: "in_progress",
            runner_name: "crew-zzzz-m4-0123456789"
          )
        )

      assert job.vm_id == nil
    end

    test "a refused fork PR's job on a Crew runner is stopped at once", %{box: box, repo: repo} do
      Crew.Activity.subscribe()
      run_id = 9001

      {:ok, _} =
        Jobs.handle_workflow_run(
          workflow_run_payload(repo, id: run_id, head_repo: "evil/fork", event: "pull_request")
        )

      {:ok, job} = Jobs.handle_workflow_job(workflow_job_payload(repo, id: 504, run_id: run_id))
      assert job.unsatisfiable_reason == "fork PRs are refused on this repo"

      id = place(box, repo)
      vm = to_idle(box, id)

      {:ok, _} =
        Jobs.handle_workflow_job(
          workflow_job_payload(repo,
            id: 504,
            run_id: run_id,
            status: "in_progress",
            runner_name: vm.name
          )
        )

      stop = assert_command("vm.stop")
      assert stop.payload.vm_id == id
      assert stop.payload.reason == "refused"
      assert stop.payload.force
      assert_receive {:activity, %{kind: "fork_refused"}}
    end
  end

  describe "timeouts (§8.6)" do
    @tag timers: %{ack: 50}
    test "no ack: the runner is deleted first, then the VM fails with a forced stop", %{
      box: box,
      repo: repo
    } do
      id = place(box, repo)
      assert_command("vm.start")
      assert_receive {:runner_deleted, _}, 1_000
      vm = await_state(id, "failed")
      assert vm.fail_reason == "agent_timeout"
      stop = assert_command("vm.stop")
      assert stop.payload.force
    end

    @tag timers: %{ack: 50}
    test "a spare VM times out like any other", %{box: box, repo: repo} do
      id = place(box, repo, label_key: ["crew-m-spare"], spare: true)
      assert_command("vm.start")
      assert_receive {:runner_deleted, _}, 1_000
      assert await_state(id, "failed").fail_reason == "agent_timeout"
      assert assert_command("vm.stop").payload.force
    end

    @tag timers: %{boot: 50}
    test "a 422 means the runner has a job: the VM is busy", %{box: box, repo: repo} do
      GitHubStub.stub(github_routes(repo, delete_status: 422))
      id = place(box, repo)
      ack_start(box, assert_command("vm.start"))
      await_state(id, "starting")
      assert_receive {:runner_deleted, _}, 1_000
      await_state(id, "busy")
    end

    @tag timers: %{jit: 200}
    test "a local write limit pauses the request timer until registration can resume", %{
      inst: inst,
      box: box,
      repo: repo
    } do
      alias Crew.GitHub.Budget

      for _ <- 1..60 do
        {:ok, ref} = Budget.acquire(inst, :essential, :jit)
        Budget.release(inst, ref, 201, %{})
      end

      id = place(box, repo)
      eventually(fn -> Repo.get_by(Crew.VMs.VMEvent, vm_id: id, kind: "jit_budget_wait") end)
      pid = Server.whereis(id)
      state = :sys.get_state(pid)
      refute Map.has_key?(state.timers, :jit)
      assert Process.read_timer(state.timers.jit_budget) > 30_000
      assert VMs.get!(id).state == "requested"

      Budget.reset()
      send(pid, {:timeout, make_ref(), :jit_budget})
      assert :sys.get_state(pid).timers.jit_budget == state.timers.jit_budget
      Process.cancel_timer(state.timers.jit_budget)
      send(pid, {:timeout, state.timers.jit_budget, :jit_budget})
      assert assert_command("vm.start").payload.vm_id == id
    end

    @tag timers: %{jit: 50, jit_retry: 10}
    test "no JIT config: jit_timeout", %{box: box, repo: repo} do
      GitHubStub.stub(
        Map.put(
          github_routes(repo),
          {"POST", "/repos/#{repo.full_name}/actions/runners/generate-jitconfig"},
          {500, %{}}
        )
      )

      id = place(box, repo)
      assert await_state(id, "failed").fail_reason == "jit_timeout"
      refute_received {:dispatch, %{type: "vm.start"}}
    end
  end

  describe "review fixes" do
    test "the busy deadline fires once, then retries with a forced stop and an inventory", %{
      box: box,
      repo: repo
    } do
      Application.put_env(:crew, :job_max_s, 0)
      Application.put_env(:crew, :vm_timers_ms, %{deadline_retry: 150})
      on_exit(fn -> Application.delete_env(:crew, :job_max_s) end)

      job = queued_job(repo, id: 601)
      id = place(box, repo)
      ack_start(box, assert_command("vm.start"))
      await_state(id, "starting")
      # in_progress before runner_listening: the boot timer gives way to the deadline.
      {:ok, _} =
        Jobs.handle_workflow_job(
          workflow_job_payload(repo,
            id: 601,
            run_id: job.github_run_id,
            status: "in_progress",
            runner_name: VMs.get!(id).name
          )
        )

      await_state(id, "busy")

      stop = assert_command("vm.stop")
      assert stop.payload.reason == "deadline" and stop.payload.force
      refute_receive {:dispatch, %{type: "vm.stop"}}, 100
      assert_command("vm.stop", 500)
      assert_command("box.inventory", 500)
    end

    test "a crashed server comes back from the database, without a second JIT config", %{
      box: box,
      repo: repo
    } do
      id = place(box, repo)
      assert_receive {:jit_requested, _}
      assert_command("vm.start")
      eventually(fn -> VMs.get!(id).start_op_id end)

      kill_server(id)
      assert await_state(id, "failed").fail_reason == "cp_restart"
      refute_received {:jit_requested, _}
    end

    test "servers crashing one after another each come back, and the others stay up", %{
      box: box,
      repo: repo
    } do
      bystander = place(box, repo)
      assert_command("vm.start")
      pid = Server.whereis(bystander)

      for _ <- 1..5 do
        id = place(box, repo)
        assert_command("vm.start")
        eventually(fn -> VMs.get!(id).start_op_id end)
        kill_server(id)
        assert await_state(id, "failed").fail_reason == "cp_restart"
      end

      assert Server.whereis(bystander) == pid
    end

    @tag timers: %{boot: 100}
    test "a crashed server rebuilds its timers", %{box: box, repo: repo} do
      id = place(box, repo)
      ack_start(box, assert_command("vm.start"))
      await_state(id, "starting")
      pid = kill_server(id)
      eventually(fn -> Server.whereis(id) not in [nil, pid] end)
      assert await_state(id, "failed").fail_reason == "boot_timeout"
    end

    @tag timers: %{boot: 500}
    test "a timer that fires just as its state ends neither crashes the server nor times out the next state",
         %{box: box, repo: repo} do
      id = place(box, repo)
      ack_start(box, assert_command("vm.start"))
      await_state(id, "starting")
      pid = Server.whereis(id)

      # booted is queued first, and the boot timer fires behind it: the
      # server disarms a timer whose message is already in its mailbox.
      :sys.suspend(pid)
      boot_timer = :sys.get_state(pid).timers.state
      agent_event(box, "vm.state", %{"vm_id" => id, "state" => "booted", "at" => 1})
      assert is_integer(Process.read_timer(boot_timer)), "the boot timer fired before booted"
      eventually(fn -> Process.read_timer(boot_timer) == false end)
      :sys.resume(pid)

      await_state(id, "booted")
      assert Server.whereis(id) == pid
      refute_receive {:runner_deleted, _}, 300
      assert VMs.get!(id).state == "booted"
    end

    test "the JIT config isn't in the server's status, which crash reports print", %{
      box: box,
      repo: repo
    } do
      id = place(box, repo)
      cmd = assert_command("vm.start")

      status =
        id
        |> Server.whereis()
        |> :sys.get_status()
        |> inspect(limit: :infinity, printable_limit: :infinity)

      refute status =~ cmd.payload.jit_config
      assert status =~ "redacted"
    end

    test "a pre-job exit with cleanup done frees the allocation at once", %{box: box, repo: repo} do
      id = place(box, repo)
      ack_start(box, assert_command("vm.start"))
      await_state(id, "starting")

      agent_event(box, "vm.exited", %{"vm_id" => id, "reason" => "boot_failed", "cleanup" => "ok"})

      vm = await_state(id, "destroyed")
      assert vm.fail_reason == "boot_failed"
      assert vm.failed_at
      assert Crew.Boxes.get!(box.id).consecutive_failures == 1
    end

    @tag timers: %{boot: 50}
    test "a VM made busy by a 422 links the job when GitHub names it", %{box: box, repo: repo} do
      GitHubStub.stub(github_routes(repo, delete_status: 422))
      job = queued_job(repo, id: 602)
      id = place(box, repo)
      ack_start(box, assert_command("vm.start"))
      assert await_state(id, "busy").job_id == nil

      {:ok, _} =
        Jobs.handle_workflow_job(
          workflow_job_payload(repo,
            id: 602,
            run_id: job.github_run_id,
            status: "in_progress",
            runner_name: VMs.get!(id).name
          )
        )

      assert eventually(fn -> VMs.get!(id).job_id end) == job.id
      assert eventually(fn -> Jobs.get_job!(job.id).vm_id end) == id
    end

    test "a VM's class accounting leaves the scheduler's excess_since alone", %{
      box: box,
      repo: repo
    } do
      at = DateTime.add(DateTime.utc_now(), -42) |> DateTime.truncate(:microsecond)

      Repo.insert!(%Crew.Scheduler.ClassState{
        repo_id: repo.id,
        class_hash: VM.class_hash(["crew-m"]),
        class_key: ["crew-m"],
        excess_since: at,
        updated_at: DateTime.utc_now()
      })

      id = place(box, repo)
      ack_start(box, assert_command("vm.start"), "error", "boom")
      await_state(id, "failed")

      cs =
        eventually(fn ->
          (cs = Repo.get_by!(Crew.Scheduler.ClassState, repo_id: repo.id)) &&
            cs.consecutive_failures == 1 && cs
        end)

      assert cs.last_error == "start_error"
      assert DateTime.compare(cs.excess_since, at) == :eq
    end

    test "a class that has failed a great many times backs off 300 s", %{box: box, repo: repo} do
      id = place(box, repo)
      vm = VMs.get!(id)

      Repo.insert!(%Crew.Scheduler.ClassState{
        repo_id: repo.id,
        class_hash: vm.class_hash,
        class_key: vm.class_key,
        consecutive_failures: 2000,
        updated_at: DateTime.utc_now()
      })

      ack_start(box, assert_command("vm.start"), "error", "boom")
      await_state(id, "failed")

      cs = Repo.get_by!(Crew.Scheduler.ClassState, repo_id: repo.id)
      assert DateTime.diff(cs.backoff_until, DateTime.utc_now()) in 290..300
    end

    test "simultaneous failures are all counted, and the fifth backs the class off", %{
      box: box,
      repo: repo
    } do
      ids = for _ <- 1..5, do: place(box, repo)
      cmds = for _ <- ids, do: assert_command("vm.start")
      Enum.each(cmds, &ack_start(box, &1, "error", "boom"))
      for id <- ids, do: await_state(id, "failed")

      assert eventually(fn ->
               (cs = Repo.get_by(Crew.Scheduler.ClassState, repo_id: repo.id)) &&
                 cs.consecutive_failures == 5
             end)

      assert eventually(fn ->
               Repo.get_by(Crew.Scheduler.ClassState, repo_id: repo.id).backoff_until
             end)
    end
  end

  describe "a failed VM the agent never started" do
    @tag timers: %{ack: 30, first_check: 20}
    test "is destroyed once the box's inventory doesn't list it", %{box: box, repo: repo} do
      id = place(box, repo)
      assert_command("vm.start")
      await_state(id, "failed")
      assert_command("box.inventory")

      agent_event(box, "box.inventory", %{"vms" => [], "images" => []})
      assert await_state(id, "destroyed").destroyed_at
      eventually(fn -> Server.whereis(id) == nil end)
    end
  end

  describe "reaping (§8.5)" do
    test "an idle VM's runner is deleted, then it's stopped gracefully and finishes as reaped", %{
      box: box,
      repo: repo
    } do
      id = place(box, repo)
      to_idle(box, id)

      VMs.reap(id, :excess)
      assert_receive {:runner_deleted, _}
      vm = await_state(id, "finished")
      assert vm.fail_reason == "reaped"
      stop = assert_command("vm.stop")
      refute stop.payload.force
      assert stop.payload.reason == "reaped"

      agent_event(box, "vm.exited", %{"vm_id" => id, "reason" => "poweroff", "cleanup" => "ok"})
      await_state(id, "destroyed")
    end

    @tag timers: %{delete_retry: 300}
    test "repeated reaps share a delete and a busy runner cancels the retry", %{
      box: box,
      repo: repo
    } do
      GitHubStub.stub(github_routes(repo, delete_status: fn -> 500 end))
      id = place(box, repo)
      to_idle(box, id)
      for _ <- 1..5, do: VMs.reap(id, :excess)
      assert_receive {:runner_deleted, _}, 1_000

      agent_event(box, "vm.state", %{
        "vm_id" => id,
        "state" => "job_started",
        "at" => System.system_time(:millisecond)
      })

      await_state(id, "busy")
      refute_receive {:runner_deleted, _}, 600
    end

    test "a spare VM is reaped like any other", %{box: box, repo: repo} do
      id = place(box, repo, label_key: ["crew-m-spare"], spare: true)
      to_idle(box, id)

      VMs.reap(id, :excess)
      assert_receive {:runner_deleted, _}
      vm = await_state(id, "finished")
      assert vm.fail_reason == "reaped" and vm.spare
    end

    test "two idle_max reaps in a row stall the class", %{box: box, repo: repo} do
      Crew.Activity.subscribe()

      for _ <- 1..2 do
        id = place(box, repo)
        to_idle(box, id)
        VMs.reap(id, :idle_max)
        await_state(id, "finished")
      end

      cs =
        Repo.get_by!(Crew.Scheduler.ClassState,
          repo_id: repo.id,
          class_hash: VM.class_hash(["crew-m"])
        )

      assert cs.stalled_until
      assert DateTime.diff(cs.stalled_until, DateTime.utc_now()) in 590..600
      assert_receive {:activity, %{kind: "class_stalled"}}
    end
  end

  describe "the box's link" do
    test "a disconnect deletes a requested VM's runner first, then fails it as lost", %{
      box: box,
      repo: repo
    } do
      id = place(box, repo)
      assert_command("vm.start")
      eventually(fn -> VMs.get!(id).start_op_id end)

      VMs.agent_left(box.id)

      assert_receive {:runner_deleted, _}, 1_000
      assert await_state(id, "failed").fail_reason == "lost"
    end

    test "a queued boot event cannot discard a successful in-flight runner deletion", %{
      box: box,
      repo: repo
    } do
      test_pid = self()

      GitHubStub.stub(
        github_routes(repo,
          delete_status: fn ->
            send(test_pid, {:deleting, self()})

            receive do
              :finish_delete -> 204
            after
              2_000 -> 500
            end
          end
        )
      )

      id = place(box, repo)
      ack_start(box, assert_command("vm.start"))
      await_state(id, "starting")
      VMs.agent_left(box.id)
      assert_receive {:deleting, worker}, 1_000
      agent_event(box, "vm.state", %{"vm_id" => id, "state" => "booted", "at" => 1})
      await_state(id, "booted")
      send(worker, :finish_delete)
      assert await_state(id, "failed").fail_reason == "lost"
    end

    test "a disconnect with the runner on a job: the runner is deleted first, a 422 makes the VM busy",
         %{box: box, repo: repo} do
      GitHubStub.stub(github_routes(repo, delete_status: 422))
      id = place(box, repo)
      assert_command("vm.start")
      eventually(fn -> VMs.get!(id).start_op_id end)

      VMs.agent_left(box.id)

      assert_receive {:runner_deleted, _}, 1_000
      await_state(id, "busy")

      # The box rejoins and lists the VM alive: a busy VM is left alone.
      agent_event(box, "box.inventory", %{
        "vms" => [%{"vm_id" => id, "alive" => true}],
        "images" => []
      })

      :sys.get_state(Crew.VMs.Server.whereis(id))
      assert VMs.get!(id).state == "busy"
      refute_received {:dispatch, %CrewProtocol.Command{type: "vm.stop"}}
    end

    @tag timers: %{ack: 50, delete_retry: 200}
    test "a requested VM's ack timeout waits for the disconnect's delete: still lost, one chain",
         %{box: box, repo: repo} do
      calls = :counters.new(1, [])
      test = self()

      routes =
        github_routes(repo,
          delete_status: fn ->
            :counters.add(calls, 1, 1)
            if :counters.get(calls, 1) == 1, do: 500, else: 204
          end
        )

      jit = {"POST", "/repos/#{repo.full_name}/actions/runners/generate-jitconfig"}

      GitHubStub.stub(
        Map.put(routes, jit, fn conn ->
          send(test, {:jit_held, self()})
          receive do: (:release -> routes[jit].(conn))
        end)
      )

      id = place(box, repo)
      assert_receive {:jit_held, request}, 1_000
      server = Server.whereis(id)

      # The disconnect queues right behind the JIT config, so the ack
      # timer vm.start arms can't run out before the delete starts.
      :sys.suspend(server)
      send(request, :release)
      eventually(fn -> Process.info(server, :message_queue_len) == {:message_queue_len, 1} end)
      VMs.agent_left(box.id)
      eventually(fn -> Process.info(server, :message_queue_len) == {:message_queue_len, 2} end)
      :sys.resume(server)
      assert_command("vm.start")

      # The delete disarms the ack timer vm.start armed; one that fired
      # anyway, during the failed delete's retry wait, would be ignored.
      refute Map.has_key?(:sys.get_state(server).timers, :ack)
      assert_receive {:runner_deleted, _}, 1_000
      assert_receive {:runner_deleted, _}, 1_000
      assert await_state(id, "failed").fail_reason == "lost"
      refute_receive {:runner_deleted, _}, 300
      assert :counters.get(calls, 1) == 2
      refute Repo.get_by(Crew.Scheduler.ClassState, repo_id: repo.id, consecutive_failures: 1)
    end

    @tag timers: %{jit_retry: 60_000}
    test "a disconnect before the JIT config comes back fails the VM as lost at once", %{
      box: box,
      repo: repo
    } do
      GitHubStub.stub(
        Map.put(
          github_routes(repo),
          {"POST", "/repos/#{repo.full_name}/actions/runners/generate-jitconfig"},
          {500, %{}}
        )
      )

      id = place(box, repo)

      eventually(fn ->
        Repo.exists?(from e in Crew.VMs.VMEvent, where: e.vm_id == ^id and e.kind == "jit_error")
      end)

      VMs.agent_left(box.id)

      assert await_state(id, "failed").fail_reason == "lost"
      refute_received {:runner_deleted, _}
    end

    test "a JIT config that lands behind a disconnect finds the VM failed: no vm.start", %{
      box: box,
      repo: repo
    } do
      routes = github_routes(repo)
      jit = {"POST", "/repos/#{repo.full_name}/actions/runners/generate-jitconfig"}
      test = self()

      GitHubStub.stub(
        Map.put(routes, jit, fn conn ->
          send(test, {:jit_held, self()})
          receive do: (:release -> routes[jit].(conn))
        end)
      )

      id = place(box, repo)
      assert_receive {:jit_held, request}
      server = Server.whereis(id)

      # The disconnect is handled first, with the JIT config already
      # behind it in the mailbox.
      :sys.suspend(server)
      VMs.agent_left(box.id)
      send(request, :release)
      eventually(fn -> Process.info(server, :message_queue_len) == {:message_queue_len, 2} end)
      :sys.resume(server)

      vm = await_state(id, "failed")
      assert vm.fail_reason == "lost"
      refute vm.runner_id
      refute_received {:dispatch, %CrewProtocol.Command{type: "vm.start"}}
      assert_enqueued(worker: Crew.VMs.DeleteRunner, args: %{repo_id: repo.id})
    end

    test "a revoked box's VMs are destroyed", %{box: box, repo: repo} do
      id = place(box, repo)
      to_idle(box, id)
      VMs.box_revoked(box.id)
      vm = await_state(id, "destroyed")

      eventually(fn ->
        all_enqueued(worker: Crew.VMs.DeleteRunner)
        |> Enum.any?(&(&1.args["runner_id"] == vm.runner_id))
      end)
    end

    test "an exit arriving before the VM servers boot is applied", %{box: box} do
      vm = vm_fixture(box, state: "busy", alive: true, busy_at: DateTime.utc_now())
      refute Server.whereis(vm.id)

      assert :ok =
               agent_event(box, "vm.exited", %{
                 "vm_id" => vm.id,
                 "reason" => "poweroff",
                 "cleanup" => "ok"
               })

      await_state(vm.id, "destroyed")
    end

    test "an exit recorded in inventory recovers a lost exit event", %{box: box, repo: repo} do
      id = place(box, repo)
      to_idle(box, id)

      entry = %{
        "vm_id" => id,
        "alive" => false,
        "exited" => %{"reason" => "poweroff", "at" => 1, "cleanup" => "error"}
      }

      agent_event(box, "box.inventory", %{"vms" => [entry], "images" => []})
      assert await_state(id, "failed").fail_reason == "crashed"

      agent_event(box, "box.inventory", %{
        "vms" => [put_in(entry, ["exited", "cleanup"], "ok")],
        "images" => []
      })

      assert await_state(id, "destroyed").destroyed_at
    end

    test "the join inventory: missing VMs are lost, unknown live ones are stopped", %{
      box: box,
      repo: repo
    } do
      id = place(box, repo)
      to_idle(box, id)
      stranger = CrewProtocol.uuid7()

      agent_event(box, "box.inventory", %{
        "vms" => [%{"vm_id" => stranger, "alive" => true}],
        "images" => []
      })

      # Lost, and not on the box: nothing holds its allocation.
      vm = await_state(id, "destroyed")
      assert vm.fail_reason == "lost"
      assert vm.failed_at
      stop = assert_command("vm.stop")
      assert stop.payload.vm_id == stranger
      assert stop.payload.force
    end
  end

  describe "a control plane restart" do
    test "a requested VM gets its runner deleted first, then fails as cp_restart", %{
      box: box,
      repo: repo
    } do
      id = place(box, repo)
      assert_command("vm.start")
      eventually(fn -> VMs.get!(id).start_op_id end)
      restart(id)

      assert_receive {:runner_deleted, _}, 1_000
      assert await_state(id, "failed").fail_reason == "cp_restart"
      assert assert_command("vm.stop").payload.force
      refute_enqueued(worker: Crew.VMs.DeleteRunner)
    end

    test "a requested VM whose runner took a job is busy, not stopped", %{box: box, repo: repo} do
      GitHubStub.stub(github_routes(repo, delete_status: 422))
      id = place(box, repo)
      assert_command("vm.start")
      eventually(fn -> VMs.get!(id).start_op_id end)
      restart(id)

      assert_receive {:runner_deleted, _}, 1_000
      await_state(id, "busy")
      refute_received {:dispatch, %CrewProtocol.Command{type: "vm.stop"}}
    end

    @tag timers: %{delete_retry: 10}
    test "a VM waiting on its runner's delete asks again, within the give-up it had", %{
      box: box,
      repo: repo
    } do
      Application.put_env(:crew, :idle_max_s, 0)
      on_exit(fn -> Application.delete_env(:crew, :idle_max_s) end)
      GitHubStub.stub(github_routes(repo, delete_status: 422))
      id = place(box, repo)
      to_idle(box, id)
      agent_event(box, "vm.state", %{"vm_id" => id, "state" => "job_started", "at" => 3})
      await_state(id, "busy")
      agent_event(box, "vm.exited", %{"vm_id" => id, "reason" => "poweroff", "cleanup" => "ok"})
      assert_receive {:runner_deleted, _}

      # Past CREW_IDLE_MAX + 300 s since it finished: the restarted server
      # gives up rather than holding the share another window.
      Repo.update_all(from(v in Crew.VMs.VM, where: v.id == ^id),
        set: [finished_at: DateTime.add(DateTime.utc_now(), -400)]
      )

      restart(id)
      assert_receive {:runner_deleted, _}, 1_000
      await_state(id, "destroyed")
    end

    @tag timers: %{delete_retry: 10}
    test "a delete that crashes is retried, not left hanging", %{box: box, repo: repo} do
      calls = :counters.new(1, [])

      status = fn ->
        :counters.add(calls, 1, 1)
        if :counters.get(calls, 1) == 1, do: raise("connection reset"), else: 204
      end

      GitHubStub.stub(github_routes(repo, delete_status: status))
      id = place(box, repo)
      assert_command("vm.start")
      eventually(fn -> VMs.get!(id).start_op_id end)
      restart(id)

      assert await_state(id, "failed").fail_reason == "cp_restart"
      assert :counters.get(calls, 1) == 2
    end

    test "a requested VM with no runner yet fails as cp_restart at once", %{box: box, repo: repo} do
      GitHubStub.stub(
        Map.put(
          github_routes(repo),
          {"POST", "/repos/#{repo.full_name}/actions/runners/generate-jitconfig"},
          {500, %{}}
        )
      )

      id = place(box, repo)

      eventually(fn ->
        Repo.exists?(from e in Crew.VMs.VMEvent, where: e.vm_id == ^id and e.kind == "jit_error")
      end)

      restart(id)

      assert await_state(id, "failed").fail_reason == "cp_restart"
      refute_received {:runner_deleted, _}
    end

    test "an idle VM is adopted as it was", %{box: box, repo: repo} do
      id = place(box, repo)
      to_idle(box, id)
      pid = Server.whereis(id)
      DynamicSupervisor.terminate_child(Crew.VMs.Supervisor, pid)
      VMs.boot_servers()
      new = eventually(fn -> Server.whereis(id) end)
      assert new != pid
      assert VMs.get!(id).state == "idle"
    end
  end

  # The control plane goes down and comes back: the VM's server stops,
  # and boot starts one for every VM that isn't destroyed.
  defp restart(id) do
    pid = Server.whereis(id)
    ref = Process.monitor(pid)
    DynamicSupervisor.terminate_child(Crew.VMs.Supervisor, pid)
    assert_receive {:DOWN, ^ref, _, _, _}
    VMs.boot_servers()
  end
end
