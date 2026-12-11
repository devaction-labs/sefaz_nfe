defmodule SefazNfe.RTCEventsTest do
  @moduledoc """
  The RTC events of NT 2026.011: the registry read from the bundled XSDs, the
  four events of the first production batch (211122, 211134, 412150, 412154), the
  generic call, routing (Ambiente Nacional or SVRS) and validation of the built
  `detEvento` against the bundled schemas with `xmllint`. The transport is a stub
  that records what it was sent; no socket.

  `async: false` because `:sefaz_nfe, :soap` is global application environment.
  """

  use ExUnit.Case, async: false

  alias SefazNfe.Endpoints
  alias SefazNfe.Events
  alias SefazNfe.Events.RTC
  alias SefazNfe.Fixtures
  alias SefazNfe.NFeBuilder
  alias SefazNfe.Schema

  @xmllint System.find_executable("xmllint") != nil
  @skip_xmllint if(@xmllint, do: false, else: "xmllint is not available")

  @cnpj "00000000000191"

  defmodule Stub do
    @moduledoc false
    @behaviour SefazNfe.SOAP

    @impl SefazNfe.SOAP
    def call(endpoint, body, _cert, _opts) do
      sent = IO.iodata_to_binary(body)
      send(:sefaz_nfe_rtc_events_test, {:posted, endpoint, sent})

      [_, key] = Regex.run(~r{<chNFe>([0-9A-Z]+)</chNFe>}, sent)
      [_, code] = Regex.run(~r{<tpEvento>(\d+)</tpEvento>}, sent)

      {:ok,
       ~s(<soap:Envelope xmlns:soap="http://www.w3.org/2003/05/soap-envelope"><soap:Body>) <>
         ~s(<retEnvEvento xmlns="http://www.portalfiscal.inf.br/nfe" versao="1.00"><idLote>1</idLote>) <>
         ~s(<tpAmb>2</tpAmb><cStat>128</cStat><xMotivo>Lote de Evento Processado</xMotivo>) <>
         ~s(<retEvento versao="1.00"><infEvento><tpAmb>2</tpAmb><cOrgao>91</cOrgao><cStat>135</cStat>) <>
         ~s(<xMotivo>Evento registrado</xMotivo><chNFe>#{key}</chNFe><tpEvento>#{code}</tpEvento>) <>
         ~s(<nSeqEvento>1</nSeqEvento><dhRegEvento>2027-01-18T10:10:02-03:00</dhRegEvento>) <>
         ~s(<nProt>891270000000002</nProt></infEvento></retEvento></retEnvEvento>) <>
         ~s(</soap:Body></soap:Envelope>)}
    end
  end

  setup do
    previous = Application.get_env(:sefaz_nfe, :soap)
    previous_schemas = Application.get_env(:sefaz_nfe, :schemas)
    Process.register(self(), :sefaz_nfe_rtc_events_test)
    Application.put_env(:sefaz_nfe, :soap, Stub)

    on_exit(fn ->
      Application.put_env(:sefaz_nfe, :soap, previous)

      case previous_schemas do
        nil -> Application.delete_env(:sefaz_nfe, :schemas)
        value -> Application.put_env(:sefaz_nfe, :schemas, value)
      end
    end)

    %{key: NFeBuilder.build(tax_id: @cnpj).access_key}
  end

  defp base(key) do
    %{
      ch_nfe: key,
      tax_id: @cnpj,
      cert: Fixtures.cert(),
      uf: "SP",
      environment: :homologation,
      ver_aplic: "erp 1.0",
      timestamp: "2027-01-18T10:00:00-03:00"
    }
  end

  defp url(authorizer, environment \\ :homologation) do
    {:ok, url} = Endpoints.url(authorizer, environment, :nfe_recepcao_evento, 55)
    url
  end

  defp det_evento(event) do
    assert {:ok, det} = RTC.det_evento(event)
    det
  end

  describe "the registry (read from priv/schemas/nfe_events_1.00)" do
    test "has every event whose XSD ships, with the description its schema enumerates" do
      codes = RTC.codes()

      for code <- ~w(110001 112110 112120 112130 112140 112150 211110 211122 211124 211128 211130
                     211134 211140 211150 212110 212120 412120 412130 412150 412154) do
        assert code in codes
      end

      assert {:ok, %{description: desc}} = RTC.fetch("412150")
      assert desc == "Apresentação para Desembaraço Fiscal em área incentivada"

      assert {:ok, %{tp_autor: ["1", "2"], schema: "e211122_v1.00.xsd"}} = RTC.fetch("211122")
      assert {:ok, %{tp_autor: ["2"]}} = RTC.fetch(211_134)
      assert {:ok, %{tp_autor: ["5"]}} = RTC.fetch("412154")
      assert {:ok, %{tp_autor: nil}} = RTC.fetch("110001")
      assert {:error, {:unknown_rtc_event, "999999"}} = RTC.fetch("999999")
    end

    test "every registered schema is bundled" do
      for code <- RTC.codes() do
        assert {:ok, %{schema: schema}} = RTC.fetch(code)
        assert Schema.bundled?(schema), schema
      end
    end

    test "only 211122 is authorized by the Ambiente Nacional; 110001 follows what it cancels" do
      assert RTC.authorizer("211122", []) == :an

      for code <- ~w(211134 412150 412154 112110 211110),
          do: assert(RTC.authorizer(code, []) == :svrs)

      assert RTC.authorizer("110001", [{"tpEventoAut", "211122"}]) == :an
      assert RTC.authorizer("110001", [{"tpEventoAut", "112120"}]) == :svrs
      assert RTC.authorizer("110001", [{"tpEventoAut", %{}, "211122"}]) == :an
      assert RTC.authorizer("110001", [{"tpEventoAut", %{"a" => "b"}, "112120"}]) == :svrs
    end

    test "routing never raises on a malformed tpEventoAut" do
      for bad <- [%{}, {1, 2}, self(), [1], 1.5, nil] do
        assert RTC.authorizer("110001", [{"tpEventoAut", bad}]) == :svrs
        assert RTC.authorizer("110001", [{"tpEventoAut", %{}, bad}]) == :svrs
      end

      assert RTC.authorizer("110001", [:nope, "x", {1}]) == :svrs
    end
  end

  describe "detail_xml/1" do
    test "writes elements, attributes and children in the order given, escaping text" do
      nodes = [
        {"a", "x < y & z"},
        {"b", %{"nItem" => 3, "z" => "1", "k" => "2"}, [{"c", 5}, {"d", Decimal.new("1.50")}]}
      ]

      assert {:ok, xml} = RTC.detail_xml(nodes)

      assert xml ==
               ~s(<a>x &lt; y &amp; z</a><b k="2" nItem="3" z="1"><c>5</c><d>1.50</d></b>)
    end

    test "escapes the quote in attribute values" do
      assert {:ok, ~s(<a k="x &quot;y&quot; &amp; &lt;z&gt;">t"q</a>)} =
               RTC.detail_xml([{"a", %{"k" => ~s(x "y" & <z>)}, ~s(t"q)}])
    end

    test "refuses what could inject markup or is not text" do
      assert {:error, {:invalid_detail, "a><b"}} = RTC.detail_xml([{"a><b", "x"}])
      assert {:error, {:invalid_detail, "x y"}} = RTC.detail_xml([{"a", %{"x y" => "1"}, "v"}])
      assert {:error, {:invalid_detail, 1.5}} = RTC.detail_xml([{"a", 1.5}])
      assert {:error, {:invalid_detail, :nope}} = RTC.detail_xml([:nope])
      assert {:error, {:invalid_detail, %{}}} = RTC.detail_xml(%{})
    end
  end

  describe "the built events against the bundled schemas (xmllint)" do
    @describetag skip: @skip_xmllint

    defp built(code, opts, detail, key) do
      {:ok, spec} = RTC.fetch(code)
      {:ok, detail_xml} = RTC.detail_xml(detail)
      {:ok, tp_autor} = RTC.tp_autor(spec, opts[:tp_autor])

      Events.rtc(%{
        spec: spec,
        tp_autor_text: tp_autor,
        c_orgao_autor: 35,
        ver_aplic: "erp 1.0",
        detail_xml: detail_xml,
        ch_nfe: key,
        tax_id: @cnpj,
        uf_code: if(RTC.authorizer(code, detail) == :an, do: 91, else: 35),
        tp_amb: 2,
        timestamp: "2027-01-18T10:00:00-03:00"
      })
    end

    test "211122 with two items", %{key: key} do
      detail = [
        {"gCreditoCBS", %{"nItem" => 1}, [{"vCredCBS", "10.00"}]},
        {"gCreditoCBS", %{"nItem" => 2}, [{"vCredCBS", "0.35"}]}
      ]

      event = built("211122", [tp_autor: 2], detail, key)
      assert event =~ "<cOrgao>91</cOrgao>"
      assert event =~ ~s(Id="ID211122#{key}01")
      assert :ok = Schema.validate_bundled(det_evento(event), "e211122_v1.00.xsd")
    end

    test "211134 accepting and refusing", %{key: key} do
      for value <- ["1", "0"] do
        event = built("211134", [tp_autor: 2], [{"indAceitacao", value}], key)
        assert :ok = Schema.validate_bundled(det_evento(event), "e211134_v1.00.xsd")
      end
    end

    test "412150 and 412154, with and without xObs", %{key: key} do
      for {code, schema} <- [{"412150", "e412150_v1.00.xsd"}, {"412154", "e412154_v1.00.xsd"}],
          detail <- [[], [{"xObs", "Conferido pelo auditor"}]] do
        event = built(code, [tp_autor: 5], detail, key)
        assert :ok = Schema.validate_bundled(det_evento(event), schema)
      end
    end

    test "110001 cancelling an event, any other event with its own content", %{key: key} do
      detail = [{"tpEventoAut", "412150"}, {"nProtEvento", "891270000000002"}]
      event = built("110001", [], detail, key)
      refute event =~ "<tpAutor>"
      assert :ok = Schema.validate_bundled(det_evento(event), "e110001_v1.00.xsd")

      event = built("112110", [tp_autor: 1], [{"indQuitacao", "1"}], key)
      assert :ok = Schema.validate_bundled(det_evento(event), "e112110_v1.00.xsd")
    end

    test "the schema rejects what the builder was given wrong", %{key: key} do
      assert {:error, {:schema, lines}} =
               Schema.validate_bundled(
                 det_evento(built("211134", [tp_autor: 2], [{"indAceitacao", "7"}], key)),
                 "e211134_v1.00.xsd"
               )

      assert Enum.any?(lines, &(&1 =~ "indAceitacao"))

      # out of the XSD's order
      assert {:error, {:schema, _}} =
               Schema.validate_bundled(
                 det_evento(
                   built(
                     "412150",
                     [tp_autor: 5],
                     [{"xObs", "x"}],
                     key
                   )
                   |> String.replace("<verAplic>erp 1.0</verAplic>", "")
                 ),
                 "e412150_v1.00.xsd"
               )
    end
  end

  describe "the named events through the facade" do
    test "211122 goes to the Ambiente Nacional with cOrgao 91 and the author's UF", %{key: key} do
      opts =
        base(key)
        |> Map.merge(%{
          tp_autor: 2,
          items: [%{n_item: 1, v_cred_cbs: "10.00"}, %{n_item: 2, v_cred_cbs: "0.35"}]
        })

      assert {:ok, result} = SefazNfe.cbs_credit_for_returns(opts)
      assert_receive {:posted, endpoint, sent}

      assert endpoint == url("AN")
      assert endpoint =~ "hom1.nfe.fazenda.gov.br"
      assert sent =~ "<cOrgao>91</cOrgao>"

      assert sent =~
               "<cOrgaoAutor>35</cOrgaoAutor><tpAutor>2</tpAutor><verAplic>erp 1.0</verAplic>"

      assert sent =~ ~s(<gCreditoCBS nItem="1"><vCredCBS>10.00</vCredCBS></gCreditoCBS>)
      assert sent =~ "<tpEvento>211122</tpEvento>"

      assert result.c_stat == 135
      assert result.signed_xml =~ "<Signature"
      assert result.xml =~ "<procEventoNFe"
    end

    test "211134, 412150 and 412154 go to the SVRS", %{key: key} do
      assert {:ok, _} = SefazNfe.debit_note_acceptance(Map.put(base(key), :accepted, true))
      assert_receive {:posted, endpoint, sent}
      assert endpoint == url("SVRS")
      assert endpoint =~ "nfe-homologacao.svrs.rs.gov.br"
      assert sent =~ "<cOrgao>35</cOrgao>"
      assert sent =~ "<tpAutor>2</tpAutor>"
      assert sent =~ "<indAceitacao>1</indAceitacao>"

      assert {:ok, _} = SefazNfe.debit_note_acceptance(Map.put(base(key), :accepted, false))
      assert_receive {:posted, _endpoint, sent}
      assert sent =~ "<indAceitacao>0</indAceitacao>"

      opts = Map.merge(base(key), %{uf: "AM", observation: "Conferido"})
      assert {:ok, _} = SefazNfe.customs_presentation(opts)
      assert_receive {:posted, endpoint, sent}
      assert endpoint == url("SVRS")
      assert sent =~ "<cOrgao>13</cOrgao>"
      assert sent =~ "<tpAutor>5</tpAutor><verAplic>erp 1.0</verAplic><xObs>Conferido</xObs>"

      assert {:ok, _} = SefazNfe.customs_clearance(Map.put(base(key), :uf, "AM"))
      assert_receive {:posted, endpoint, sent}
      assert endpoint == url("SVRS")
      assert sent =~ "<tpEvento>412154</tpEvento>"
      refute sent =~ "<xObs>"
    end

    test "the observation limit counts characters, not bytes", %{key: key} do
      ok = String.duplicate("á", 128)
      assert {:ok, _} = SefazNfe.customs_presentation(Map.put(base(key), :observation, ok))
      assert_receive {:posted, _endpoint, sent}
      assert sent =~ "<xObs>#{ok}</xObs>"

      assert {:ok, _} =
               SefazNfe.customs_presentation(
                 Map.put(base(key), :observation, String.duplicate("á", 255))
               )

      long = String.duplicate("a", 256)

      assert {:error, {:invalid_observation, ^long}} =
               SefazNfe.customs_presentation(Map.put(base(key), :observation, long))
    end

    test "the access key may carry an alphanumeric CNPJ in the issuer segment", %{key: key} do
      alnum = binary_part(key, 0, 6) <> "AB12CD34EF56" <> binary_part(key, 18, 26)
      assert byte_size(alnum) == 44
      assert {:ok, _} = SefazNfe.customs_clearance(Map.put(base(key), :ch_nfe, alnum))
      assert_receive {:posted, _endpoint, sent}
      assert sent =~ "<chNFe>#{alnum}</chNFe>"

      for bad <- [
            binary_part(key, 0, 6) <> "ab12cd34ef56" <> binary_part(key, 18, 26),
            "A" <> binary_part(key, 1, 43),
            binary_part(key, 0, 43) <> "X"
          ] do
        assert {:error, :invalid_ch_nfe} =
                 SefazNfe.customs_clearance(Map.put(base(key), :ch_nfe, bad))
      end
    end

    test "a malformed tpEventoAut is a detail error, not a crash", %{key: key} do
      for bad <- [%{}, {1, 2}, self()] do
        opts = Map.put(base(key), :detail, [{"tpEventoAut", bad}])
        assert {:error, {:invalid_detail, _}} = SefazNfe.rtc_event("110001", opts)
      end

      refute_receive {:posted, _endpoint, _sent}
    end

    test "110001 with the 3-tuple tpEventoAut goes to the Ambiente Nacional", %{key: key} do
      opts = Map.merge(base(key), %{tp_autor: 1, detail: [{"tpEventoAut", %{}, "211122"}]})
      assert {:ok, _} = SefazNfe.rtc_event("110001", opts)
      assert_receive {:posted, endpoint, sent}
      assert endpoint == url("AN")
      assert sent =~ "<cOrgao>91</cOrgao>"
    end

    test "production uses the production endpoints", %{key: key} do
      opts = Map.put(base(key), :environment, :production)
      assert {:ok, _} = SefazNfe.customs_clearance(opts)
      assert_receive {:posted, endpoint, _sent}
      assert endpoint == url("SVRS", :production)
      assert endpoint =~ "https://nfe.svrs.rs.gov.br"
    end

    test "typed options are checked before the network", %{key: key} do
      assert {:error, {:missing_keys, [:items]}} = SefazNfe.cbs_credit_for_returns(base(key))

      assert {:error, {:invalid_items, :expected_1_to_990}} =
               SefazNfe.cbs_credit_for_returns(Map.put(base(key), :items, []))

      assert {:error, {:invalid_items, :duplicate_n_item}} =
               SefazNfe.cbs_credit_for_returns(
                 base(key)
                 |> Map.merge(%{
                   tp_autor: 2,
                   items: [
                     %{n_item: 1, v_cred_cbs: "1.00"},
                     %{n_item: 1, v_cred_cbs: "2.00"}
                   ]
                 })
               )

      assert {:error, {:invalid_items, :duplicate_n_item}} =
               SefazNfe.cbs_credit_for_returns(
                 base(key)
                 |> Map.merge(%{
                   tp_autor: 2,
                   items: [
                     %{n_item: 1, v_cred_cbs: "1.00"},
                     %{n_item: "1", v_cred_cbs: "2.00"}
                   ]
                 })
               )

      assert {:error, {:invalid_items, :n_item_and_v_cred_cbs}} =
               SefazNfe.cbs_credit_for_returns(
                 base(key)
                 |> Map.merge(%{tp_autor: 2, items: [%{n_item: 1}]})
               )

      assert {:error, {:missing_keys, [:accepted]}} = SefazNfe.debit_note_acceptance(base(key))

      assert {:error, {:invalid_accepted, "yes"}} =
               SefazNfe.debit_note_acceptance(Map.put(base(key), :accepted, "yes"))

      assert {:error, {:invalid_observation, ""}} =
               SefazNfe.customs_presentation(Map.put(base(key), :observation, ""))

      assert {:error, {:invalid_tp_autor, 3, ["1", "2"]}} =
               SefazNfe.cbs_credit_for_returns(
                 base(key)
                 |> Map.merge(%{tp_autor: 3, items: [%{n_item: 1, v_cred_cbs: "1.00"}]})
               )

      refute_receive {:posted, _endpoint, _sent}
    end
  end

  describe "rtc_event/2, the generic call" do
    test "sends an event nobody wrote a function for, from its XSD and a node list", %{key: key} do
      opts = Map.merge(base(key), %{tp_autor: 1, detail: [{"indQuitacao", "1"}]})

      assert {:ok, result} = SefazNfe.rtc_event("112110", opts)
      assert_receive {:posted, endpoint, sent}

      assert endpoint == url("SVRS")
      assert sent =~ ~s(Id="ID112110#{key}01")

      assert sent =~
               "<descEvento>Informação de efetivo pagamento integral para liberar crédito presumido do adquirente</descEvento>"

      assert sent =~ ~s(<detEvento versao="1.00">)
      assert result.signed_xml =~ "<Signature"
    end

    test "an integer code works and the sequence and the cOrgao are the caller's", %{key: key} do
      opts =
        Map.merge(base(key), %{
          tp_autor: 1,
          detail: [{"indQuitacao", "1"}],
          sequence: 2,
          c_orgao: 43,
          c_orgao_autor: 43
        })

      assert {:ok, _} = SefazNfe.rtc_event(112_110, opts)
      assert_receive {:posted, _endpoint, sent}
      assert sent =~ "<cOrgao>43</cOrgao>"
      assert sent =~ "<cOrgaoAutor>43</cOrgaoAutor>"
      assert sent =~ ~s(Id="ID112110#{key}02")
      assert sent =~ "<nSeqEvento>2</nSeqEvento>"
    end

    test "110001 for an event of the Ambiente Nacional goes there, any other to the SVRS", %{
      key: key
    } do
      cancel = fn code ->
        Map.merge(base(key), %{
          detail: [{"tpEventoAut", code}, {"nProtEvento", "891270000000002"}]
        })
      end

      assert {:ok, _} = SefazNfe.rtc_event("110001", cancel.("211122"))
      assert_receive {:posted, endpoint, sent}
      assert endpoint == url("AN")
      assert sent =~ "<cOrgao>91</cOrgao>"
      refute sent =~ "<tpAutor>"

      assert {:ok, _} = SefazNfe.rtc_event("110001", cancel.("412150"))
      assert_receive {:posted, endpoint, _sent}
      assert endpoint == url("SVRS")
    end

    test "is refused before the network", %{key: key} do
      opts = Map.merge(base(key), %{tp_autor: 1, detail: [{"indQuitacao", "1"}]})

      assert {:error, {:unknown_rtc_event, "999999"}} = SefazNfe.rtc_event("999999", opts)

      assert {:error, {:missing_keys, [:tp_autor]}} =
               SefazNfe.rtc_event("112110", Map.delete(opts, :tp_autor))

      assert {:error, {:invalid_tp_autor, 2, ["1"]}} =
               SefazNfe.rtc_event("112120", %{opts | tp_autor: 2})

      assert {:error, {:missing_keys, missing}} =
               SefazNfe.rtc_event("112110", Map.drop(opts, [:detail, :uf]))

      assert Enum.sort(missing) == [:detail, :uf]

      assert {:error, {:invalid_detail, "a b"}} =
               SefazNfe.rtc_event("112110", %{opts | detail: [{"a b", "1"}]})

      assert {:error, :invalid_environment} =
               SefazNfe.rtc_event("112110", %{opts | environment: :nope})

      assert {:error, :invalid_ch_nfe} = SefazNfe.rtc_event("112110", %{opts | ch_nfe: "123"})

      nfce = binary_part(key, 0, 20) <> "65" <> binary_part(key, 22, 22)

      assert {:error, {:unsupported_for_model, 65}} =
               SefazNfe.rtc_event("112110", %{opts | ch_nfe: nfce})

      assert {:error, {:unknown_uf, "XX"}} = SefazNfe.rtc_event("112110", %{opts | uf: "XX"})

      refute_receive {:posted, _endpoint, _sent}
    end

    @tag skip: @skip_xmllint
    test "with validation on, a detEvento the XSD rejects is never sent", %{key: key} do
      Application.put_env(:sefaz_nfe, :schemas, :bundled)

      assert {:error, {:schema, lines}} =
               SefazNfe.rtc_event(
                 "112110",
                 Map.merge(base(key), %{tp_autor: 1, detail: [{"indQuitacao", "2"}]})
               )

      assert Enum.any?(lines, &(&1 =~ "indQuitacao"))
      refute_receive {:posted, _endpoint, _sent}

      assert {:ok, _} =
               SefazNfe.rtc_event(
                 "112110",
                 Map.merge(base(key), %{tp_autor: 1, detail: [{"indQuitacao", "1"}]})
               )

      assert_receive {:posted, _endpoint, _sent}
    end
  end

  def forward(_event, _measurements, metadata, test), do: send(test, {:stop, metadata})

  describe "telemetry" do
    setup do
      handler = {__MODULE__, make_ref()}
      test = self()

      :telemetry.attach(handler, [:sefaz_nfe, :operation, :stop], &__MODULE__.forward/4, test)

      on_exit(fn -> :telemetry.detach(handler) end)
    end

    test "one :rtc_event span, with where it went and no document data", %{key: key} do
      assert {:ok, _} = SefazNfe.customs_clearance(base(key))
      assert_receive {:stop, %{operation: :rtc_event} = metadata}

      assert Map.delete(metadata, :telemetry_span_context) == %{
               operation: :rtc_event,
               uf: "SVRS",
               environment: :homologation,
               model: 55,
               contingency: nil,
               outcome: :ok,
               status: metadata.status,
               c_stat: 135
             }

      opts = Map.merge(base(key), %{tp_autor: 1, items: [%{n_item: 1, v_cred_cbs: "1.00"}]})
      assert {:ok, _} = SefazNfe.cbs_credit_for_returns(opts)
      assert_receive {:stop, %{operation: :rtc_event, uf: "AN"}}

      refute inspect(metadata) =~ key
      refute inspect(metadata) =~ @cnpj
    end

    test "a refusal before the network still emits the span", %{key: key} do
      assert {:error, {:unknown_rtc_event, "999999"}} =
               SefazNfe.rtc_event("999999", Map.put(base(key), :detail, []))

      assert_receive {:stop, %{operation: :rtc_event, outcome: :unknown_rtc_event, uf: "SVRS"}}
    end
  end
end
