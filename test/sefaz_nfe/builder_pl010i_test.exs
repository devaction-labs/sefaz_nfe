defmodule SefazNfe.BuilderPL010iTest do
  @moduledoc """
  The groups PL_010i_v1.02 (NT 2025.002 v1.60/v1.61, schema in production on 14/12/2026)
  adds to the NF-e. Each is built from a map; the tests that need the schema also validate
  the signed document with `xmllint` against `SEFAZ_NFE_PL_PATH` (the PL's `NFe/`).
  """

  use ExUnit.Case, async: true

  alias SefazNfe.Builder
  alias SefazNfe.Fixtures
  alias SefazNfe.NFeBuilder
  alias SefazNfe.NFeMap
  alias SefazNfe.Signer

  @pl System.get_env("SEFAZ_NFE_PL_PATH")
  @have_pl is_binary(@pl) and File.exists?(Path.join(@pl, "nfe_v4.00.xsd")) and
             System.find_executable("xmllint") != nil
  @skip_pl if(@have_pl, do: false, else: "SEFAZ_NFE_PL_PATH or xmllint is not available")

  @key44 String.duplicate("3", 44)
  @decl "Declaro, para fins de apropriação do crédito presumido solicitado, relativo à operação registrada no documento fiscal eletrônico: I - já ter efetuado o pagamento integral do valor da operação ao fornecedor, nos termos do art. 126, § 5º, II, da Lei Complementar nº 214, de 16 de janeiro de 2025; II - estar ciente de que a prestação de declaração falsa sujeita-me às penalidades administrativas e sanções penais previstas na legislação, sem prejuízo do estorno do crédito indevidamente apropriado com os acréscimos legais."

  defp d(string), do: Decimal.new(string)

  defp simple do
    key = NFeBuilder.build(c_nf: 12_345_678).access_key
    NFeMap.document(55, 3, key)
  end

  defp update_item(fun) do
    doc = simple()
    %{doc | det: [fun.(hd(doc.det))]}
  end

  defp built!(map) do
    assert {:ok, %{xml: xml}} = Builder.build_nfe(map)
    xml
  end

  # Signs with the test certificate (the schema requires a Signature) and runs xmllint.
  defp validate(map) do
    xml = built!(map)
    {:ok, signed} = Signer.sign_nfe(xml, Fixtures.cert())
    file = Path.join(System.tmp_dir!(), "pl010i_#{System.unique_integer([:positive])}.xml")
    File.write!(file, signed)

    try do
      case System.cmd("xmllint", ["--noout", "--schema", "nfe_v4.00.xsd", file],
             cd: @pl,
             stderr_to_stdout: true
           ) do
        {_output, 0} -> :ok
        {output, _status} -> output
      end
    after
      File.rm(file)
    end
  end

  # What the builder wrote, and what the schema says about it.
  defp check(doc, fragments) do
    xml = built!(doc)
    for fragment <- fragments, do: assert(xml =~ fragment)
    if @have_pl, do: assert(validate(doc) == :ok)
  end

  describe "identification of the emitter and recipient" do
    test "emit/gIdentificacaoAdicional (CNPJ or CPF) and dest/gIdentificacaoAdicional" do
      doc = simple()
      doc = put_in(doc, [:emit, :g_identificacao_adicional], %{cnpj_adicional: "12ABC34501DE35"})
      doc = put_in(doc, [:dest, :g_identificacao_adicional], %{cpf_adicional: "12345678909"})

      check(doc, [
        "<gIdentificacaoAdicional><CNPJAdicional>12ABC34501DE35</CNPJAdicional></gIdentificacaoAdicional>",
        "<gIdentificacaoAdicional><CPFAdicional>12345678909</CPFAdicional></gIdentificacaoAdicional>"
      ])
    end

    test "CNPJAdicional and CPFAdicional are a choice" do
      doc =
        put_in(simple(), [:emit, :g_identificacao_adicional], %{
          cnpj_adicional: "12ABC34501DE35",
          cpf_adicional: "12345678909"
        })

      assert {:error, errors} = Builder.build_nfe(doc)
      assert Enum.any?(errors, fn {path, _} -> :g_identificacao_adicional in path end)
    end

    test "emit/gContranotaPR (cIndOpCN)" do
      doc = put_in(simple(), [:emit, :g_contranota_pr], %{c_ind_op_cn: "3"})
      check(doc, ["<gContranotaPR><cIndOpCN>3</cIndOpCN></gContranotaPR>"])

      bad = put_in(simple(), [:emit, :g_contranota_pr], %{c_ind_op_cn: "6"})
      assert {:error, [{[:emit, :g_contranota_pr, :c_ind_op_cn], _}]} = Builder.build_nfe(bad)
    end

    test "dest/cCIBObra (12 characters)" do
      doc = put_in(simple(), [:dest, :c_cib_obra], "ABC123456789")
      check(doc, ["<cCIBObra>ABC123456789</cCIBObra>"])

      bad = put_in(simple(), [:dest, :c_cib_obra], "TOO-SHORT")
      assert {:error, [{[:dest, :c_cib_obra], _}]} = Builder.build_nfe(bad)
    end
  end

  describe "the item" do
    test "prod/nDPI" do
      doc = update_item(&put_in(&1, [:prod, :n_dpi], "202600000000001"))
      check(doc, ["<nDPI>202600000000001</nDPI>"])
    end

    test "prod/identProd with tpIdentProd, cIdentProd and indAutomotor" do
      ident = %{tp_ident_prod: "01", c_ident_prod: "12345678901", ind_automotor: "1"}
      doc = update_item(&put_in(&1, [:prod, :ident_prod], ident))

      check(doc, [
        "<identProd><tpIdentProd>01</tpIdentProd><cIdentProd>12345678901</cIdentProd><indAutomotor>1</indAutomotor></identProd>"
      ])

      bad = update_item(&put_in(&1, [:prod, :ident_prod], %{tp_ident_prod: "06"}))

      assert {:error, [{[:det, 0, :prod, :ident_prod, :tp_ident_prod], _}]} =
               Builder.build_nfe(bad)
    end

    test "prod/indBemMovelUsado accepts 2 and 3" do
      for value <- [2, 3] do
        doc = update_item(&put_in(&1, [:prod, :ind_bem_movel_usado], value))
        check(doc, ["<indBemMovelUsado>#{value}</indBemMovelUsado>"])
      end

      bad = update_item(&put_in(&1, [:prod, :ind_bem_movel_usado], 4))
      assert {:error, [{[:det, 0, :prod, :ind_bem_movel_usado], _}]} = Builder.build_nfe(bad)
    end

    test "ide/tpNFDebito 09 (retorno por recusa parcial na entrega)" do
      doc = put_in(simple(), [:ide, :tp_nf_debito], "09")
      check(doc, ["<tpNFDebito>09</tpNFDebito>"])
    end

    test "gPagAntecipado at the item, with gRefNFe (VD01, VD02, VD03)" do
      pag = %{g_ref_nfe: [%{ref_nfe: @key44}, %{ref_nfe: String.duplicate("4", 44)}]}
      doc = update_item(&Map.put(&1, :g_pag_antecipado, pag))

      check(doc, ["<gPagAntecipado><gRefNFe><refNFe>#{@key44}</refNFe></gRefNFe><gRefNFe>"])
    end

    test "gPagAntecipado at the item takes gRefNFe, not the header's refNFe" do
      doc = update_item(&Map.put(&1, :g_pag_antecipado, %{ref_nfe: [@key44]}))
      assert {:error, errors} = Builder.build_nfe(doc)
      assert Enum.any?(errors, fn {path, _} -> :g_pag_antecipado in path end)
    end

    test "DFeReferenciado is a list, with indRefPerda" do
      refs = [
        %{chave_acesso: @key44, n_item: "1", ind_ref_perda: "1"},
        %{chave_acesso: String.duplicate("4", 44), n_item: "2", ind_ref_perda: "3"}
      ]

      doc = update_item(&Map.put(&1, :dfe_referenciado, refs))

      check(doc, [
        "<DFeReferenciado><chaveAcesso>#{@key44}</chaveAcesso><nItem>1</nItem><indRefPerda>1</indRefPerda></DFeReferenciado><DFeReferenciado>"
      ])
    end

    test "a single DFeReferenciado map is no longer accepted (maxOccurs 99)" do
      ref = %{chave_acesso: @key44}
      doc = update_item(&Map.put(&1, :dfe_referenciado, ref))
      assert {:error, [{[:det, 0, :dfe_referenciado], :not_a_list}]} = Builder.build_nfe(doc)
    end
  end

  describe "IBS/CBS of the item" do
    defp with_ibs_cbs(fun), do: update_item(&update_in(&1, [:imposto, :ibs_cbs], fun))

    test "gRedBC with vRedBCIBS and vRedBCCBS" do
      doc =
        with_ibs_cbs(
          &put_in(&1, [:g_ibs_cbs, :g_red_bc], %{v_red_bc_ibs: d("10"), v_red_bc_cbs: d("5.5")})
        )

      check(doc, ["<gRedBC><vRedBCIBS>10.00</vRedBCIBS><vRedBCCBS>5.50</vRedBCCBS></gRedBC>"])
    end

    test "gCBS/indTransicao408" do
      doc = with_ibs_cbs(&put_in(&1, [:g_ibs_cbs, :g_cbs, :ind_transicao408], "1"))
      check(doc, ["<pCBS>0.9000</pCBS><indTransicao408>1</indTransicao408>"])
    end

    test "gTransfCred requires competApur (UB106a)" do
      transfer = fn credit ->
        with_ibs_cbs(fn _ -> %{cst: "800", c_class_trib: "800001", g_transf_cred: credit} end)
      end

      doc = transfer.(%{compet_apur: "2027-03", v_ibs: d("2"), v_cbs: d("8")})

      check(doc, [
        "<gTransfCred><competApur>2027-03</competApur><vIBS>2.00</vIBS><vCBS>8.00</vCBS></gTransfCred>"
      ])

      assert {:error, [{path, :required}]} =
               Builder.build_nfe(transfer.(%{v_ibs: d("2"), v_cbs: d("8")}))

      assert path == [:det, 0, :imposto, :ibs_cbs, :g_transf_cred, :compet_apur]
    end

    test "gEstornoCred/dPerda" do
      doc =
        with_ibs_cbs(fn _ ->
          %{
            cst: "000",
            c_class_trib: "000001",
            g_estorno_cred: %{
              v_ibs_est_cred: d("1"),
              v_cbs_est_cred: d("9"),
              d_perda: "2027-02-10"
            }
          }
        end)

      check(doc, [
        "<gEstornoCred><vIBSEstCred>1.00</vIBSEstCred><vCBSEstCred>9.00</vCBSEstCred><dPerda>2027-02-10</dPerda></gEstornoCred>"
      ])
    end

    test "gCredPresOper/xDecPag" do
      doc =
        with_ibs_cbs(fn ibs_cbs ->
          Map.put(ibs_cbs, :g_cred_pres_oper, %{
            v_bc_cred_pres: d("100"),
            c_cred_pres: "01",
            x_dec_pag: @decl,
            g_ibs_cred_pres: %{p_cred_pres: "0.1000", v_cred_pres: d("0.1")}
          })
        end)

      assert built!(doc) =~ "<xDecPag>#{@decl}</xDecPag>"
      if @have_pl, do: assert(validate(doc) == :ok)

      bad =
        with_ibs_cbs(
          &Map.put(&1, :g_cred_pres_oper, %{
            v_bc_cred_pres: d("1"),
            c_cred_pres: "01",
            x_dec_pag: "Declaro"
          })
        )

      assert {:error, [{path, _}]} = Builder.build_nfe(bad)
      assert List.last(path) == :x_dec_pag
    end
  end

  describe "the schema (xmllint)" do
    @describetag skip: @skip_pl

    test "the plain document is still valid against PL_010i_v1.02" do
      assert validate(simple()) == :ok
    end

    test "the schema rejects a document the builder let through" do
      doc = update_item(&put_in(&1, [:prod, :n_dpi], "202600000000001"))
      xml = String.replace(built!(doc), "<nDPI>202600000000001</nDPI>", "<nDPI>1</nDPI>")
      {:ok, signed} = Signer.sign_nfe(xml, Fixtures.cert())
      file = Path.join(System.tmp_dir!(), "pl010i_bad_#{System.unique_integer([:positive])}.xml")
      File.write!(file, signed)

      try do
        assert {_out, status} =
                 System.cmd("xmllint", ["--noout", "--schema", "nfe_v4.00.xsd", file],
                   cd: @pl,
                   stderr_to_stdout: true
                 )

        assert status != 0
      after
        File.rm(file)
      end
    end
  end
end
