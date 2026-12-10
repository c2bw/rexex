defmodule RexEx.Layers do
  @moduledoc "Creates and manages Rex floating layers in a session's windows."

  import RexEx.Domain, only: [id: 1]
  alias RexEx.{Domain, Error, Generated, Layout, Target}

  @type bounds :: {number(), number(), number(), number()}
  @type created :: %{id: String.t(), blocks: [Target.t()], revision: non_neg_integer()}
  @type result :: {:ok, non_neg_integer()} | {:error, Error.t()}

  @doc """
  Creates a floating layer and its blocks in the active window or `:window_id`.
  Bounds are fractions of the window as `{x, y, width, height}` with positive
  dimensions. Accepts optional `:focus` and `:idempotency_key`.
  """
  @spec create(RexEx.client(), String.t(), bounds(), Layout.t(), keyword()) ::
          {:ok, created()} | {:error, Error.t()}
  def create(client, sid, bounds, layout, opts \\ []) do
    with {:ok, rectangle} <- rectangle(bounds),
         {:ok, args} <-
           Domain.params(opts, %{
             window_id: &id/1,
             focus: &is_boolean/1,
             idempotency_key: &Domain.string/1
           }),
         true <- id(sid) and Domain.object(layout) do
      args = Map.merge(args, %{"session_id" => sid, "bounds" => rectangle, "layout" => layout})

      case Generated.reviewed_meta(client, "session.new_layer", args) do
        {:ok, %{payload: %{"layer_id" => lid, "block_ids" => ids, "revision" => revision}} = meta}
        when id(lid) and is_integer(revision) and revision >= 0 and is_list(ids) ->
          if Enum.all?(ids, &id/1) do
            scope = Target.scope(client, meta)

            {:ok,
             %{
               id: lid,
               revision: revision,
               blocks: Enum.map(ids, &%Target{session_id: sid, block_id: &1, scope: scope})
             }}
          else
            Domain.invalid_response()
          end

        {:ok, _invalid} ->
          Domain.invalid_response()

        {:error, _error} = error ->
          error
      end
    else
      false -> Error.result(:invalid_layer)
      {:error, _error} = error -> error
    end
  end

  @doc "Closes a layer and its blocks."
  @spec close(RexEx.client(), String.t(), String.t()) :: result()
  def close(client, sid, lid), do: change(client, sid, lid, "session.close_layer", %{})

  @doc "Changes a floating layer's bounds."
  @spec resize(RexEx.client(), String.t(), String.t(), bounds()) :: result()
  def resize(client, sid, lid, bounds) do
    with {:ok, rectangle} <- rectangle(bounds),
         do: change(client, sid, lid, "session.resize_layer", %{"bounds" => rectangle})
  end

  @doc "Raises the floating layer. Pass a relative layer ID to place it just above that layer."
  @spec raise_layer(RexEx.client(), String.t(), String.t(), String.t() | nil) :: result()
  def raise_layer(client, sid, lid, relative \\ nil),
    do: change(client, sid, lid, "session.raise_layer", %{"relative_layer_id" => relative})

  @doc "Lowers the floating layer. Pass a relative layer ID to place it just below that layer."
  @spec lower_layer(RexEx.client(), String.t(), String.t(), String.t() | nil) :: result()
  def lower_layer(client, sid, lid, relative \\ nil),
    do: change(client, sid, lid, "session.lower_layer", %{"relative_layer_id" => relative})

  @doc "Minimizes or restores a layer. `:focus` is available when restoring a layer."
  @spec set_state(RexEx.client(), String.t(), String.t(), :normal | :minimized, keyword()) ::
          result()
  def set_state(client, sid, lid, mode, opts \\ []) do
    with true <- mode in [:normal, :minimized],
         {:ok, args} <- Domain.params(opts, %{focus: &is_boolean/1}),
         true <- mode == :normal or not Map.get(args, "focus", false) do
      change(
        client,
        sid,
        lid,
        "session.set_layer_state",
        Map.put(args, "state", Atom.to_string(mode))
      )
    else
      false -> Error.result(:invalid_layer_state)
      {:error, _error} = error -> error
    end
  end

  @doc "Moves a block into a new floating layer and returns its layer ID and session revision."
  @spec float(RexEx.client(), Target.t(), bounds()) ::
          {:ok, %{id: String.t(), revision: non_neg_integer()}} | {:error, Error.t()}
  def float(client, %Target{session_id: sid, block_id: bid} = target, bounds)
      when id(sid) and id(bid) do
    with {:ok, rectangle} <- rectangle(bounds) do
      args = %{"session_id" => sid, "block_id" => bid, "bounds" => rectangle}

      case Generated.reviewed(client, "session.float_block", args, target) do
        {:ok, %{"layer_id" => lid, "revision" => rev}}
        when id(lid) and is_integer(rev) and rev >= 0 ->
          {:ok, %{id: lid, revision: rev}}

        {:ok, _invalid} ->
          Domain.invalid_response()

        {:error, _error} = error ->
          error
      end
    end
  end

  def float(_client, _target, _bounds), do: Error.result(:invalid_target)

  defp change(client, sid, lid, method, args) when id(sid) and id(lid) do
    args = Map.merge(args, %{"session_id" => sid, "layer_id" => lid})
    Domain.revision(Generated.reviewed(client, method, args))
  end

  defp change(_client, _sid, _lid, _method, _args), do: Error.result(:invalid_layer)

  defp rectangle({x, y, width, height})
       when is_number(x) and is_number(y) and is_number(width) and width > 0 and
              is_number(height) and height > 0,
       do: {:ok, [x, y, width, height]}

  defp rectangle(_bounds), do: Error.result(:invalid_bounds)
end
