defmodule Ch.ExternalTable do
  @moduledoc """
  A temporary table sent along with a query as
  [external data](https://clickhouse.com/docs/engines/table-engines/special/external-data).

  External tables are useful when a query needs a large set of values, for example
  filtering by hundreds of thousands or millions of ids. Such sets are too big for
  query parameters: URL parameters are limited by the maximum URL length and each
  `multipart: true` parameter is limited by the maximum size of a form field.

  Pass external tables as query parameters (referenced with `{name:Identifier}` or
  `{$0:Identifier}`). ClickHouse makes each table available under its name for the
  duration of that one query only:

      ids = Ch.ExternalTable.values(:ids, "UInt64", [1, 2, 3])

      Ch.query!(
        pool,
        "SELECT count() FROM events WHERE user_id IN {ids:Identifier} AND site_id = {site_id:UInt64}",
        %{"ids" => ids, "site_id" => 1}
      )

  For multiple columns, pass a list of `{column, type}` pairs and rows of values:

      users = Ch.ExternalTable.new(:users, [id: "UInt64", name: "String"], [[1, "ann"], [2, "bob"]])

      Ch.query!(
        pool,
        "SELECT u.name FROM {users:Identifier} AS u ORDER BY u.id",
        %{"users" => users}
      )

  External tables are sent as files in a `multipart/form-data` request body, so sending
  any external table implies `multipart: true` (and raises `ArgumentError` with
  `multipart: false`). Query parameters are sent in the same body and keep working as usual.

  The request body can't hold both external tables and INSERT data. To insert the rows of
  an external table, use `INSERT INTO table SELECT ... FROM {ext:Identifier}`.

  > #### Name collisions {: .warning}
  >
  > An external table hides any real table with the same name in the current database,
  > without an error. Pick names that don't collide with tables the query reads,
  > or qualify real tables with their database name.
  """

  alias Ch.RowBinary

  @enforce_keys [:name, :structure, :format, :data]
  defstruct [:name, :structure, :format, :data]

  @typedoc """
  An external table, built with `new/3`, `values/3`, or `raw/4`.
  """
  @opaque t :: %__MODULE__{
            name: String.t(),
            structure: String.t(),
            format: String.t(),
            data: iodata
          }

  @typep column_type :: String.t() | atom | tuple
  @typep columns :: [{atom | String.t(), column_type}, ...]

  @doc """
  Builds an external table from rows, encoded with `Ch.RowBinary`.

  `columns` is a non-empty keyword list (or list of `{name, type}` tuples) of column names
  and ClickHouse types, e.g. `[id: "UInt64", name: "String"]`. The types are the same as
  the ones accepted by `Ch.RowBinary.encode_rows/2`.

  `rows` is a list of rows, where each row is a list of column values in the order of
  `columns`. The data is encoded right away.

  ## Examples

      Ch.ExternalTable.new(:users, [id: "UInt64", name: "String"], [[1, "ann"], [2, "bob"]])

  """
  @spec new(atom | String.t(), columns, [[term]]) :: t
  def new(name, [_ | _] = columns, rows) when is_list(rows) do
    name = validate_name!(name)
    structure = Enum.map_join(columns, ", ", &column_definition/1)
    types = Enum.map(columns, fn {_name, type} -> type end)
    data = RowBinary.encode_rows(rows, types)
    %__MODULE__{name: name, structure: structure, format: "RowBinary", data: data}
  end

  def new(_name, [], rows) when is_list(rows) do
    raise ArgumentError, "external table must have at least one column"
  end

  @doc """
  Builds a single-column external table from a flat list of values, encoded with
  `Ch.RowBinary`.

  Values are stored in column `_1`. The type is the same as the ones accepted by
  `Ch.RowBinary.encode_rows/2`. The data is encoded right away.

  ## Examples

      Ch.ExternalTable.values(:ids, "UInt64", [1, 2, 3])

  """
  @spec values(atom | String.t(), column_type, [term]) :: t
  def values(name, type, values)
      when (is_binary(type) or (is_atom(type) and type not in [nil, true, false]) or
              is_tuple(type)) and
             is_list(values) do
    name = validate_name!(name)
    structure = IO.iodata_to_binary(column_definition({:_1, type}))
    [enc_type] = RowBinary.encoding_types([type])
    data = encode_column(values, enc_type)
    %__MODULE__{name: name, structure: structure, format: "RowBinary", data: data}
  end

  @doc """
  Builds an external table from data that is already encoded in any
  [ClickHouse input format](https://clickhouse.com/docs/interfaces/formats).

  `structure` is the table structure as ClickHouse column definitions, e.g.
  `"id UInt64, name String"`, and `format` is the format of `data`, e.g. `"CSV"`,
  `"TabSeparated"`, `"RowBinary"`, or `"Parquet"`.

  `data` is the encoded data as `t:iodata/0`.

  ## Examples

      Ch.ExternalTable.raw(:ids, "id UInt64", "CSV", "1\\n2\\n3\\n")

      Ch.ExternalTable.raw(:ids, "id UInt64", "CSV", File.read!("ids.csv"))

  """
  @spec raw(atom | String.t(), String.t(), String.t(), iodata) :: t
  def raw(name, structure, format, data)
      when is_binary(structure) and is_binary(format) and (is_binary(data) or is_list(data)) do
    %__MODULE__{name: validate_name!(name), structure: structure, format: format, data: data}
  end

  @doc """
  Returns the table name of an external table.
  """
  @spec name(t) :: String.t()
  def name(%__MODULE__{name: name}), do: name

  @doc """
  Returns the table name of an external table, or `:error` for other terms.
  """
  @spec fetch_name(term) :: {:ok, String.t()} | :error
  def fetch_name(%__MODULE__{name: name}), do: {:ok, name}
  def fetch_name(_other), do: :error

  @doc false
  @spec query_params(t) :: [{String.t(), String.t()}]
  def query_params(%__MODULE__{name: name, structure: structure, format: format}) do
    [{name <> "_structure", structure}, {name <> "_format", format}]
  end

  # The filename is what makes ClickHouse treat a part as a table rather than a parameter.
  @doc false
  @spec multipart_part(t, iodata) :: iodata
  def multipart_part(%__MODULE__{name: name, data: data}, boundary) do
    [
      boundary,
      "content-disposition: form-data; name=\"",
      name,
      "\"; filename=\"",
      name,
      "\"\r\n\r\n",
      data,
      "\r\n"
    ]
  end

  defp encode_column([value | rest], type) do
    [RowBinary.encode(type, value) | encode_column(rest, type)]
  end

  defp encode_column([] = done, _type), do: done

  defp column_definition({name, type})
       when (is_atom(name) and name not in [nil, true, false]) or
              (is_binary(name) and byte_size(name) > 0) do
    type = encode_column_type(type)
    escaped = String.replace(to_string(name), ["\\", "`"], &("\\" <> &1))
    [?`, escaped, "` ", type]
  end

  defp column_definition(other) do
    raise ArgumentError,
          "expected column to be a {name, type} tuple with a non-empty column name, " <>
            "got: #{inspect(other)}"
  end

  defp encode_column_type(type) when is_binary(type), do: type
  defp encode_column_type(:binary), do: "String"
  defp encode_column_type(type), do: Ch.Types.encode(type)

  # The name is used in the `content-disposition` header of the multipart body
  # and in the `<name>_structure` and `<name>_format` URL parameters.
  defp validate_name!(name) when is_atom(name) and name not in [nil, true, false] do
    validate_name!(Atom.to_string(name))
  end

  defp validate_name!(name) when is_binary(name) do
    if name =~ ~r/\A[a-zA-Z_][a-zA-Z0-9_]*\z/, do: name, else: invalid_name!(name)
  end

  defp validate_name!(name), do: invalid_name!(name)

  defp invalid_name!(name) do
    raise ArgumentError,
          "external table name must be an atom or a string that starts with a letter or " <>
            "an underscore and contains only letters, digits, and underscores, got: #{inspect(name)}"
  end

  defimpl Inspect do
    import Inspect.Algebra

    def inspect(%Ch.ExternalTable{name: name, structure: structure, format: format}, opts) do
      concat([
        "#Ch.ExternalTable<",
        to_doc(name, opts),
        ", ",
        to_doc(structure, opts),
        ", format: ",
        to_doc(format, opts),
        ">"
      ])
    end
  end
end
