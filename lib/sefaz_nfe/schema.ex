defmodule SefazNfe.Schema do
  @moduledoc """
  Optional XSD validation against the official NF-e, CT-e and MDF-e schemas.

  Catching a malformed document locally is worth a round trip: SEFAZ answers
  `cStat` 225 with no indication of which element is wrong, while the validator
  names it. It is optional because schemas change with every Nota Técnica, and
  a library that hard-failed on last quarter's XSD would block the very
  documents a reforma update requires.

  ## Configuration

  Off unless a schema directory is configured:

      config :sefaz_nfe, :schemas, "/etc/sefaz/schemas"

  Point it at an unpacked *Pacote de Liberação* from the portal — the directory
  holding `nfe_v4.00.xsd` and its imports. The package vendors none: the zip is
  megabytes, is owned by the RFB, and is versioned by NT rather than by this
  library (AD-004).

  ## CT-e 4.00, MDF-e 3.00 and NF-e events (bundled)

  The CT-e, MDF-e and NF-e event schemas ship with the package, under `priv/schemas`, so a
  host does not have to unpack anything for them:

    * `cte_4.00`: *Pacote de Liberação* `PL_CTe_400_NT2026.005 RTC SN_1.00`
      (CT-e portal, `dfe-portal.svrs.rs.gov.br/Cte/Documentos`): `cte_v4.00.xsd`,
      `cteOS_v4.00.xsd`, `cteSimp_v4.00.xsd`, `eventoCTe_v4.00.xsd` and the rest;
    * `mdfe_3.00`: `PL_MDFe_300b_NT012025_1.04` (`dfe-portal.svrs.rs.gov.br/Mdfe/Documentos`):
      `mdfe_v3.00.xsd`, `eventoMDFe_v3.00.xsd` and the rest;
    * `nfe_events_1.00`: the `detEvento` schemas of the NF-e RTC events (NT 2026.011),
      from `PL_010i_v1.02/Evento` (`e211122_v1.00.xsd`, `e211134_v1.00.xsd`,
      `e412150_v1.00.xsd`, ... and `tiposBasico_v1.03.xsd`), plus `e110300` and `e412140`
      from `PL_010h_v1.03/Evento` (they compile against the 010i `tiposBasico`). The
      portal ships no envelope schema in that package, so the validated document is
      the `detEvento` element (`SefazNfe.Events.RTC.validate/2`).

  `validate/2` picks them by file name (`bundled?/1`), so the same call that
  validates an NF-e validates a CT-e:

      Schema.validate(cte_xml, "cte_v4.00.xsd")
      Schema.validate(event_xml, "eventoCTe_v4.00.xsd")
      Schema.validate(mdfe_xml, "mdfe_v3.00.xsd")

  Validation stays off until `:schemas` is configured. To validate only the
  bundled CT-e and MDF-e schemas, with no NF-e directory, configure `:bundled`:

      config :sefaz_nfe, :schemas, :bundled

  In that mode a schema the package does not ship (the NF-e's) is not checked
  and returns `:ok`. `SefazNfe.CTe.authorize/1` and `SefazNfe.MDFe.authorize/1`
  validate the document they are about to send whenever validation is enabled.
  `validate_bundled/2` validates regardless of configuration.

  The bundled schemas are checked with `xmllint` (libxml2), which must be on the
  `PATH`: `:xmerl_xsd` cannot compile the CT-e package (it leaves the RTC
  simple types derived from `TStringRTC` unresolved) and refuses a signed
  document (`Reference URI="#CTe..."` is not an `anyURI` to it). `xmllint`
  accepts both, so the signed document, `infCTeSupl` included, is what is
  validated. Without `xmllint` the result is `{:error, {:schema, :xmllint_not_found}}`.
  An invalid document is `{:error, {:schema, [line, ...]}}`, one line of
  `xmllint` output per violation.

  ## Cost

  The schema is compiled on every call. Caching the compiled state looks
  obvious and is wrong: an `:xmerl_xsd` state references ETS tables that
  validation releases, so a cached state validates the first document and then
  reports every later one as "element not in schema". Compiling costs
  milliseconds, and validation is opt-in anyway.
  """

  @type reason :: {:schema, term()}

  @bundled_dirs ["cte_4.00", "mdfe_3.00", "nfe_events_1.00"]

  # Entry points by file name. Each directory also holds the pieces they
  # include, which are not entry points and are not listed.
  @bundled for dir <- @bundled_dirs,
               path <- Path.wildcard(Path.join([__DIR__, "../../priv/schemas", dir, "*.xsd"])),
               name = Path.basename(path),
               not String.starts_with?(name, ["xmldsig", "tipos", "DFeTipos"]),
               not String.contains?(name, "TiposBasico"),
               into: %{},
               do: {name, dir}

  for dir <- @bundled_dirs,
      path <- Path.wildcard(Path.join([__DIR__, "../../priv/schemas", dir, "*.xsd"])) do
    @external_resource path
  end

  @doc """
  Validates `xml` against `schema` — a file name inside the configured
  directory, such as `nfe_v4.00.xsd`.

  Returns `:ok` when validation is off, so a caller can wire this in
  unconditionally and let configuration decide.
  """
  @spec validate(String.t(), String.t()) :: :ok | {:error, reason()}
  def validate(xml, schema) when is_binary(xml) and is_binary(schema) do
    case {Application.get_env(:sefaz_nfe, :schemas), bundled?(schema)} do
      {nil, _} -> :ok
      {_, true} -> validate_bundled(xml, schema)
      {:bundled, false} -> :ok
      {directory, false} -> validate(xml, schema, directory)
    end
  end

  @doc """
  Validates against a CT-e or MDF-e schema shipped with the package
  (`bundled?/1`), ignoring configuration. Needs `xmllint` on the `PATH`.
  """
  @spec validate_bundled(String.t(), String.t()) :: :ok | {:error, reason()}
  def validate_bundled(xml, schema) when is_binary(xml) and is_binary(schema) do
    case Map.fetch(@bundled, schema) do
      {:ok, dir} ->
        xmllint(xml, Path.join([Application.app_dir(:sefaz_nfe, "priv/schemas"), dir, schema]))

      :error ->
        {:error, {:schema, {:not_bundled, schema}}}
    end
  end

  @doc "Whether `schema` is one of the CT-e or MDF-e schemas the package ships."
  @spec bundled?(String.t()) :: boolean()
  def bundled?(schema), do: Map.has_key?(@bundled, schema)

  @doc "The bundled schema file names, sorted."
  @spec bundled() :: [String.t()]
  def bundled, do: @bundled |> Map.keys() |> Enum.sort()

  @doc "Validates against an explicit schema directory, ignoring configuration."
  @spec validate(String.t(), String.t(), String.t()) :: :ok | {:error, reason()}
  def validate(xml, schema, directory) do
    with {:ok, document} <- SefazNfe.XML.parse(xml),
         {:ok, state} <- schema_state(schema, directory) do
      check(document, state)
    end
  end

  @doc "Whether validation is configured."
  @spec enabled?() :: boolean()
  def enabled?, do: not is_nil(Application.get_env(:sefaz_nfe, :schemas))

  # A failure is {:error, reasons}; a success is {validated_element, state}.
  # Matching the error shape first matters: a guard testing elem/2 on the atom
  # :error only fails the guard, and the success clause would then accept every
  # invalid document.
  defp check(document, state) do
    case :xmerl_xsd.validate(document, state) do
      {:error, reasons} -> {:error, {:schema, reasons}}
      {_validated, _state} -> :ok
    end
  rescue
    error -> {:error, {:schema, Exception.message(error)}}
  catch
    :exit, reason -> {:error, {:schema, reason}}
  end

  # The schema is compiled per call and deliberately not cached. An
  # :xmerl_xsd state references ETS tables that validation releases, so a state
  # kept in :persistent_term validates once and then reports every document as
  # "element not in schema" — a validator that silently stops validating.
  defp schema_state(schema, directory) do
    directory = Path.expand(directory)
    path = Path.join(directory, schema)

    # xsdbase is what lets a schema resolve its own imports, which the NF-e
    # package splits across a dozen files.
    case :xmerl_xsd.process_schema(String.to_charlist(path),
           xsdbase: String.to_charlist(directory)
         ) do
      {:ok, state} -> {:ok, state}
      {:error, reason} -> {:error, {:schema, {:unreadable, path, reason}}}
    end
  rescue
    error -> {:error, {:schema, {:unreadable, schema, Exception.message(error)}}}
  end

  defp xmllint(xml, xsd) do
    case System.find_executable("xmllint") do
      nil -> {:error, {:schema, :xmllint_not_found}}
      exe -> run_xmllint(exe, xml, xsd)
    end
  end

  defp run_xmllint(exe, xml, xsd) do
    file = Path.join(System.tmp_dir!(), "sefaz_nfe_#{System.unique_integer([:positive])}.xml")
    File.write!(file, xml)

    try do
      case System.cmd(exe, ["--noout", "--schema", xsd, file], stderr_to_stdout: true) do
        {_output, 0} -> :ok
        {output, _status} -> {:error, {:schema, violations(output, file)}}
      end
    after
      File.rm(file)
    end
  end

  defp violations(output, file) do
    output
    |> String.split("\n", trim: true)
    |> Enum.map(&String.replace(&1, file, "document"))
    |> Enum.reject(&String.ends_with?(&1, "fails to validate"))
  end
end
