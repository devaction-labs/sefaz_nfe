defmodule SefazNfe.SchemaBundledTest do
  @moduledoc """
  `SefazNfe.Schema` against the CT-e 4.00 and MDF-e 3.00 schemas shipped in
  `priv/schemas`: a valid and an invalid document of each kind, the events, and
  the layout fact that the MDF-e inclusion event (110115) carries `chNFe` only.

  `async: false`: enabling validation sets application environment. Needs
  `xmllint` on the `PATH`; skipped without it.
  """

  use ExUnit.Case, async: false

  alias SefazNfe.CTe.Events, as: CTeEvents
  alias SefazNfe.CTe.Supl
  alias SefazNfe.CTeWire
  alias SefazNfe.Fixtures
  alias SefazNfe.MDFe.Events, as: MDFeEvents
  alias SefazNfe.MDFe.QRCode
  alias SefazNfe.MDFeMap
  alias SefazNfe.Schema
  alias SefazNfe.Signer

  @moduletag skip: if(System.find_executable("xmllint"), do: false, else: "xmllint not found")

  @nfe "29260900000000000272550010000012341123456786"
  @cte_key CTeWire.key(57)
  @cte_ns "http://www.portalfiscal.inf.br/cte"
  @mdfe_ns "http://www.portalfiscal.inf.br/mdfe"

  setup do
    on_exit(fn -> Application.delete_env(:sefaz_nfe, :schemas) end)
  end

  defp signed_cte(kind) do
    %{xml: xml} = CTeWire.built(kind)
    root = if kind == :cte, do: "CTe", else: "CTeOS"
    {:ok, signed} = Signer.sign(xml, Fixtures.cert(), "infCte", root)
    {:ok, signed} = Supl.put(signed, "BA", :homologation)
    signed
  end

  defp signed_mdfe do
    {:ok, %{xml: xml}} = SefazNfe.Builder.build_mdfe(MDFeMap.mdfe())
    {:ok, signed} = Signer.sign(xml, Fixtures.cert(), "infMDFe", "MDFe")
    {:ok, signed} = QRCode.put_supl(signed, Fixtures.cert(), :homologation)
    signed
  end

  defp signed_event(event, root) do
    {:ok, signed} = Signer.sign(event, Fixtures.cert(), "infEvento", root)
    signed
  end

  # `detEvento` is an `xs:any` in the event envelope, so the envelope alone does
  # not check the event's own element: that is validated against its schema.
  defp fragment(event, ns) do
    [_all, tag, rest] = Regex.run(~r{<detEvento[^>]*><(ev\w+)(.*)</detEvento>}s, event)
    ~s(<#{tag} xmlns="#{ns}"#{rest})
  end

  describe "the bundled set" do
    test "names the entry schemas of both packages, not their pieces" do
      for name <-
            ~w(cte_v4.00.xsd cteOS_v4.00.xsd eventoCTe_v4.00.xsd mdfe_v3.00.xsd eventoMDFe_v3.00.xsd) do
        assert Schema.bundled?(name), name
      end

      refute Schema.bundled?("nfe_v4.00.xsd")
      refute Schema.bundled?("cteTiposBasico_v4.00.xsd")
      refute Schema.bundled?("xmldsig-core-schema_v1.01.xsd")
      assert "cte_v4.00.xsd" in Schema.bundled()
    end

    test "a schema that is not bundled is refused by validate_bundled/2" do
      assert {:error, {:schema, {:not_bundled, "nfe_v4.00.xsd"}}} =
               Schema.validate_bundled("<a/>", "nfe_v4.00.xsd")
    end
  end

  describe "CT-e 4.00" do
    test "a signed CT-e with infCTeSupl is valid" do
      assert :ok = Schema.validate_bundled(signed_cte(:cte), "cte_v4.00.xsd")
    end

    test "a signed CT-e OS is valid against cteOS" do
      assert :ok = Schema.validate_bundled(signed_cte(:cte_os), "cteOS_v4.00.xsd")
    end

    test "a wrong value is named" do
      broken = String.replace(signed_cte(:cte), ~r|<nCT>\d+</nCT>|, "<nCT>x</nCT>")

      assert {:error, {:schema, lines}} = Schema.validate_bundled(broken, "cte_v4.00.xsd")
      assert Enum.any?(lines, &(&1 =~ "nCT"))
    end

    test "a CT-e is not a CT-e OS" do
      assert {:error, {:schema, _lines}} =
               Schema.validate_bundled(signed_cte(:cte), "cteOS_v4.00.xsd")
    end

    test "the unsigned CT-e lacks its Signature" do
      %{xml: xml} = CTeWire.built(:cte)

      assert {:error, {:schema, lines}} = Schema.validate_bundled(xml, "cte_v4.00.xsd")
      assert Enum.any?(lines, &(&1 =~ "Signature"))
    end

    test "the signed events are valid against eventoCTe, a broken one is not" do
      base = %{
        ch_cte: @cte_key,
        tax_id: "00000000000191",
        uf_code: 29,
        tp_amb: 2,
        timestamp: "2026-09-07T10:05:00-03:00",
        n_prot: "129260000000001"
      }

      proof =
        CTeEvents.delivery_proof(
          Map.merge(base, %{
            dh_entrega: "2026-09-07T09:30:00-03:00",
            n_doc: "12",
            x_nome: "AB",
            hash: Base.encode64(:crypto.hash(:sha, "x"))
          })
        )

      cancel = CTeEvents.cancel(Map.put(base, :justification, "Erro de digitacao no valor"))

      for {event, xsd} <- [{proof, "evCECTe_v4.00.xsd"}, {cancel, "evCancCTe_v4.00.xsd"}] do
        assert :ok =
                 Schema.validate_bundled(signed_event(event, "eventoCTe"), "eventoCTe_v4.00.xsd")

        assert :ok = Schema.validate_bundled(fragment(event, @cte_ns), xsd)
      end

      short = String.replace(cancel, "Erro de digitacao no valor", "curto")

      assert {:error, {:schema, lines}} =
               Schema.validate_bundled(fragment(short, @cte_ns), "evCancCTe_v4.00.xsd")

      assert Enum.any?(lines, &(&1 =~ "xJust"))
    end

    test "the delivery hash must be the 20-byte base64Binary" do
      base = %{
        ch_cte: @cte_key,
        tax_id: "00000000000191",
        uf_code: 29,
        tp_amb: 2,
        timestamp: "2026-09-07T10:05:00-03:00",
        n_prot: "129260000000001",
        dh_entrega: "2026-09-07T09:30:00-03:00",
        n_doc: "12",
        x_nome: "AB"
      }

      event = CTeEvents.delivery_proof(Map.put(base, :hash, String.duplicate("A", 28)))

      assert {:error, {:schema, lines}} =
               Schema.validate_bundled(fragment(event, @cte_ns), "evCECTe_v4.00.xsd")

      assert Enum.any?(lines, &(&1 =~ "hashEntrega"))
    end
  end

  describe "MDF-e 3.00" do
    test "a signed MDF-e with infMDFeSupl is valid" do
      assert :ok = Schema.validate_bundled(signed_mdfe(), "mdfe_v3.00.xsd")
    end

    test "a wrong value is named" do
      broken = String.replace(signed_mdfe(), ~r|<nMDF>\d+</nMDF>|, "<nMDF>x</nMDF>")

      assert {:error, {:schema, lines}} = Schema.validate_bundled(broken, "mdfe_v3.00.xsd")
      assert Enum.any?(lines, &(&1 =~ "nMDF"))
    end

    test "the inclusion event (110115) is valid with chNFe" do
      event = inclusion(~s(<chNFe>#{@nfe}</chNFe>))

      assert :ok =
               Schema.validate_bundled(signed_event(event, "eventoMDFe"), "eventoMDFe_v3.00.xsd")

      assert :ok =
               Schema.validate_bundled(fragment(event, @mdfe_ns), "evInclusaoDFeMDFe_v3.00.xsd")
    end

    # The leiaute of evIncDFeMDFe has chNFe and nothing else in infDoc: a CT-e
    # key cannot go in a chCTe element, which the XSD does not have.
    test "the inclusion event does not accept chCTe" do
      event = inclusion(~s(<chCTe>#{@cte_key}</chCTe>))

      assert {:error, {:schema, lines}} =
               Schema.validate_bundled(fragment(event, @mdfe_ns), "evInclusaoDFeMDFe_v3.00.xsd")

      assert Enum.any?(lines, &(&1 =~ "chCTe"))
    end

    defp inclusion(document) do
      event =
        MDFeEvents.include_dfe(%{
          ch_mdfe: "29260900000000000191580010000000011123456780",
          tax_id: "00000000000191",
          uf_code: 29,
          tp_amb: 2,
          timestamp: "2026-09-07T10:05:00-03:00",
          n_prot: "929260000000001",
          c_mun_carrega: "2927408",
          x_mun_carrega: "SALVADOR",
          documents: [%{c_mun_descarga: "3550308", x_mun_descarga: "SAO PAULO", ch_nfe: @nfe}]
        })

      String.replace(event, "<chNFe>#{@nfe}</chNFe>", document)
    end
  end

  describe "the configured entry point" do
    test "is off until configured, and :bundled checks only what is bundled" do
      assert :ok = Schema.validate("<nada/>", "cte_v4.00.xsd")

      Application.put_env(:sefaz_nfe, :schemas, :bundled)
      assert {:error, {:schema, _lines}} = Schema.validate("<nada/>", "cte_v4.00.xsd")
      assert :ok = Schema.validate("<nada/>", "nfe_v4.00.xsd")
      assert :ok = Schema.validate(signed_mdfe(), "mdfe_v3.00.xsd")
    end

    test "a directory configured for the NF-e does not stop the bundled ones" do
      Application.put_env(:sefaz_nfe, :schemas, Path.expand("../fixtures/schemas", __DIR__))

      assert :ok = Schema.validate(signed_cte(:cte), "cte_v4.00.xsd")
      assert {:error, {:schema, _lines}} = Schema.validate("<nada/>", "cte_v4.00.xsd")
    end
  end
end
