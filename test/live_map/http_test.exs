defmodule LiveMap.HTTPTest do
  # The HTTP client of the vector tiles and of the PMTiles archives: the
  # redirects, the connections, the errors, and the exchange of the client.
  use ExUnit.Case, async: false

  alias LiveMap.HTTP

  # A server that gives each request to the function of the test.
  defmodule Server do
    @moduledoc false
    def init(handler), do: handler
    def call(conn, handler), do: handler.(conn)

    def start(handler, opts \\ []) do
      ref = String.to_atom("live_map_http_server_#{System.unique_integer([:positive])}")
      {scheme, opts} = Keyword.pop(opts, :scheme, :http)
      {:ok, _pid} = apply(Plug.Cowboy, scheme, [__MODULE__, handler, [port: 0, ref: ref] ++ opts])
      ExUnit.Callbacks.on_exit(fn -> Plug.Cowboy.shutdown(ref) end)
      "#{scheme}://127.0.0.1:#{:ranch.get_port(ref)}"
    end
  end

  import Plug.Conn

  defp header(conn, name), do: conn |> get_req_header(name) |> List.first()

  describe "a response" do
    test "has the status, the headers in lower case, and the body" do
      url =
        Server.start(fn conn ->
          case conn.path_info do
            ["empty"] -> send_resp(conn, 200, "")
            ["none"] -> send_resp(conn, 204, "")
            ["missing"] -> send_resp(conn, 404, "no tile")
            _tile -> conn |> put_resp_header("etag", ~s("a")) |> send_resp(200, <<0, 255, 128>>)
          end
        end)

      assert {:ok, %{status: 200, headers: headers, body: <<0, 255, 128>>}} = HTTP.get(url, [])
      assert {"etag", ~s("a")} in headers
      assert {:ok, %{status: 200, body: ""}} = HTTP.get(url <> "/empty", [])
      assert {:ok, %{status: 204, body: ""}} = HTTP.get(url <> "/none", [])
      assert {:ok, %{status: 404, body: "no tile"}} = HTTP.get(url <> "/missing", [])
      refute_received _message
    end

    test "can come in parts" do
      url =
        Server.start(fn conn ->
          conn = send_chunked(conn, 200)

          Enum.reduce(1..5, conn, fn number, conn ->
            {:ok, conn} = chunk(conn, "part #{number} ")
            Process.sleep(5)
            conn
          end)
        end)

      assert {:ok, %{body: "part 1 part 2 part 3 part 4 part 5 "}} = HTTP.get(url, [])
    end

    test "stops after the bytes that the caller needs" do
      {:ok, count} = Agent.start_link(fn -> 0 end)

      url =
        Server.start(fn conn ->
          Enum.reduce(1..1_000, send_chunked(conn, 200), fn _number, conn ->
            Process.sleep(1)
            {:ok, conn} = chunk(conn, String.duplicate("a", 1_000))
            Agent.update(count, &(&1 + 1))
            conn
          end)
        end)

      assert {:ok, %{body: body}} = HTTP.get(url, [], max_bytes: 10_000)
      assert byte_size(body) in 10_001..200_000
      refute_received _message

      # The client closed the connection, so the server sends no more.
      Process.sleep(100)
      sent = Agent.get(count, & &1)
      assert sent < 500
      Process.sleep(50)
      assert Agent.get(count, & &1) == sent
    end

    # With an older `inets`, `:httpc` always waits.
    Application.load(:inets)
    [major, minor | _rest] = Application.spec(:inets, :vsn) |> to_string() |> String.split(".")
    @waits {String.to_integer(major), String.to_integer(minor)} < {9, 6}

    @tag skip: @waits
    test "a 503 with Retry-After comes at once" do
      {:ok, count} = Agent.start_link(fn -> 0 end)

      url =
        Server.start(fn conn ->
          Agent.update(count, &(&1 + 1))
          conn |> put_resp_header("retry-after", "2") |> send_resp(503, "busy")
        end)

      {time, result} = :timer.tc(fn -> HTTP.get(url, []) end)
      assert {:ok, %{status: 503, body: "busy"}} = result
      assert time < 1_500_000
      assert Agent.get(count, & &1) == 1
    end
  end

  describe "a request" do
    test "has the path, the query and the headers as they are" do
      url =
        Server.start(fn conn ->
          send_resp(
            conn,
            200,
            "#{conn.request_path}?#{conn.query_string} #{header(conn, "x-key")}"
          )
        end)

      for {sent, received} <- [
            {"/a%2Fb%25c?sig=%3D%2F&key=a%2Bb", "/a%2Fb%25c?sig=%3D%2F&key=a%2Bb"},
            {"/a//b?bbox=[1,2]&t={z}", "/a//b?bbox=%5B1,2%5D&t=%7Bz%7D"},
            {"/Hà Giang/1?q=a b", "/H%C3%A0%20Giang/1?q=a%20b"},
            {"/tile?x=1#part", "/tile?x=1"}
          ] do
        expected = received <> " s=é"
        assert {:ok, %{body: ^expected}} = HTTP.get(url <> sent, [{"X-Key", "s=é"}])
      end
    end

    test "uses an open connection again, and never waits for a busy one" do
      url =
        Server.start(fn conn ->
          if conn.path_info == ["slow"], do: Process.sleep(300)
          send_resp(conn, 200, "#{get_peer_data(conn).port}")
        end)

      body = fn path -> elem(HTTP.get(url <> path, []), 1).body end
      port = body.("/")
      assert for(_ <- 1..5, do: body.("/")) |> Enum.uniq() == [port]

      slow = for _ <- 1..4, do: Task.async(fn -> body.("/slow") end)
      Process.sleep(50)
      {time, fast} = :timer.tc(fn -> body.("/") end)
      assert time < 150_000
      slow_ports = Task.await_many(slow)
      assert length(Enum.uniq([fast | slow_ports])) == 5
    end

    test "goes to a new connection when the server closes the old one" do
      # Each connection answers one request, says that it stays open, and then
      # closes when the next request comes.
      {:ok, listen} =
        :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true, ip: {127, 0, 0, 1}])

      {:ok, port} = :inet.port(listen)
      parent = self()

      server =
        spawn_link(fn ->
          for _ <- Stream.cycle([1]) do
            {:ok, socket} = :gen_tcp.accept(listen)
            {:ok, _request} = :gen_tcp.recv(socket, 0)
            send(parent, :request)
            :ok = :gen_tcp.send(socket, "HTTP/1.1 200 OK\r\ncontent-length: 2\r\n\r\nok")

            with {:ok, _request} <- :gen_tcp.recv(socket, 0), do: send(parent, :closed)
            :gen_tcp.close(socket)
          end
        end)

      for _ <- 1..3,
          do: assert({:ok, %{body: "ok"}} = HTTP.get("http://127.0.0.1:#{port}/", []))

      assert_received :closed
      Process.unlink(server)
      Process.exit(server, :kill)
    end
  end

  describe "a redirect" do
    test "gives the response of the new URL" do
      url =
        Server.start(fn conn ->
          case conn.path_info do
            ["old", status] ->
              conn
              |> put_resp_header("location", "../new?a=1")
              |> send_resp(String.to_integer(status), "")

            ["new"] ->
              send_resp(
                conn,
                200,
                "#{conn.query_string} #{header(conn, "range")} #{header(conn, "authorization")}"
              )

            ["loop"] ->
              conn |> put_resp_header("location", "/loop") |> send_resp(302, "")

            ["file"] ->
              conn |> put_resp_header("location", "file:///etc/hosts") |> send_resp(302, "")

            ["nowhere"] ->
              send_resp(conn, 302, "")
          end
        end)

      headers = [{"range", "bytes=0-1"}, {"authorization", "Bearer key"}]

      for status <- [301, 302, 303, 307, 308] do
        assert {:ok, %{status: 200, body: "a=1 bytes=0-1 Bearer key"}} =
                 HTTP.get("#{url}/old/#{status}", headers)
      end

      assert HTTP.get(url <> "/loop", []) == {:error, :too_many_redirects}
      assert {:ok, %{status: 302}} = HTTP.get(url <> "/file", [])
      assert {:ok, %{status: 302}} = HTTP.get(url <> "/nowhere", [])
    end

    test "to a different server does not have the credentials" do
      other = Server.start(fn conn -> send_resp(conn, 200, inspect(conn.req_headers)) end)

      url =
        Server.start(fn conn ->
          conn |> put_resp_header("location", other <> "/") |> send_resp(302, "")
        end)

      headers = [{"Authorization", "Bearer key"}, {"cookie", "a=b"}, {"user-agent", "Phuot"}]
      assert {:ok, %{body: body}} = HTTP.get(url, headers)
      assert body =~ "Phuot"
      refute body =~ "Bearer"
      refute body =~ "a=b"
    end
  end

  describe "an error" do
    test "has a short reason" do
      assert HTTP.get("http://127.0.0.1:1/", []) == {:error, :econnrefused}
      assert HTTP.get("http://live-map.invalid/", []) == {:error, :nxdomain}
      assert {:error, _reason} = HTTP.get("ftp://127.0.0.1/", [])
      assert {:error, _reason} = HTTP.get("http://127.0.0.1:1/", [{"x", "a\r\nb: c"}])
      refute_received _message
    end

    test "comes for a server that sends no HTTP, and for a body that is too short" do
      for {response, error} <- [
            {"no http\r\n\r\n", :any},
            {"HTTP/1.1 200 OK\r\ncontent-length: 10\r\n\r\nab", :server_closed}
          ] do
        {:ok, listen} =
          :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true, ip: {127, 0, 0, 1}])

        {:ok, port} = :inet.port(listen)

        spawn_link(fn ->
          for _ <- 1..2 do
            {:ok, socket} = :gen_tcp.accept(listen)
            {:ok, _request} = :gen_tcp.recv(socket, 0)
            :ok = :gen_tcp.send(socket, response)
            :gen_tcp.close(socket)
          end
        end)

        assert {:error, reason} = HTTP.get("http://127.0.0.1:#{port}/", [])
        assert error in [:any, reason]
      end
    end

    test "comes for a certificate that is not valid" do
      %{server_config: server} =
        :public_key.pkix_test_data(%{
          server_chain: %{root: [], intermediates: [], peer: []},
          client_chain: %{root: [], intermediates: [], peer: []}
        })

      {type, key} = server[:key]
      options = [scheme: :https, cert: server[:cert], key: {type, key}, cacerts: server[:cacerts]]
      url = Server.start(fn conn -> send_resp(conn, 200, "secret") end, options)

      ExUnit.CaptureLog.capture_log(fn ->
        assert {:error, {:tls_alert, alert}} = HTTP.get(url, [])
        assert alert in [:unknown_ca, :bad_certificate, :handshake_failure]
      end)
    end
  end

  describe "the client of the application" do
    defmodule Client do
      @behaviour HTTP

      @impl true
      def get(url, headers, options) do
        send(self(), {:client, url, headers, options})
        {:ok, %{status: 200, headers: [{"content-encoding", "br"}], body: "data"}}
      end
    end

    setup do
      Application.put_env(:live_map, :http_client, Client)
      on_exit(fn -> Application.delete_env(:live_map, :http_client) end)
    end

    test "gets the tiles and the parts of the archives" do
      source = %{url: "https://tiles.example/{z}/{x}/{y}.mvt"}

      assert LiveMap.Tile.fetch_vector_tile(source, %{x: 0, y: 0, z: 0}) ==
               {:error, {:unsupported_content_encoding, "br"}}

      assert_received {:client, "https://tiles.example/0/0/0.mvt", headers, []}
      assert {"accept-encoding", "gzip"} in headers

      assert LiveMap.PMTiles.tile("https://tiles.example/a.pmtiles", 0, 0, 0) ==
               {:error, :not_pmtiles}

      assert_received {:client, "https://tiles.example/a.pmtiles", headers, [max_bytes: 16_384]}
      assert {"range", "bytes=0-16383"} in headers
    end
  end
end
