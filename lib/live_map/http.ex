defmodule LiveMap.HTTP do
  @moduledoc """
  The HTTP client of LiveMap. It gets the vector tiles, and the parts of the
  PMTiles archives.

  By default, LiveMap uses `:httpc`, the client of Erlang/OTP, so it needs no
  other package. It checks the certificate of an `https` server with the
  certificates of the operating system.

  To use another client, for example with a proxy, or in a virtual machine with
  no sockets, give a module with this behaviour:

      config :live_map, :http_client, MyApp.TileClient

  This client uses Req:

      defmodule MyApp.TileClient do
        @behaviour LiveMap.HTTP

        @impl true
        def get(url, headers, _options) do
          with {:ok, response} <- Req.get(url, headers: headers, raw: true, retry: false) do
            headers = for {name, values} <- response.headers, value <- values, do: {name, value}
            {:ok, %{status: response.status, headers: headers, body: response.body}}
          end
        end
      end
  """

  @type headers :: [{String.t(), String.t()}]
  @type response :: %{status: pos_integer(), headers: headers(), body: binary()}

  @doc """
  The response of a `GET` request, with each status, after the redirects.

  The names of the headers of the response are in lower case. The body is as the
  server sends it, with no decompression.

  Options:

    * `:max_bytes` - LiveMap does not read more bytes of the body. The client
      can stop there: a server with no ranges can send a very large file.
  """
  @callback get(url :: String.t(), headers(), options :: [max_bytes: pos_integer()]) ::
              {:ok, response()} | {:error, term()}

  @doc false
  @spec get(String.t(), headers(), keyword()) :: {:ok, response()} | {:error, term()}
  def get(url, headers, options \\ []) do
    client = Application.get_env(:live_map, :http_client, LiveMap.HTTP.Erlang)
    client.get(url, headers, options)
  end
end
