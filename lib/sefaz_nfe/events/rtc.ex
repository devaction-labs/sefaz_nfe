defmodule SefazNfe.Events.RTC do
  @moduledoc """
  The NF-e events of the consumption-tax reform (NT 2026.011), as data.

  Every RTC event has the same envelope (`evento/infEvento`, the one the MOC
  fixes for all events) and the same head of `detEvento`: `descEvento`,
  `cOrgaoAutor`, `tpAutor` (all but 110001) and `verAplic`. What follows is
  specific to the event. This module knows the common part for every event
  whose XSD ships in `priv/schemas/nfe_events_1.00`: the registry below is read
  from those schemas when the library is compiled, so shipping the next event is
  adding its `e<code>_v1.00.xsd` there, not writing code.

  The specific part is described by the caller as an ordered list of nodes, in
  the order of the XSD, with the XSD's element names:

      [{"indAceitacao", "1"}]                          # <indAceitacao>1</indAceitacao>
      [{"gCreditoCBS", %{"nItem" => "1"},              # <gCreditoCBS nItem="1">
        [{"vCredCBS", "10.00"}]}]                      #   <vCredCBS>10.00</vCredCBS></gCreditoCBS>
      [{"gConsumo", [{"nItem", "1"}, ...]}]            # an element with children

  Values are text, integers or `Decimal`s, written as given: nothing is
  rounded or reformatted (AD-025). Element order and facets are the XSD's to
  check, and `validate/2` does so (`xmllint`) whenever schema validation is on.

  `SefazNfe.rtc_event/2` is the generic call; `SefazNfe.cbs_credit_for_returns/1`,
  `SefazNfe.debit_note_acceptance/1`, `SefazNfe.customs_presentation/1` and
  `SefazNfe.customs_clearance/1` are the four events of the first production
  batch (18/01/2027), built with this module.

  ## Where an event is authorized

  NT 2026.011 section 2.1: every event is authorized by the SVRS except 211122,
  which is authorized by the Ambiente Nacional (`cOrgao` 91). 110001, the
  cancellation of an event, follows the event it cancels (`tpEventoAut`): 211122
  goes to the Ambiente Nacional, any other to the SVRS (rules P23-20 and P23-30).
  """

  alias SefazNfe.Schema

  @schemas Path.join([__DIR__, "../../../priv/schemas/nfe_events_1.00"])
           |> Path.expand()

  @xsds Path.wildcard(Path.join(@schemas, "e[0-9][0-9][0-9][0-9][0-9][0-9]_v*.xsd"))
  for xsd <- @xsds, do: @external_resource(xsd)

  @nfe_ns "http://www.portalfiscal.inf.br/nfe"

  # NT 2026.011, 2.1 and 2.13: the one event the Ambiente Nacional authorizes.
  @an_events ["211122"]

  # Compile time: the registry is the shipped XSDs. `enumeration` is the list of
  # `enumeration value`s of the first `<xs:element name="...">` called `name`.
  enumeration = fn source, name ->
    case Regex.run(~r{<xs:element name="#{name}">.*?</xs:element>}s, source) do
      [element] ->
        ~r/enumeration value="([^"]*)"/ |> Regex.scan(element) |> Enum.map(&List.last/1)

      nil ->
        []
    end
  end

  @registry (for xsd <- @xsds, into: %{} do
               source = File.read!(xsd)
               file = Path.basename(xsd)
               [_, code] = Regex.run(~r/^e(\d{6})_/, file)

               {code,
                %{
                  code: code,
                  schema: file,
                  description: source |> enumeration.("descEvento") |> hd(),
                  tp_autor: Enum.find([enumeration.(source, "tpAutor")], &(&1 != [])),
                  version: "1.00"
                }}
             end)

  @type spec :: %{
          code: String.t(),
          schema: String.t(),
          description: String.t(),
          tp_autor: [String.t()] | nil,
          version: String.t()
        }

  @type node_ ::
          {String.t(), String.t() | integer() | Decimal.t() | [node_()]}
          | {String.t(), %{optional(String.t()) => String.t() | integer()}, term()}

  @doc "The event codes whose XSD ships with the package, sorted."
  @spec codes() :: [String.t()]
  def codes, do: @registry |> Map.keys() |> Enum.sort()

  @doc """
  What the schema of `code` fixes: `:description` (the `descEvento` the XSD
  enumerates, which SEFAZ compares verbatim), `:tp_autor` (the allowed `tpAutor`
  values, `nil` for 110001, which has none), `:schema` (file name under
  `priv/schemas/nfe_events_1.00`) and `:version`.
  """
  @spec fetch(String.t() | integer()) :: {:ok, spec()} | {:error, {:unknown_rtc_event, term()}}
  def fetch(code) when is_integer(code), do: code |> Integer.to_string() |> fetch()

  def fetch(code) do
    case Map.fetch(@registry, code) do
      {:ok, spec} -> {:ok, spec}
      :error -> {:error, {:unknown_rtc_event, code}}
    end
  end

  @doc """
  Which authorizer takes `code`: `:an` (Ambiente Nacional) or `:svrs`. For 110001
  it depends on the `tpEventoAut` in `detail`.
  """
  @spec authorizer(String.t(), [node_()]) :: :an | :svrs
  def authorizer("110001", detail) do
    case aut_event(detail) do
      code when is_binary(code) -> authorizer(code, [])
      nil -> :svrs
    end
  end

  def authorizer(code, _detail) when code in @an_events, do: :an
  def authorizer(_code, _detail), do: :svrs

  # The `tpEventoAut` of a node list (either node form), as text; `nil` when absent
  # or not text. Never raises: validation of the detail reports what is malformed.
  defp aut_event(detail) when is_list(detail) do
    Enum.find_value(detail, fn
      {"tpEventoAut", value} -> aut_text(value)
      {"tpEventoAut", attrs, value} when is_map(attrs) -> aut_text(value)
      _ -> nil
    end)
  end

  defp aut_event(_detail), do: nil

  defp aut_text(value) when is_binary(value), do: value
  defp aut_text(value) when is_integer(value), do: Integer.to_string(value)
  defp aut_text(_value), do: nil

  @doc """
  Checks `tp_autor` against what the schema of `spec` allows and returns it as
  text: `{:ok, nil}` for an event with no `tpAutor`.
  """
  @spec tp_autor(spec(), term()) :: {:ok, String.t() | nil} | {:error, term()}
  def tp_autor(%{tp_autor: nil}, _value), do: {:ok, nil}

  def tp_autor(%{tp_autor: _allowed}, value) when value in [nil, ""],
    do: {:error, {:missing_keys, [:tp_autor]}}

  def tp_autor(%{tp_autor: allowed}, value) do
    text = to_string(value)
    if text in allowed, do: {:ok, text}, else: {:error, {:invalid_tp_autor, value, allowed}}
  end

  @doc """
  Writes the specific part of `detEvento` from the node list described in the
  moduledoc. Tag and attribute names must be XML names, so a caller's value can
  never inject markup; text is escaped.
  """
  @spec detail_xml(term()) :: {:ok, binary()} | {:error, {:invalid_detail, term()}}
  def detail_xml(nodes) when is_list(nodes) do
    {:ok, nodes |> Enum.map(&node_xml/1) |> IO.iodata_to_binary()}
  catch
    {:invalid_detail, _} = reason -> {:error, reason}
  end

  def detail_xml(other), do: {:error, {:invalid_detail, other}}

  defp node_xml({tag, content}), do: node_xml({tag, %{}, content})

  defp node_xml({tag, attrs, content}) when is_binary(tag) and is_map(attrs) do
    name!(tag)

    attributes =
      for {name, value} <- Enum.sort(attrs) do
        [" ", name!(name), ~s(="), escape_attr(text!(value)), ~s(")]
      end

    body =
      case content do
        children when is_list(children) -> Enum.map(children, &node_xml/1)
        value -> escape(text!(value))
      end

    ["<", tag, attributes, ">", body, "</", tag, ">"]
  end

  defp node_xml(other), do: throw({:invalid_detail, other})

  defp name!(name) when is_binary(name) do
    if Regex.match?(~r/\A[A-Za-z][A-Za-z0-9]*\z/, name),
      do: name,
      else: throw({:invalid_detail, name})
  end

  defp name!(name), do: throw({:invalid_detail, name})

  defp text!(value) when is_binary(value), do: value
  defp text!(value) when is_integer(value), do: Integer.to_string(value)
  defp text!(%{__struct__: Decimal} = value), do: Decimal.to_string(value, :normal)
  defp text!(value), do: throw({:invalid_detail, value})

  defp escape_attr(text), do: text |> escape() |> String.replace("\"", "&quot;")

  defp escape(text) do
    text
    |> String.replace("&", "&amp;")
    |> String.replace("<", "&lt;")
    |> String.replace(">", "&gt;")
  end

  @doc """
  The `detEvento` element of an `evento` (or of any XML that has one), as its own
  document: the namespace the schemas expect is declared on it.
  """
  @spec det_evento(binary()) :: {:ok, binary()} | :error
  def det_evento(xml) do
    case Regex.run(~r{<detEvento\b([^>]*)>(.*)</detEvento>}s, xml) do
      [_, attributes, content] ->
        {:ok, ~s(<detEvento xmlns="#{@nfe_ns}"#{attributes}>#{content}</detEvento>)}

      nil ->
        :error
    end
  end

  @doc """
  Validates the `detEvento` of `event_xml` against the bundled schema of `code`
  (`SefazNfe.Schema.validate/2`): `:ok` when validation is off, `{:error,
  {:schema, [line, ...]}}` when `xmllint` finds a violation.
  """
  @spec validate(String.t(), binary()) :: :ok | {:error, term()}
  def validate(code, event_xml) do
    with {:ok, spec} <- fetch(code),
         {:ok, det} <- det_evento(event_xml) do
      Schema.validate(det, spec.schema)
    else
      :error -> {:error, {:schema, :no_det_evento}}
      {:error, _} = error -> error
    end
  end
end
