defmodule CrewGuest.FakeAPITest do
  use ExUnit.Case, async: true

  alias CrewGuest.FakeAPI

  # Rate-limit tests compare `at` against when the client started a request,
  # so a slow body mustn't push the stamp later.
  #
  # The body goes out only once the server has reported the stamp, so the test
  # doesn't depend on when the handler gets scheduled.
  test "a request is stamped when it arrives, not when its body is read" do
    api = start_supervised!({FakeAPI, on_arrival: self()})
    body = ~s({"state":"job_started","at":1})
    {:ok, sock} = :gen_tcp.connect(~c"127.0.0.1", FakeAPI.port(api), [:binary, active: false])

    :ok =
      :gen_tcp.send(sock, [
        "POST /v1/state HTTP/1.1\r\n",
        "host: 127.0.0.1\r\n",
        "authorization: Bearer t0ken\r\n",
        "content-type: application/json\r\n",
        "content-length: #{byte_size(body)}\r\n\r\n"
      ])

    assert_receive {:fake_api_arrived, "/v1/state", at},
                   5_000,
                   "the request wasn't stamped before its body was sent"

    assert FakeAPI.requests(api) == []

    # The stamp is already taken, so this sleep can't make the test flaky. It
    # keeps a stamp taken after the body is read from landing in the same ms.
    Process.sleep(50)
    body_sent = System.monotonic_time(:millisecond)
    :ok = :gen_tcp.send(sock, body)
    assert {:ok, "HTTP/1.1 204" <> _} = :gen_tcp.recv(sock, 0, 5_000)

    assert [req] = FakeAPI.requests(api)
    assert req.bytes == byte_size(body)
    assert req.at == at
    assert req.at < body_sent
  end
end
