defmodule SefazNfe do
  @moduledoc """
  SEFAZ NF-e and NFC-e **transport** (modelos 55 and 65).

  Does not calculate taxes. The ERP builds the XML; this library signs and
  talks to the official 4.00 webservices (and DistDFe 1.00 on the AN).

  Every service is live over mTLS. The library signs, sends and parses; it
  never composes an NF-e (AD-001), so `authorize/1` takes the XML the ERP
  built and returns it to SEFAZ byte for byte.
  """

  alias SefazNfe.DistDFe
  alias SefazNfe.DistDFe.Poller
  alias SefazNfe.Endpoints
  alias SefazNfe.EPEC
  alias SefazNfe.Events
  alias SefazNfe.Events.RTC
  alias SefazNfe.NFCe
  alias SefazNfe.Proc
  alias SefazNfe.Result
  alias SefazNfe.Schema
  alias SefazNfe.Signer
  alias SefazNfe.SOAP.Envelope
  alias SefazNfe.TaxpayerLookup
  alias SefazNfe.Telemetry

  import SefazNfe.Transport, only: [call: 4, call: 5, require_keys: 2, validate_environment: 1]

  @justification_min 15
  @tp_amb ~r|<tpAmb>([12])</tpAmb>|

  @doc """
  Sign + `NFeAutorizacao4`. Does not mutate tax nodes once SOAP exists.

  The document is `:xml` (the NF-e, signed or not) or `:nfe`, a map for
  `SefazNfe.Builder.build_nfe/2` (exactly one of them). A map that does not
  build is `{:error, {:invalid_nfe, errors}}`, before anything else; the key it
  generated is in `Id` of `:signed_xml`.

  The pipeline is validate, sign, wrap in `enviNFe`, POST, parse.

  The lote is synchronous by default: it carries one document, and SEFAZ
  rejects an asynchronous request for a single-document batch as `cStat` 452.
  When SEFAZ answers a receipt anyway — it may, under load — the protocol is
  collected later with `authorization_result/1`.

  XSD validation runs only when `SefazNfe.Schema` is configured, and then it
  fails before the network — a local error naming the offending element beats
  `cStat` 225, which names nothing.

  The result carries `:signed_xml` — what was sent — and, once a protocol
  exists, `:xml` holding the `nfeProc`. Store `:signed_xml` even on a receipt:
  an asynchronous lote answers `cStat` 103 with no protocol, and without those
  bytes the protocol collected later by `authorization_result/1` cannot be
  attached to anything. `SefazNfe.Proc.nfe_proc/2` joins the two.

  `tpAmb` is MOC data rather than a boolean — 1 is produção, 2 is homologação —
  so a mismatch against `:environment` is refused before anything is sent.

  The model is read from `<mod>`: 55 goes to the NF-e endpoints and 65 to the
  NFC-e ones; anything else is `{:error, {:unsupported_model, mod}}`. For a
  model 65 document `infNFeSupl` (with the on-line QR code 3.00) is added after
  signing unless the XML already has one; see `SefazNfe.NFCe`. `:uf` is the
  emitting UF, which selects the QR code address even where SVRS authorizes.
  `:qr_code_version` (`3`, the default, or `2`), `:csc` and `:csc_id` select the
  CSC based QR code 2.00, on-line or off-line; the CSC is a secret and is never
  logged nor returned in an error.

  ## Contingency (model 55)

  Contingency is the caller's choice (AD-005): this library never falls back to
  it, and it builds no XML, so the ERP rebuilds the document with the new
  `tpEmis` and this function routes on it:

    * `1` goes to the emitting UF's own authorizer;
    * `6` goes to SVC-AN and `7` to SVC-RS, but only when that SVC is the one
      that serves `:uf` (`SefazNfe.Endpoints.contingency_for/1`); otherwise
      `{:error, {:wrong_contingency, uf, svc}}`, where `svc` is the SVC that
      does serve it;
    * `4` is an NF-e under EPEC (`epec/1`) coming back: it goes to the ORIGIN
      authorizer, keeping `tpEmis` 4;
    * `2`, `3` and `5` (FS-IA, SCAN, FS-DA) are
      `{:error, {:unsupported, {:tp_emis, n}}}`.

  For `4`, `6` and `7` the MOC requires `dhCont` and `xJust` in `ide`; their
  absence is `{:error, {:missing_contingency_fields, [:dh_cont, :x_just]}}`
  (whichever is missing), before the network. NFC-e (model 65) has no SVC.
  """
  @spec authorize(map()) :: {:ok, Result.t()} | {:error, term()}
  def authorize(opts) when is_map(opts), do: Telemetry.span(:authorize, opts, &do_authorize/1)

  defp do_authorize(opts) do
    with {:ok, opts} <- document_source(opts),
         :ok <- require_keys(opts, [:xml, :cert, :uf, :environment]),
         :ok <- validate_environment(opts.environment),
         :ok <- reject_an(opts.uf, :nfe_autorizacao),
         :ok <- environment_matches_xml(opts.environment, opts.xml),
         {:ok, doc} <- SefazNfe.XML.parse(opts.xml),
         {:ok, model} <- model_from_mod(SefazNfe.XML.text(doc, "mod")),
         :ok <- Schema.validate(opts.xml, Map.get(opts, :schema, "nfe_v4.00.xsd")),
         {:ok, url} <- authorize_url(opts, model, doc),
         {:ok, signed} <- Signer.sign_nfe(opts.xml, opts.cert),
         {:ok, signed} <- put_supl(signed, model, opts),
         message = Envelope.send_nfe(signed, Map.get(opts, :id_lote, "1"), ind_sinc(opts)),
         {:ok, envelope} <- Envelope.wrap(:nfe_autorizacao, message),
         {:ok, body} <- call(url, envelope, opts, :nfe_autorizacao),
         {:ok, result} <- Result.parse(body) do
      {:ok, %{result | signed_xml: signed, xml: processed(Proc.nfe_proc(signed, body))}}
    end
  end

  # The document is either `:xml` or `:nfe`, the map `SefazNfe.Builder` takes,
  # which is built here and then follows the XML path. A map that does not build
  # never reaches the network.
  defp document_source(%{xml: _, nfe: _}), do: {:error, {:conflicting_keys, [:xml, :nfe]}}

  defp document_source(%{nfe: nfe} = opts) do
    case SefazNfe.Builder.build_nfe(nfe) do
      {:ok, %{xml: xml}} -> {:ok, opts |> Map.delete(:nfe) |> Map.put(:xml, xml)}
      {:error, errors} -> {:error, {:invalid_nfe, errors}}
    end
  end

  defp document_source(opts), do: {:ok, opts}

  # Model 65 has no SVC and its off-line mode is handled by `SefazNfe.NFCe`, so
  # `tpEmis` only routes a model 55 document.
  defp authorize_url(opts, 65, _doc),
    do: Endpoints.url(opts.uf, opts.environment, :nfe_autorizacao, 65)

  defp authorize_url(opts, 55, doc) do
    nfe_emission_url(SefazNfe.XML.text(doc, "tpEmis"), opts, doc)
  end

  # 1 is normal. 4 is an NF-e that went out under EPEC: it is transmitted to
  # the ORIGIN authorizer keeping tpEmis 4, not to an SVC. 6 and 7 are SVC-AN
  # and SVC-RS, and only the SVC that serves the emitter UF will take it.
  # 2, 3 and 5 (FS-IA, SCAN, FS-DA) are not supported.
  # An absent tpEmis is the XSD's to refuse (it is mandatory), not a routing
  # decision: it keeps the origin routing it always had.
  defp nfe_emission_url("1", opts, _doc), do: origin_url(opts)
  defp nfe_emission_url(nil, opts, _doc), do: origin_url(opts)

  defp nfe_emission_url("4", opts, doc) do
    with :ok <- contingency_fields(doc), do: origin_url(opts)
  end

  defp nfe_emission_url("6", opts, doc), do: svc_authorize_url(:svc_an, opts, doc)
  defp nfe_emission_url("7", opts, doc), do: svc_authorize_url(:svc_rs, opts, doc)
  defp nfe_emission_url(tp_emis, _opts, _doc), do: {:error, {:unsupported, {:tp_emis, tp_emis}}}

  defp origin_url(opts), do: Endpoints.url(opts.uf, opts.environment, :nfe_autorizacao, 55)

  defp svc_authorize_url(svc, opts, doc) do
    with {:ok, url} <- route(Map.put(opts, :contingency, svc), :nfe_autorizacao, 55),
         :ok <- contingency_fields(doc) do
      {:ok, url}
    end
  end

  # The MOC requires dhCont and xJust in `ide` whenever tpEmis is 4, 6 or 7.
  # The library does not build the XML, so it only checks they are there, before
  # SEFAZ answers with a schema or business rejection that names neither.
  defp contingency_fields(doc) do
    missing =
      for {name, field} <- [{"dhCont", :dh_cont}, {"xJust", :x_just}],
          SefazNfe.XML.text(doc, name) in [nil, ""],
          do: field

    case missing do
      [] -> :ok
      fields -> {:error, {:missing_contingency_fields, fields}}
    end
  end

  # Where `service` is called for `opts.uf`: its own authorizer, or the SVC the
  # caller names in `:contingency` (AD-005: never inferred). Only a model 55
  # document has an SVC, and only the one that serves the UF is accepted; the
  # error names the SVC that does.
  defp route(opts, service, model) do
    case Map.get(opts, :contingency) do
      nil -> Endpoints.url(opts.uf, opts.environment, service, model)
      svc -> svc_route(svc, opts, service, model)
    end
  end

  defp svc_route(svc, _opts, _service, _model) when svc not in [:svc_an, :svc_rs],
    do: {:error, {:invalid_contingency, svc}}

  defp svc_route(_svc, _opts, _service, 65), do: {:error, {:unsupported_for_model, 65}}

  defp svc_route(svc, opts, service, 55) do
    with {:ok, expected} <- Endpoints.contingency_for(opts.uf) do
      case expected do
        ^svc ->
          Endpoints.contingency_url(svc, opts.environment, service)

        other ->
          {:error, {:wrong_contingency, opts.uf |> to_string() |> String.upcase(), other}}
      end
    end
  end

  # `:contingency` has no meaning on the Ambiente Nacional.
  defp an_opts(opts), do: opts |> Map.delete(:contingency) |> Map.put(:uf, "AN")

  defp model_from_mod("55"), do: {:ok, 55}
  defp model_from_mod("65"), do: {:ok, 65}
  defp model_from_mod(mod), do: {:error, {:unsupported_model, mod}}

  defp put_supl(signed, 65, opts) do
    qr_opts = opts |> Map.take([:qr_code_version, :csc, :csc_id]) |> Map.to_list()
    NFCe.put_supl(signed, opts.uf, opts.environment, qr_opts)
  end

  defp put_supl(signed, 55, _opts), do: {:ok, signed}

  # The model an access key carries: positions 21 and 22 (0-based 20).
  defp key_model(ch_nfe) do
    case binary_part(ch_nfe, 20, 2) do
      "55" -> {:ok, 55}
      "65" -> {:ok, 65}
      mod -> {:error, {:unsupported_model, mod}}
    end
  end

  # `:model` selects the endpoints of the services that take no document.
  defp model(opts) do
    case Map.get(opts, :model, 55) do
      model when model in [55, 65] -> {:ok, model}
      other -> {:error, {:unsupported_model, other}}
    end
  end

  # Synchronous, because this library sends one document per lote and SEFAZ
  # rejects an asynchronous request for a single-document batch outright
  # (cStat 452). Asynchronous only makes sense for a real batch, which is not
  # what v1 builds; `sync: false` is kept for a caller who assembles one.
  defp ind_sinc(opts), do: if(Map.get(opts, :sync, true), do: 1, else: 0)

  @doc """
  `NFeRetAutorizacao4` for a receipt (`n_rec`).

  What an asynchronous `authorize/1` leaves to be collected. `cStat` 105 means
  the batch is still processing and the caller should ask again; 104 means it
  finished, and the document's own outcome is read from the nested protocol.

  `:model` (55 by default, or 65) selects the endpoints.

  `:signed_xml` is optional: the signed `NFe` that was sent, which is
  `:signed_xml` of the `authorize/1` result. With it, and a `protNFe` of the same
  key in the answer, the result's `:xml` is the `nfeProc` exactly as
  `authorize/1` builds it (`SefazNfe.Proc.nfe_proc/2`), so a document that was
  authorized through a receipt ends up with the same legal file. The result
  carries it back as `:signed_xml`. Without it nothing changes: `:xml` is `nil`.
  A `protNFe` of another key, or one whose digest is not the document's, or one
  that is not an authorization, leaves `:xml` as `nil` (the protocol is still in
  the result).

  The SOAP answer is in `:response_xml`; see `SefazNfe.Result`.

  ## `:contingency`

  Optional, `:svc_an` or `:svc_rs`: collect the receipt from that SVC instead of
  the origin, for a batch that `authorize/1` sent to it. Absent means the UF's
  own authorizer, exactly as before. It must be the SVC that serves `:uf`, else
  `{:error, {:wrong_contingency, uf, svc}}` naming the one that does; NFC-e has
  no SVC (`{:error, {:unsupported_for_model, 65}}`). It is never inferred
  (AD-005).
  """
  @spec authorization_result(map()) :: {:ok, Result.t()} | {:error, term()}
  def authorization_result(opts) when is_map(opts),
    do: Telemetry.span(:authorization_result, opts, &do_authorization_result/1)

  defp do_authorization_result(opts) do
    with :ok <- require_keys(opts, [:n_rec, :cert, :uf, :environment]),
         :ok <- validate_environment(opts.environment),
         :ok <- validate_signed_xml(opts),
         {:ok, model} <- model(opts),
         {:ok, url} <- route(opts, :nfe_ret_autorizacao, model),
         message = Envelope.authorization_result(opts.n_rec, Envelope.tp_amb(opts.environment)),
         {:ok, envelope} <- Envelope.wrap(:nfe_ret_autorizacao, message),
         {:ok, body} <- call(url, envelope, opts, :nfe_ret_autorizacao),
         {:ok, result} <- Result.parse(body) do
      {:ok, attach_nfe_proc(result, opts, body)}
    end
  end

  # An optional `:signed_xml` is the NFe that was sent. It must be a string; the
  # facts about it are read where they are needed.
  defp validate_signed_xml(opts) do
    case Map.get(opts, :signed_xml) do
      nil -> :ok
      xml when is_binary(xml) -> :ok
      _other -> {:error, :invalid_xml}
    end
  end

  # With the signed NFe, the answer's own protNFe becomes the `nfeProc`, as in
  # `authorize/1`; a protocol of another key or digest leaves `:xml` nil.
  defp attach_nfe_proc(result, opts, body) do
    case Map.get(opts, :signed_xml) do
      nil -> result
      signed -> %{result | signed_xml: signed, xml: processed(Proc.nfe_proc(signed, body))}
    end
  end

  # A consultation names a key, so a signed NFe of another one is a caller bug
  # worth refusing before SEFAZ is asked.
  defp signed_xml_matches_key(%{signed_xml: signed, ch_nfe: ch_nfe}) when is_binary(signed) do
    with {:ok, doc} <- SefazNfe.XML.parse(signed) do
      case SefazNfe.XML.attribute(doc, "infNFe", "Id") do
        "NFe" <> ^ch_nfe -> :ok
        "NFe" <> _other -> {:error, :signed_xml_key_mismatch}
        _no_id -> {:error, :signed_xml_key_mismatch}
      end
    end
  end

  defp signed_xml_matches_key(_opts), do: :ok

  @doc """
  `NFeStatusServico4` for one UF.

  The cheapest official call there is, and the one that proves the A1, the mTLS
  handshake and the endpoint table in a single round trip. `cStat` 107 is
  `:in_operation`; 108 and 109 are `:retryable` (the authorizer is paused), and
  all arrive as `{:ok, result}` because SEFAZ answered. See `SefazNfe.CStat`.

  `:model` (55 by default, or 65) selects the NF-e or the NFC-e authorizer.

  `:contingency` (`:svc_an` or `:svc_rs`) asks the SVC instead. See
  `consult_protocol/1` for the rules, which are the same here.
  """
  @spec service_status(map()) :: {:ok, Result.t()} | {:error, term()}
  def service_status(opts) when is_map(opts),
    do: Telemetry.span(:service_status, opts, &do_service_status/1)

  defp do_service_status(opts) do
    with :ok <- require_keys(opts, [:cert, :uf, :environment]),
         :ok <- validate_environment(opts.environment),
         {:ok, model} <- model(opts),
         {:ok, url} <- route(opts, :nfe_status_servico, model),
         {:ok, uf_code} <- Endpoints.uf_code(opts.uf),
         message = Envelope.status_service(uf_code, Envelope.tp_amb(opts.environment)),
         {:ok, envelope} <- Envelope.wrap(:nfe_status_servico, message),
         {:ok, body} <- call(url, envelope, opts, :nfe_status_servico) do
      Result.parse(body)
    end
  end

  @doc """
  `NFeDistribuicaoDFe` on the Ambiente Nacional. Caller persists `ult_nsu`.

  `:tax_id` is the CNPJ or CPF of the interested party — the `distDFeInt`
  envelope carries it, so it is required even though the URL is always the AN.
  `:uf` is the querying party's own state, which the envelope carries as
  `cUFAutor`. It is required and must be a real UF: the Ambiente Nacional's own
  code is rejected there as `cStat` 215.

  A CPF is 11 digits; a CNPJ is 14 and alphanumeric since NT 2025.002 (CNPJ
  alfa), meaning 12 characters of `[A-Z0-9]` plus a two digit DV. Only the shape
  is checked here — the check digits and the registration itself are SEFAZ's to
  validate.
  """
  @spec dist_dfe(map()) :: {:ok, SefazNfe.DistDFe.t()} | {:error, term()}
  def dist_dfe(opts) when is_map(opts), do: Telemetry.span(:dist_dfe, opts, &do_dist_dfe/1)

  defp do_dist_dfe(opts) do
    with :ok <- require_keys(opts, [:tax_id, :uf, :cert, :environment]),
         :ok <- validate_environment(opts.environment),
         :ok <- validate_tax_id(opts.tax_id),
         {:ok, cursor} <- dist_cursor(opts),
         {:ok, url} <- Endpoints.url("AN", opts.environment, :nfe_distribuicao_dfe),
         {:ok, uf_code} <- Endpoints.uf_code(opts.uf),
         message =
           Envelope.dist_dfe(
             opts.tax_id,
             uf_code,
             Envelope.tp_amb(opts.environment),
             cursor
           ),
         {:ok, envelope} <- Envelope.wrap(:nfe_distribuicao_dfe, message),
         {:ok, body} <- call(url, envelope, opts, :nfe_distribuicao_dfe) do
      DistDFe.parse(body)
    end
  end

  @doc """
  `NFeConsultaCadastro` (`CadConsultaCadastro4`): the state taxpayer registry.

  `:uf` is the UF whose registry is consulted, and also selects the endpoint.
  Exactly one filter is required: `:tax_id` (CPF, or CNPJ including the
  alphanumeric one; shape-checked like everywhere else) or `:ie`, a state
  registration of 2 to 14 digits (shape only).

  Neither filter, or both, is `{:error, {:invalid_filter, :missing | :ambiguous}}`;
  a malformed state registration is `{:error, :invalid_ie}`. A UF whose
  authorizer does not offer the service (AM, and MA through SVAN) is
  `{:error, {:unknown_endpoint, uf, :nfe_consulta_cadastro}}`.

  `cStat` 111 and 112 carry one or several records, and a rejection such as 259
  (not registered) is still `{:ok, lookup}` with `taxpayers: []`. See
  `SefazNfe.TaxpayerLookup`.
  """
  @spec consult_taxpayer(map()) :: {:ok, SefazNfe.TaxpayerLookup.t()} | {:error, term()}
  def consult_taxpayer(opts) when is_map(opts),
    do: Telemetry.span(:consult_taxpayer, opts, &do_consult_taxpayer/1)

  defp do_consult_taxpayer(opts) do
    with :ok <- require_keys(opts, [:cert, :uf, :environment]),
         :ok <- validate_environment(opts.environment),
         {:ok, filter} <- taxpayer_filter(opts),
         {:ok, url} <- Endpoints.url(opts.uf, opts.environment, :nfe_consulta_cadastro),
         uf = opts.uf |> to_string() |> String.upcase(),
         message = Envelope.consult_taxpayer(uf, filter),
         {:ok, envelope} <- Envelope.wrap(:nfe_consulta_cadastro, message),
         operation = Endpoints.operation(uf, :nfe_consulta_cadastro),
         {:ok, body} <-
           call(url, envelope, opts, :nfe_consulta_cadastro, operation: operation) do
      TaxpayerLookup.parse(body)
    end
  end

  defp taxpayer_filter(opts) do
    case {Map.fetch(opts, :tax_id), Map.fetch(opts, :ie)} do
      {:error, :error} ->
        {:error, {:invalid_filter, :missing}}

      {{:ok, _tax_id}, {:ok, _ie}} ->
        {:error, {:invalid_filter, :ambiguous}}

      {{:ok, tax_id}, :error} ->
        with :ok <- validate_tax_id(tax_id), do: {:ok, {:tax_id, tax_id}}

      {:error, {:ok, ie}} ->
        with :ok <- validate_ie(ie), do: {:ok, {:ie, ie}}
    end
  end

  defp validate_ie(ie) when is_binary(ie) do
    if String.match?(ie, ~r/^\d{2,14}$/), do: :ok, else: {:error, :invalid_ie}
  end

  defp validate_ie(_), do: {:error, :invalid_ie}

  @doc """
  `NFeConsultaProtocolo4` by 44-digit access key.

  The idempotent way back after a crash between a receipt and a protocol: ask
  SEFAZ what it did with a document instead of sending the batch again.

  The model comes from the key, so an NFC-e is asked of the NFC-e authorizer.

  `:signed_xml` is optional: the signed `NFe` that was sent. With it, when the
  answer holds a `protNFe` of the key (an authorized document), the result's
  `:xml` is the `nfeProc` as `authorize/1` builds it. Only the `protNFe` goes in:
  a `procEventoNFe` the answer carries (a cancellation) is not copied, so
  `SefazNfe.Proc.cancel_register/2` can still append it. A `:signed_xml` whose
  key is not `:ch_nfe` is `{:error, :signed_xml_key_mismatch}`, before SEFAZ is
  called. The result carries it back as `:signed_xml`. Without it `:xml` is
  `nil`, as before.

  The SOAP answer is in `:response_xml`; see `SefazNfe.Result`.

  ## `:contingency`

  Optional, `:svc_an` or `:svc_rs`: ask that SVC instead of the origin. Absent
  means the UF's own authorizer, exactly as before. It must be the SVC that
  serves `:uf`, else `{:error, {:wrong_contingency, uf, svc}}` naming the one
  that does; NFC-e has no SVC (`{:error, {:unsupported_for_model, 65}}`).

  It is never inferred from the key's `tpEmis` digit (AD-005): once contingency
  ends, documents issued under SVC are handled at the origin, so only the
  caller knows which authorizer holds the document now. `cancel/1`, `cce/1` and
  `service_status/1` take the same option with the same rules.
  """
  @spec consult_protocol(map()) :: {:ok, Result.t()} | {:error, term()}
  def consult_protocol(opts) when is_map(opts),
    do: Telemetry.span(:consult_protocol, opts, &do_consult_protocol/1)

  defp do_consult_protocol(opts) do
    with :ok <- require_keys(opts, [:ch_nfe, :cert, :uf, :environment]),
         :ok <- validate_environment(opts.environment),
         :ok <- validate_ch_nfe(opts.ch_nfe),
         :ok <- validate_signed_xml(opts),
         :ok <- signed_xml_matches_key(opts),
         {:ok, model} <- key_model(opts.ch_nfe),
         {:ok, url} <- route(opts, :nfe_consulta_protocolo, model),
         message = Envelope.consult_protocol(opts.ch_nfe, Envelope.tp_amb(opts.environment)),
         {:ok, envelope} <- Envelope.wrap(:nfe_consulta_protocolo, message),
         {:ok, body} <- call(url, envelope, opts, :nfe_consulta_protocolo),
         {:ok, result} <- Result.parse(body) do
      {:ok, attach_nfe_proc(result, opts, body)}
    end
  end

  @doc """
  Event 110111, cancelling an authorized NF-e via `NFeRecepcaoEvento4`.

  Needs the protocol the authorization returned, and a justification of at
  least 15 characters as the MOC requires. The model comes from the key, so an
  NFC-e is cancelled at the NFC-e authorizer. Takes the optional `:contingency`
  described in `consult_protocol/1`.

  Like every event (`cce/1`, `manifest/2`, `epec/1`), the result carries
  `:signed_xml` (the `evento` sent) and, once SEFAZ registered it (`cStat` 135,
  136 or 155), `:xml` holding the `procEventoNFe` from
  `SefazNfe.Proc.event_proc/2`. `SefazNfe.Proc.cancel_register/2` appends the
  cancellation to the `nfeProc`.
  """
  @spec cancel(map()) :: {:ok, Result.t()} | {:error, term()}
  def cancel(opts) when is_map(opts), do: Telemetry.span(:cancel, opts, &do_cancel/1)

  defp do_cancel(opts) do
    with :ok <-
           require_keys(opts, [
             :ch_nfe,
             :n_prot,
             :justification,
             :tax_id,
             :cert,
             :uf,
             :environment
           ]),
         :ok <- validate_environment(opts.environment),
         :ok <- validate_ch_nfe(opts.ch_nfe),
         :ok <- validate_tax_id(opts.tax_id),
         :ok <- validate_justification(opts.justification),
         {:ok, model} <- key_model(opts.ch_nfe) do
      send_event(opts, &Events.cancel/1, model)
    end
  end

  @doc """
  Event 110110, the Carta de Correção Eletrônica, via `NFeRecepcaoEvento4`.

  `:sequence` numbers the correction; each one replaces the previous text
  rather than adding to it.

  NFC-e has no Carta de Correção: a model 65 key is
  `{:error, {:unsupported_for_model, 65}}`. Takes the optional `:contingency`
  described in `consult_protocol/1`.
  """
  @spec cce(map()) :: {:ok, Result.t()} | {:error, term()}
  def cce(opts) when is_map(opts), do: Telemetry.span(:cce, opts, &do_cce/1)

  defp do_cce(opts) do
    with :ok <- require_keys(opts, [:ch_nfe, :correction, :tax_id, :cert, :uf, :environment]),
         :ok <- validate_environment(opts.environment),
         :ok <- validate_ch_nfe(opts.ch_nfe),
         :ok <- validate_tax_id(opts.tax_id),
         :ok <- validate_justification(opts.correction),
         {:ok, 55} <- cce_model(opts.ch_nfe) do
      send_event(opts, &Events.correction/1, 55)
    end
  end

  @doc """
  Manifestação do destinatário for a document received through DistDFe.

  `type` is one of `:confirmation`, `:awareness`, `:unaware` or
  `:not_performed`; the last one needs a `:justification`. Confirming an
  operation is also what releases the full XML of a note DistDFe only
  summarised.

  These events are processed by the Ambiente Nacional, so no `:uf` is needed.
  """
  @spec manifest(atom(), map()) :: {:ok, Result.t()} | {:error, term()}
  def manifest(type, opts) when is_atom(type) and is_map(opts),
    do: Telemetry.span(:manifest, opts, &do_manifest(type, &1))

  defp do_manifest(type, opts) do
    with :ok <- require_keys(opts, [:ch_nfe, :tax_id, :cert, :environment]),
         :ok <- validate_environment(opts.environment),
         :ok <- validate_ch_nfe(opts.ch_nfe),
         :ok <- validate_tax_id(opts.tax_id),
         :ok <- validate_manifestation(type, opts) do
      opts
      |> an_opts()
      |> send_event(&Events.manifestation(type, &1), 55)
    end
  end

  @doc """
  Event 110140, the EPEC (Evento Prévio de Emissão em Contingência), for an
  NF-e model 55.

  `:xml` is the NF-e issued with `tpEmis` 4, signed or not. It is read and never
  modified; every value the event carries (`chNFe`, `cUF`, `dhEmi`, `tpNF`, the
  emitter's `IE`, the recipient's `UF`, document and `IE`, `vNF`, `vICMS`,
  `vST`) is copied from it. `:verAplic` defaults to its `verProc`: pass
  `:ver_aplic` to override. `:id_lote` is optional.

  EPEC is processed by the Ambiente Nacional (`cOrgao` 91, no `:uf` needed),
  sequence 1, authored by the emitter, and signed on `infEvento` like every
  event. SEFAZ answers `cStat` 136 with the protocol (`:n_prot`) and the
  registration time (`:dh_recbto`).

  Refused before the network: a model other than 55
  (`{:unsupported_for_model, 65}`), a document that is not `tpEmis` 4
  (`{:not_epec_document, tp_emis}`), no recipient (`{:epec, :missing_dest}`) and
  an access key whose UF is not `cUF`
  (`{:epec, {:ch_nfe_uf_mismatch, key_uf, c_uf}}`).

  ## What this does not do

  Choosing contingency is the caller's (AD-005); nothing here switches to it. The
  caller also owns the rest of the flow: the DANFE has to carry the EPEC notice,
  and the NF-e itself has to be transmitted to its **origin** authorizer, keeping
  `tpEmis` 4, within 168 hours (`authorize/1` routes a `tpEmis` 4 document there).
  """
  @spec epec(map()) :: {:ok, Result.t()} | {:error, term()}
  def epec(opts) when is_map(opts), do: Telemetry.span(:epec, opts, &do_epec/1)

  defp do_epec(opts) do
    with :ok <- require_keys(opts, [:xml, :cert, :environment]),
         :ok <- validate_environment(opts.environment),
         :ok <- environment_matches_xml(opts.environment, opts.xml),
         {:ok, facts} <- EPEC.extract(opts.xml, ver_aplic: Map.get(opts, :ver_aplic)),
         :ok <- validate_ch_nfe(facts.ch_nfe),
         :ok <- validate_tax_id(facts.tax_id) do
      opts
      |> an_opts()
      |> Map.merge(%{ch_nfe: facts.ch_nfe, tax_id: facts.tax_id, epec: facts.epec})
      |> send_event(&Events.epec/1, 55)
    end
  end

  @doc """
  Sends an RTC event of NT 2026.011 (the consumption-tax reform) for an NF-e model
  55, for any `code` whose XSD ships in `priv/schemas/nfe_events_1.00`
  (`SefazNfe.Events.RTC.codes/0`).

  Every such event shares the envelope and the head of `detEvento`; this call
  writes them and puts `:detail`, the specific part, after them. `:detail` is an
  ordered list of nodes with the XSD's element names (see `SefazNfe.Events.RTC`),
  so a new event needs no library change:

      SefazNfe.rtc_event("211134", %{
        ch_nfe: key, tax_id: "00000000000191", cert: cert, uf: "SP",
        environment: :production, tp_autor: 2, ver_aplic: "erp 1.0",
        detail: [{"indAceitacao", "1"}]
      })

  Options:

    * `:ch_nfe`, `:tax_id` (the author's CNPJ or CPF), `:cert`, `:environment`;
    * `:uf` - the author's UF: it gives `cOrgaoAutor` (override it with
      `:c_orgao_autor`, an IBGE code) and, for an event the SVRS authorizes, the
      `cOrgao` of the envelope (override with `:c_orgao`). Required;
    * `:tp_autor` - required unless the event has none (110001); checked against
      the XSD's values;
    * `:detail` - the specific part, `[]` when the event has none;
    * `:ver_aplic` - the author's application version, 1 to 20 characters
      (default `"sefaz_nfe-<version>"`); `:sequence` (default 1), `:timestamp`
      and `:id_lote` as for the other events.

  Routing follows NT 2026.011 section 2.1: 211122 goes to the Ambiente Nacional
  (`cOrgao` 91), every other event to the SVRS; 110001 (cancelling an event)
  follows the `tpEventoAut` it names. `:uf` therefore never selects the
  endpoint. Results are those of the other events (`:signed_xml`, and `:xml`, the
  `procEventoNFe`, once registered). NT 2026.011 recommends one event per request,
  which is what this sends.

  Refused before the network: a code with no schema (`{:unknown_rtc_event, code}`),
  a model other than 55 (`{:unsupported_for_model, 65}`), a `tpAutor` the XSD does
  not allow (`{:invalid_tp_autor, value, allowed}`), a malformed `:detail`
  (`{:invalid_detail, term}`) and, when schema validation is enabled
  (`SefazNfe.Schema`), a `detEvento` the XSD rejects (`{:schema, [line, ...]}`).
  The business rules of the NT (who may author, whether the event is available yet,
  one per note) are SEFAZ's to answer.
  """
  @spec rtc_event(String.t() | integer(), map()) :: {:ok, Result.t()} | {:error, term()}
  def rtc_event(code, opts) when is_map(opts), do: rtc_span(code, opts, &{:ok, &1})

  @doc """
  Event 211122: request of CBS credit for goods received in return of sales before
  January 2027 (art. 379 of LC 214/2025). Authorized by the Ambiente Nacional.

  `:items` is a list of `%{n_item: n, v_cred_cbs: value}`, one per item of the NF-e
  (`nItem` must not repeat; at most 990), the value being the PIS/COFINS that
  affected that item. `:tp_autor` is 1 (emitter, for an entry NF-e) or 2
  (recipient, for an exit NF-e). Other options and errors: `rtc_event/2`.
  """
  @spec cbs_credit_for_returns(map()) :: {:ok, Result.t()} | {:error, term()}
  def cbs_credit_for_returns(opts) when is_map(opts),
    do: rtc_span("211122", opts, &credit_items_detail/1)

  @doc """
  Event 211134: the supplier's (recipient of the debit note) acceptance of the
  amounts a debit note of type 09 (return by partial refusal) put in its IBS/CBS
  assessment. `:accepted` is `true` (`indAceitacao` 1) or `false` (0). The author is
  always the recipient (`tpAutor` 2). Not cancellable: it substitutes. Other options
  and errors: `rtc_event/2`.
  """
  @spec debit_note_acceptance(map()) :: {:ok, Result.t()} | {:error, term()}
  def debit_note_acceptance(opts) when is_map(opts),
    do: rtc_span("211134", opts, &acceptance_detail/1)

  @doc """
  Event 412150: presentation of goods for customs clearance in an incentivized area
  (ZFM and ALC), authored by the Fisco (`tpAutor` 5) of AC, AM, AP, RO or RR, with
  the optional observation `:observation` (`xObs`, 1 to 255 characters). One per
  NF-e, even if cancelled. Other options and errors: `rtc_event/2`.
  """
  @spec customs_presentation(map()) :: {:ok, Result.t()} | {:error, term()}
  def customs_presentation(opts) when is_map(opts),
    do: rtc_span("412150", opts, &observation_detail/1)

  @doc """
  Event 412154: conclusion of customs clearance in an incentivized area, authored by
  the Fisco (`tpAutor` 5), with the optional `:observation` (`xObs`). One per NF-e,
  even if cancelled. Other options and errors: `rtc_event/2`.
  """
  @spec customs_clearance(map()) :: {:ok, Result.t()} | {:error, term()}
  def customs_clearance(opts) when is_map(opts),
    do: rtc_span("412154", opts, &observation_detail/1)

  # `prepare` turns the typed options of the four named events into `:detail` and
  # `:tp_autor`; the generic call passes them through.
  defp rtc_span(code, opts, prepare) do
    Telemetry.span(:rtc_event, Map.put(opts, :rtc_code, to_string(code)), fn opts ->
      with {:ok, opts} <- prepare.(opts), do: do_rtc_event(to_string(code), opts)
    end)
  end

  defp credit_items_detail(opts) do
    with :ok <- require_keys(opts, [:items]),
         {:ok, nodes} <- credit_nodes(opts.items) do
      {:ok, Map.put(opts, :detail, nodes)}
    end
  end

  defp credit_nodes(items) when is_list(items) and items != [] and length(items) <= 990 do
    nodes =
      for %{n_item: n_item, v_cred_cbs: value} <- items do
        {"gCreditoCBS", %{"nItem" => n_item}, [{"vCredCBS", value}]}
      end

    cond do
      length(nodes) != length(items) ->
        {:error, {:invalid_items, :n_item_and_v_cred_cbs}}

      nodes |> Enum.uniq_by(&item_id(elem(&1, 1)["nItem"])) |> length() != length(nodes) ->
        {:error, {:invalid_items, :duplicate_n_item}}

      true ->
        {:ok, nodes}
    end
  end

  defp credit_nodes(_items), do: {:error, {:invalid_items, :expected_1_to_990}}

  # `detail_xml/1` writes `1` and `"1"` the same way, so they are the same item.
  defp item_id(n_item) when is_integer(n_item), do: Integer.to_string(n_item)
  defp item_id(n_item), do: n_item

  defp acceptance_detail(opts) do
    case Map.fetch(opts, :accepted) do
      {:ok, accepted} when is_boolean(accepted) ->
        {:ok,
         opts
         |> Map.put(:tp_autor, 2)
         |> Map.put(:detail, [{"indAceitacao", if(accepted, do: "1", else: "0")}])}

      {:ok, other} ->
        {:error, {:invalid_accepted, other}}

      :error ->
        {:error, {:missing_keys, [:accepted]}}
    end
  end

  defp observation_detail(opts) do
    detail =
      case Map.get(opts, :observation) do
        nil -> []
        text when is_binary(text) -> observation_nodes(text)
        other -> throw({:invalid_observation, other})
      end

    {:ok, opts |> Map.put(:tp_autor, 5) |> Map.put(:detail, detail)}
  catch
    {:invalid_observation, other} -> {:error, {:invalid_observation, other}}
  end

  defp observation_nodes(text) do
    if String.length(text) in 1..255,
      do: [{"xObs", text}],
      else: throw({:invalid_observation, text})
  end

  defp do_rtc_event(code, opts) do
    with :ok <- require_keys(opts, [:ch_nfe, :tax_id, :cert, :environment, :uf, :detail]),
         :ok <- validate_environment(opts.environment),
         :ok <- validate_rtc_ch_nfe(opts.ch_nfe),
         :ok <- validate_tax_id(opts.tax_id),
         {:ok, 55} <- cce_model(opts.ch_nfe),
         {:ok, spec} <- RTC.fetch(code),
         {:ok, tp_autor} <- RTC.tp_autor(spec, Map.get(opts, :tp_autor)),
         {:ok, detail_xml} <- RTC.detail_xml(opts.detail),
         {:ok, author_code} <- author_code(opts),
         authorizer = RTC.authorizer(spec.code, opts.detail),
         {:ok, c_orgao} <- envelope_code(authorizer, opts),
         event =
           %{
             spec: spec,
             tp_autor_text: tp_autor,
             c_orgao_autor: author_code,
             ver_aplic: ver_aplic(opts),
             detail_xml: detail_xml,
             ch_nfe: opts.ch_nfe,
             tax_id: opts.tax_id,
             uf_code: c_orgao,
             tp_amb: Envelope.tp_amb(opts.environment),
             sequence: Map.get(opts, :sequence, 1)
           }
           |> Map.merge(Map.take(opts, [:timestamp]))
           |> Events.rtc(),
         :ok <- RTC.validate(spec.code, event),
         route_opts = rtc_route_opts(authorizer, opts),
         {:ok, url} <- Endpoints.url(route_opts.uf, opts.environment, :nfe_recepcao_evento, 55) do
      dispatch_event(url, event, route_opts)
    end
  end

  defp author_code(%{c_orgao_autor: code}) when is_integer(code), do: {:ok, code}
  defp author_code(opts), do: Endpoints.uf_code(opts.uf)

  defp envelope_code(:an, _opts), do: {:ok, 91}
  defp envelope_code(:svrs, %{c_orgao: code}) when is_integer(code), do: {:ok, code}
  defp envelope_code(:svrs, opts), do: Endpoints.uf_code(opts.uf)

  defp rtc_route_opts(:an, opts), do: an_opts(opts)
  defp rtc_route_opts(:svrs, opts), do: opts |> Map.delete(:contingency) |> Map.put(:uf, "SVRS")

  defp ver_aplic(opts) do
    Map.get_lazy(opts, :ver_aplic, fn ->
      "sefaz_nfe-" <> to_string(Application.spec(:sefaz_nfe, :vsn))
    end)
  end

  defp cce_model(ch_nfe) do
    case key_model(ch_nfe) do
      {:ok, 65} -> {:error, {:unsupported_for_model, 65}}
      other -> other
    end
  end

  defp validate_manifestation(type, opts) do
    cond do
      type not in [:confirmation, :awareness, :unaware, :not_performed] ->
        {:error, {:unknown_manifestation, type}}

      type == :not_performed ->
        with :ok <- require_keys(opts, [:justification]),
             do: validate_justification(opts.justification)

      true ->
        :ok
    end
  end

  defp send_event(opts, build, model) do
    with {:ok, url} <- route(opts, :nfe_recepcao_evento, model),
         {:ok, uf_code} <- Endpoints.uf_code(opts.uf) do
      dispatch_event(url, build.(event_opts(opts, uf_code)), opts)
    end
  end

  # Signs the `evento`, sends it through `NFeRecepcaoEvento4` and reads the answer.
  defp dispatch_event(url, event, opts) do
    with {:ok, signed} <- Signer.sign(event, opts.cert, "infEvento", "evento"),
         message = Envelope.send_event(signed, Map.get(opts, :id_lote, "1")),
         {:ok, envelope} <- Envelope.wrap(:nfe_recepcao_evento, message),
         {:ok, body} <- call(url, envelope, opts, :nfe_recepcao_evento),
         {:ok, result} <- Result.parse(body) do
      {:ok, %{result | signed_xml: signed, xml: processed(Proc.event_proc(signed, body))}}
    end
  end

  defp event_opts(opts, uf_code) do
    Map.merge(opts, %{uf_code: uf_code, tp_amb: Envelope.tp_amb(opts.environment)})
  end

  @doc """
  Starts a DistDFe poller for one tax ID under `SefazNfe.DistDFe.Supervisor`.

  `opts` must include `:tax_id`, `:cert` and `:handler` — the poller delivers
  every page to the handler, which owns the cursor. See
  `SefazNfe.DistDFe.Poller` for the handler contract and the remaining options
  (`:environment`, `:ult_nsu`, `:interval`, `:fetch`).
  """
  @spec start_dist_dfe_poller(keyword()) :: DynamicSupervisor.on_start_child()
  def start_dist_dfe_poller(opts) when is_list(opts) do
    DynamicSupervisor.start_child(SefazNfe.DistDFe.Supervisor, {Poller, opts})
  end

  @doc """
  `NFeInutilizacao4`, closing a range of NF-e numbers that was never used.

  A broken sequence still has to be accounted for, and this is how. `:model`
  defaults to 55 and `:year` to the current one; it is the `mod` of the voided
  range and also selects the endpoints, so 65 voids NFC-e numbers at the NFC-e
  authorizer.

  The result carries `:signed_xml` (the `inutNFe` sent) and, on `cStat` 102,
  `:xml` holding the `procInutNFe` from `SefazNfe.Proc.void_proc/2`.

  Inutilização is always done at the origin authorizer: SVC does not offer it,
  so `:contingency` is ignored here.

  Acre, Bahia and São Paulo discontinued the service (Ajustes SINIEF 40/2026 for
  NF-e and 38/2026 for NFC-e; NT 2023.002 v1.02, rule I01a: shut on 11/11/2026,
  test and production, answering HTTP 404 or cStat 998 "Serviço Desativado").
  For `:uf` AC, BA or SP, models 55 and 65, in both environments, this returns
  `{:error, {:service_discontinued, uf}}` (`uf` upcased) without any network call.
  """
  @spec void_numbers(map()) :: {:ok, Result.t()} | {:error, term()}
  def void_numbers(opts) when is_map(opts),
    do: Telemetry.span(:void_numbers, opts, &do_void_numbers/1)

  defp do_void_numbers(opts) do
    with :ok <-
           require_keys(opts, [
             :serie,
             :n_ini,
             :n_fim,
             :justification,
             :tax_id,
             :cert,
             :uf,
             :environment
           ]),
         :ok <- validate_environment(opts.environment),
         :ok <- validate_tax_id(opts.tax_id),
         :ok <- validate_justification(opts.justification),
         {:ok, model} <- model(opts),
         :ok <- reject_discontinued_void(opts.uf),
         {:ok, url} <- Endpoints.url(opts.uf, opts.environment, :nfe_inutilizacao, model),
         {:ok, uf_code} <- Endpoints.uf_code(opts.uf),
         message = Events.void_numbers(void_opts(opts, uf_code)),
         {:ok, signed} <- Signer.sign(message, opts.cert, "infInut", "inutNFe"),
         {:ok, envelope} <- Envelope.wrap(:nfe_inutilizacao, signed),
         {:ok, body} <- call(url, envelope, opts, :nfe_inutilizacao),
         {:ok, result} <- Result.parse(body) do
      {:ok, %{result | signed_xml: signed, xml: processed(Proc.void_proc(signed, body))}}
    end
  end

  # `Result.xml` is the processed document once SEFAZ accepted it, else `nil`.
  defp processed({:ok, xml}), do: xml
  defp processed({:error, _reason}), do: nil

  defp void_opts(opts, uf_code) do
    Map.merge(opts, %{
      uf_code: uf_code,
      tp_amb: Envelope.tp_amb(opts.environment),
      model: Map.get(opts, :model, 55)
    })
  end

  # Inutilização no longer applies to AC, BA and SP (NT 2023.002 v1.02, I01a).
  defp reject_discontinued_void(uf) do
    case String.upcase(to_string(uf)) do
      uf when uf in ["AC", "BA", "SP"] -> {:error, {:service_discontinued, uf}}
      _ -> :ok
    end
  end

  defp reject_an(uf, service) do
    case String.upcase(to_string(uf)) do
      "AN" -> {:error, {:unknown_endpoint, "AN", service}}
      _ -> :ok
    end
  end

  defp environment_matches_xml(_environment, xml) when not is_binary(xml),
    do: {:error, :invalid_xml}

  defp environment_matches_xml(environment, xml) do
    case Regex.run(@tp_amb, xml, capture: :all_but_first) do
      [tp] -> environment_matches_tp_amb(environment, tp)
      nil -> :ok
    end
  end

  defp environment_matches_tp_amb(:production, "1"), do: :ok
  defp environment_matches_tp_amb(:homologation, "2"), do: :ok
  defp environment_matches_tp_amb(_environment, _tp), do: {:error, :environment_mismatch}

  defp validate_ch_nfe(ch) when is_binary(ch) and byte_size(ch) == 44 do
    if String.match?(ch, ~r/^\d{44}$/), do: :ok, else: {:error, :invalid_ch_nfe}
  end

  defp validate_ch_nfe(_), do: {:error, :invalid_ch_nfe}

  # TChNFe of the event schemas: the issuer segment may carry an alphanumeric CNPJ.
  defp validate_rtc_ch_nfe(ch) when is_binary(ch) and byte_size(ch) == 44 do
    if String.match?(ch, ~r/\A\d{6}[0-9A-Z]{12}\d{26}\z/),
      do: :ok,
      else: {:error, :invalid_ch_nfe}
  end

  defp validate_rtc_ch_nfe(_), do: {:error, :invalid_ch_nfe}

  defp validate_tax_id(id) when is_binary(id) and byte_size(id) == 11 do
    if String.match?(id, ~r/^\d{11}$/), do: :ok, else: {:error, :invalid_tax_id}
  end

  defp validate_tax_id(id) when is_binary(id) and byte_size(id) == 14 do
    if String.match?(id, ~r/^[A-Z0-9]{12}\d{2}$/), do: :ok, else: {:error, :invalid_tax_id}
  end

  defp validate_tax_id(_), do: {:error, :invalid_tax_id}

  defp validate_justification(text) when is_binary(text) do
    if String.length(text) >= @justification_min,
      do: :ok,
      else: {:error, :justification_too_short}
  end

  defp validate_justification(_), do: {:error, :justification_too_short}

  defp dist_cursor(opts) do
    cond do
      Map.has_key?(opts, :ult_nsu) -> {:ok, {:ult_nsu, opts.ult_nsu}}
      Map.has_key?(opts, :nsu) -> {:ok, {:nsu, opts.nsu}}
      Map.has_key?(opts, :ch_nfe) -> chave_cursor(opts.ch_nfe)
      true -> {:error, {:missing_keys, [:ult_nsu]}}
    end
  end

  defp chave_cursor(ch_nfe) do
    with :ok <- validate_ch_nfe(ch_nfe), do: {:ok, {:ch_nfe, ch_nfe}}
  end
end
