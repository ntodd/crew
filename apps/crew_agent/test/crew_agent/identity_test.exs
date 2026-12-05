defmodule CrewAgent.IdentityTest do
  use ExUnit.Case, async: true

  alias CrewAgent.{Config, Identity}

  @moduletag :tmp_dir

  defp identity, do: %Identity{agent_id: "agent-1", private_key: :crypto.strong_rand_bytes(32)}

  defp mode(path), do: Bitwise.band(File.stat!(path).mode, 0o777)

  # On a Mac, crew-vzd (_crewvm, group crewvm) runs crew-vz from
  # agent/current/bin, so the installer makes agent/ 0750. Enrolling
  # mustn't take that away: a 0700 agent/ is "Missing executable" to
  # launchd, and the box never verifies its firewall.
  test "saving keeps the installer's mode on agent/", %{tmp_dir: tmp} do
    agent_dir = Path.join(tmp, "agent")
    File.mkdir_p!(agent_dir)
    File.chmod!(agent_dir, 0o750)

    :ok = Identity.save(agent_dir, identity())

    assert mode(agent_dir) == 0o750
    assert mode(Path.join(agent_dir, "identity.json")) == 0o600
  end

  test "an agent/ it makes is its own alone", %{tmp_dir: tmp} do
    agent_dir = Path.join(tmp, "agent")

    :ok = Identity.save(agent_dir, identity())

    assert mode(agent_dir) == 0o700
    assert {:ok, %Identity{agent_id: "agent-1"}} = Identity.load(agent_dir)
  end

  # Enrolls against a control plane that refuses the token as another box's,
  # and returns what the agent sent with what it made of the refusal.
  defp enroll_refused(driver, tmp) do
    test = self()

    plug = fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      send(test, {:sent, JSON.decode!(body)})

      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.send_resp(409, ~s({"error":"this join token is for another box"}))
    end

    config = %Config{
      url: "wss://crew.example/agent/websocket",
      join_token: "cj_secret",
      box_name: "build03",
      driver: driver,
      data_dir: tmp
    }

    result = Identity.enroll(config, req_options: [plug: plug])
    assert_received {:sent, sent}
    {sent, result}
  end

  # Every Linux box, Flatcar or a native worker, runs as cloud-hypervisor
  # (a Flatcar box's CREW_DRIVER=firecracker loads as it: ConfigTest).
  test "a Linux box names the box it enrolls as, and says why it's refused", %{tmp_dir: tmp} do
    {sent, result} = enroll_refused("cloud-hypervisor", tmp)
    assert sent["box_name"] == "build03"
    assert result == {:error, "enrollment refused (HTTP 409): this join token is for another box"}
    refute File.exists?(Path.join(tmp, "agent/identity.json"))
  end

  test "a Mac, or the null driver, enrolls without a name", %{tmp_dir: tmp} do
    for driver <- ~w(vz null) do
      {sent, _} = enroll_refused(driver, tmp)
      refute Map.has_key?(sent, "box_name")
    end
  end
end
