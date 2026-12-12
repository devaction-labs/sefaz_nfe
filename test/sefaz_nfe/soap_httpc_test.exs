defmodule SefazNfe.SOAP.HTTPCTest do
  @moduledoc """
  `:httpc` reuses a keep-alive session by host, port and scheme, ignoring the
  per-request client certificate. Every request must therefore ask for
  `Connection: close`, so no TLS session is shared between certificates.
  """

  use ExUnit.Case, async: true

  alias SefazNfe.SOAP.HTTPC

  test "every request asks to close the connection" do
    assert {~c"connection", ~c"close"} in HTTPC.headers()
  end

  test "keeps the headers SEFAZ expects" do
    assert {~c"accept", ~c"application/soap+xml"} in HTTPC.headers()
    assert {~c"user-agent", ~c"sefaz_nfe"} in HTTPC.headers()
  end
end
