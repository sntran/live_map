defmodule LiveMap.HTTP.Erlang do
  @moduledoc false
  # The client of Erlang/OTP, `:httpc`, for LiveMap.HTTP.

  @behaviour LiveMap.HTTP

  # A profile of its own: its options do not change the requests of the
  # application.
  @profile :live_map
  @manager :"httpc_#{@profile}"
  @profile_options [
    # The open connections to a server, for all the maps.
    max_sessions: 50,
    # A request never waits in the queue of a busy connection.
    max_keep_alive_length: 0,
    keep_alive_timeout: 30_000
  ]

  @connect_timeout 15_000
  # The time between two parts of a response.
  @idle_timeout 15_000
  # The end of a request, also when the process that needs it is gone.
  @request_timeout 120_000
  @max_redirects 10

  @impl true
  def get(url, headers, options) do
    start_profile()
    follow(url, headers, Keyword.get(options, :max_bytes, :infinity), @max_redirects)
  end

  # The first request starts the profile. A request of another process at the
  # same moment can have the default options: only its connection is different.
  defp start_profile do
    unless Process.whereis(@manager) do
      {:ok, _apps} = Application.ensure_all_started([:inets, :ssl])

      with {:ok, _pid} <- :inets.start(:httpc, profile: @profile),
           do: :ok = :httpc.set_options(@profile_options, @profile)
    end
  end

  defp follow(url, headers, max_bytes, redirects) do
    with {:ok, response} <- request(url, headers, max_bytes) do
      case redirect(response, url) do
        nil -> {:ok, response}
        _url when redirects == 0 -> {:error, :too_many_redirects}
        next -> follow(next, headers_for(headers, url, next), max_bytes, redirects - 1)
      end
    end
  end

  defp redirect(%{status: status, headers: headers}, url)
       when status in [301, 302, 303, 307, 308] do
    with {_name, location} <- List.keyfind(headers, "location", 0),
         next = url |> URI.merge(location) |> URI.to_string(),
         true <- String.starts_with?(next, ["http://", "https://"]) do
      next
    else
      _no_redirect -> nil
    end
  end

  defp redirect(_response, _url), do: nil

  # The credentials are only for the server of the source.
  defp headers_for(headers, url, next) do
    if origin(url) == origin(next) do
      headers
    else
      Enum.reject(headers, fn {name, _value} ->
        String.downcase(name) in ["authorization", "cookie"]
      end)
    end
  end

  defp origin(url), do: url |> URI.parse() |> Map.take([:scheme, :host, :port])

  # A server can close a connection at the moment when a request takes it: the
  # client did not see the end yet. Then one more time, on a new connection.
  defp request(url, headers, max_bytes) do
    with {:error, :socket_closed_remotely} <- request_once(url, headers, max_bytes),
         do: request_once(url, headers, max_bytes)
  end

  # The messages come to an alias, so none comes after the end of the function.
  defp request_once(url, headers, max_bytes) do
    alias = Process.alias()

    request = {
      url |> encode() |> String.to_charlist(),
      for({name, value} <- headers, do: {bytes(name), bytes(value)})
    }

    options = [
      sync: false,
      stream: {:self, :once},
      receiver: fn message -> send(alias, {alias, message}) end
    ]

    try do
      with {:ok, http_options} <- http_options(url),
           {:ok, id} <- :httpc.request(:get, request, http_options, options, @profile) do
        await(alias, id, max_bytes)
      end
      |> response()
    after
      Process.unalias(alias)
      flush(alias)
    end
  end

  defp await(alias, id, max_bytes) do
    receive do
      # Only a response with the status 200 or 206 comes in parts, and
      # `:httpc` does not tell which one: only 206 has the range.
      {^alias, {^id, :stream_start, headers, handler}} ->
        headers = headers(headers)
        status = if List.keymember?(headers, "content-range", 0), do: 206, else: 200

        with {:ok, body} <- body(alias, id, handler, max_bytes, [], 0),
             do: {:ok, %{status: status, headers: headers, body: body}}

      {^alias, {^id, {:error, reason}}} ->
        {:error, reason}

      {^alias, {^id, {{_version, status, _reason}, headers, body}}} ->
        {:ok, %{status: status, headers: headers(headers), body: body}}
    after
      @connect_timeout + @idle_timeout -> cancel(id, {:error, :timeout})
    end
  end

  defp body(_alias, id, _handler, max_bytes, parts, size) when size > max_bytes,
    do: cancel(id, {:ok, join(parts)})

  defp body(alias, id, handler, max_bytes, parts, size) do
    :ok = :httpc.stream_next(handler)

    receive do
      {^alias, {^id, :stream, part}} ->
        body(alias, id, handler, max_bytes, [part | parts], size + byte_size(part))

      {^alias, {^id, :stream_end, _headers}} ->
        {:ok, join(parts)}

      {^alias, {^id, {:error, reason}}} ->
        {:error, reason}
    after
      @idle_timeout -> cancel(id, {:error, :timeout})
    end
  end

  defp join(parts), do: parts |> Enum.reverse() |> IO.iodata_to_binary()

  defp cancel(id, result) do
    :ok = :httpc.cancel_request(id, @profile)
    result
  end

  defp flush(alias) do
    receive do
      {^alias, _message} -> flush(alias)
    after
      0 -> :ok
    end
  end

  defp response({:ok, response}), do: {:ok, response}
  defp response({:error, reason}), do: {:error, reason(reason)}

  # The reason of a connection that failed is in a list of its details.
  defp reason({:failed_connect, details}) do
    Enum.find_value(details, :failed_connect, fn
      {_family, _options, reason} -> reason(reason)
      _address -> nil
    end)
  end

  defp reason({:tls_alert, {alert, _text}}), do: {:tls_alert, alert}
  # The connection ends in the middle of the body.
  defp reason({:shutdown, reason}) when is_atom(reason), do: reason
  defp reason(reason), do: reason

  defp http_options(url) do
    options = [
      timeout: @request_timeout,
      connect_timeout: @connect_timeout,
      autoredirect: false
    ]

    options = if autoretry?(), do: [{:autoretry, 0} | options], else: options

    if String.starts_with?(String.downcase(url), "https:"),
      do: with({:ok, ssl} <- ssl_options(), do: {:ok, [{:ssl, ssl} | options]}),
      else: {:ok, options}
  end

  # After a 503 with `Retry-After`, `:httpc` waits and asks again. From inets
  # 9.6, an option stops that. Before it, `:httpc` writes a message to the log
  # for an option that it does not know.
  defp autoretry? do
    case Application.spec(:inets, :vsn) do
      nil -> false
      version -> version |> to_string() |> String.split(".") |> newer?()
    end
  end

  defp newer?([major, minor | _rest]),
    do: {String.to_integer(major), String.to_integer(minor)} >= {9, 6}

  defp newer?(_version), do: false

  defp ssl_options do
    {:ok,
     [
       verify: :verify_peer,
       cacerts: :public_key.cacerts_get(),
       customize_hostname_check: [
         match_fun: :public_key.pkix_verify_hostname_match_fun(:https)
       ]
     ]}
  rescue
    # An operating system with no certificates.
    error in ErlangError -> {:error, error.original}
  end

  # `:httpc` refuses a URL with a character that a URL cannot have. The percent
  # signs stay: they are in the URL of the source for a reason.
  defp encode(url) do
    uri = URI.parse(url)

    URI.to_string(%{
      uri
      | path: uri.path && URI.encode(uri.path, &url_character?/1),
        query: uri.query && URI.encode(uri.query, &url_character?/1),
        fragment: nil
    })
  end

  defp url_character?(character),
    do: character == ?% or (character not in ~c"[]#" and URI.char_unescaped?(character))

  defp headers(headers) do
    for {name, value} <- headers,
        do: {name |> IO.iodata_to_binary() |> String.downcase(), IO.iodata_to_binary(value)}
  end

  defp bytes(text), do: :binary.bin_to_list(text)
end
