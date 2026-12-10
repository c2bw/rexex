defmodule RexEx.Schema.Validator do
  @moduledoc false

  alias RexEx.Error

  @types ~w(object array string integer number boolean null)
  @metadata ~w(description title examples default $schema)
  @keywords ~w(type properties required additionalProperties items enum const
               minimum maximum exclusiveMinimum exclusiveMaximum minLength maxLength
               minItems maxItems $defs $ref)
  @max_depth 48

  def check(schema) do
    case supported(schema, schema, 0) do
      :ok -> :ok
      {:error, reason} -> Error.result(:incompatible_schema, reason)
    end
  end

  def validate(schema, input) do
    with :ok <- check(schema) do
      case evaluate(schema, input, schema, [], 0) do
        :ok ->
          :ok

        {:error, path, reason} ->
          Error.result(:invalid_payload, %{path: Enum.reverse(path), reason: reason})
      end
    end
  end

  defp supported(_schema, _root, depth) when depth > @max_depth, do: {:error, :schema_depth}

  defp supported(schema, root, depth) when is_map(schema) do
    Enum.reduce_while(schema, :ok, fn {key, value}, :ok ->
      case keyword(key, value, root, depth) do
        :ok -> {:cont, :ok}
        {:error, _reason} = error -> {:halt, error}
      end
    end)
  end

  defp supported(_schema, _root, _depth), do: {:error, :invalid_schema_node}

  defp keyword(key, _value, _root, _depth) when key in @metadata, do: :ok

  defp keyword(key, value, root, depth) when key in ["properties", "$defs"] and is_map(value) do
    Enum.reduce_while(value, :ok, fn {_name, child}, :ok ->
      case supported(child, root, depth + 1) do
        :ok -> {:cont, :ok}
        {:error, _reason} = error -> {:halt, error}
      end
    end)
  end

  defp keyword("type", type, _root, _depth) do
    types = List.wrap(type)
    if types != [] and Enum.all?(types, &(&1 in @types)), do: :ok, else: {:error, :invalid_type}
  end

  defp keyword("required", fields, _root, _depth) when is_list(fields) do
    if Enum.all?(fields, &is_binary/1), do: :ok, else: {:error, :invalid_required}
  end

  defp keyword("additionalProperties", value, _root, _depth) when is_boolean(value), do: :ok

  defp keyword(key, child, root, depth) when key in ["items", "additionalProperties"],
    do: supported(child, root, depth + 1)

  defp keyword("$ref", ref, root, _depth) do
    case reference(root, ref) do
      %{} -> :ok
      _unknown -> {:error, :unresolved_local_reference}
    end
  end

  defp keyword("enum", list, _root, _depth) when is_list(list) and list != [], do: :ok
  defp keyword("const", _value, _root, _depth), do: :ok

  defp keyword(key, value, _root, _depth)
       when key in ~w(minimum maximum exclusiveMinimum exclusiveMaximum) and is_number(value),
       do: :ok

  defp keyword(key, value, _root, _depth)
       when key in ~w(minLength maxLength minItems maxItems) and is_integer(value) and value >= 0,
       do: :ok

  defp keyword(key, _value, _root, _depth) when key not in @keywords,
    do: {:error, {:unsupported_keyword, key}}

  defp keyword(key, _value, _root, _depth), do: {:error, {:invalid_keyword, key}}

  defp evaluate(_schema, _value, _root, path, depth) when depth > @max_depth,
    do: {:error, path, :validation_depth}

  defp evaluate(schema, value, root, path, depth) do
    with :ok <- validate_reference(schema["$ref"], value, root, path, depth),
         :ok <- assertions(schema, value, path) do
      case value do
        %{} -> object(schema, value, root, path, depth)
        list when is_list(list) -> array(schema, list, root, path, depth)
        _scalar -> :ok
      end
    end
  end

  defp validate_reference(nil, _value, _root, _path, _depth), do: :ok

  defp validate_reference(ref, value, root, path, depth),
    do: evaluate(reference(root, ref), value, root, path, depth + 1)

  defp assertions(schema, value, path) do
    Enum.reduce_while(schema, :ok, fn {key, constraint}, :ok ->
      if valid?(key, constraint, value), do: {:cont, :ok}, else: {:halt, {:error, path, key}}
    end)
  end

  defp valid?("type", types, value), do: Enum.any?(List.wrap(types), &type?(&1, value))
  defp valid?("enum", choices, value), do: Enum.any?(choices, &(&1 == value))
  defp valid?("const", expected, value), do: expected == value
  defp valid?("minimum", bound, value) when is_number(value), do: value >= bound
  defp valid?("maximum", bound, value) when is_number(value), do: value <= bound
  defp valid?("exclusiveMinimum", bound, value) when is_number(value), do: value > bound
  defp valid?("exclusiveMaximum", bound, value) when is_number(value), do: value < bound

  defp valid?("minLength", bound, value) when is_binary(value),
    do: String.valid?(value) and unicode_count(value) >= bound

  defp valid?("maxLength", bound, value) when is_binary(value),
    do: String.valid?(value) and unicode_count(value) <= bound

  defp valid?("minItems", bound, value) when is_list(value), do: length(value) >= bound
  defp valid?("maxItems", bound, value) when is_list(value), do: length(value) <= bound
  defp valid?(_key, _constraint, _value), do: true

  defp type?("object", value), do: is_map(value) and not is_struct(value)
  defp type?("array", value), do: is_list(value)
  defp type?("string", value), do: is_binary(value) and String.valid?(value)
  defp type?("integer", value), do: is_integer(value)
  defp type?("number", value), do: is_number(value)
  defp type?("boolean", value), do: is_boolean(value)
  defp type?("null", value), do: is_nil(value)

  defp unicode_count(value), do: value |> :unicode.characters_to_list() |> length()

  defp object(schema, value, root, path, depth) do
    case Enum.find(schema["required"] || [], &(not Map.has_key?(value, &1))) do
      nil ->
        Enum.reduce_while(value, :ok, fn {key, field}, :ok ->
          result =
            case Map.get(
                   schema["properties"] || %{},
                   key,
                   Map.get(schema, "additionalProperties", true)
                 ) do
              true -> :ok
              false -> {:error, [key | path], :additional_property}
              child -> evaluate(child, field, root, [key | path], depth + 1)
            end

          continue(result)
        end)

      missing ->
        {:error, [missing | path], :required}
    end
  end

  defp array(%{"items" => child}, values, root, path, depth) do
    values
    |> Enum.with_index()
    |> Enum.reduce_while(:ok, fn {element, index}, :ok ->
      continue(evaluate(child, element, root, [index | path], depth + 1))
    end)
  end

  defp array(_schema, _values, _root, _path, _depth), do: :ok

  defp continue(:ok), do: {:cont, :ok}
  defp continue(error), do: {:halt, error}

  defp reference(root, "#"), do: root

  defp reference(root, "#/" <> path) when byte_size(path) <= 512 do
    path
    |> String.split("/")
    |> Enum.reduce(root, fn fragment, node ->
      key = fragment |> String.replace("~1", "/") |> String.replace("~0", "~")
      if is_map(node), do: Map.get(node, key)
    end)
  end

  defp reference(_root, _external), do: nil
end
