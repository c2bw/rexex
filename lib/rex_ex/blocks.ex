defmodule RexEx.Blocks do
  @moduledoc "Operations on a block identified by a session and block ID."

  import RexEx.Domain, only: [id: 1, ratio: 1]
  alias RexEx.{Domain, Error, Generated, Layout, Target}

  @typedoc "The targets created by a split and the original response metadata."
  @type split_result :: %{blocks: [Target.t()], data: map()}

  @doc """
  Splits beside the target and creates blocks from the layout. Choose
  `:horizontal` or `:vertical`. Options include `:side` (`:before` or
  `:after`, default `:after`), `:ratio`, `:focus`, and `:idempotency_key`.
  """
  @spec split(RexEx.client(), Target.t(), :horizontal | :vertical, Layout.t(), keyword()) ::
          {:ok, split_result()} | {:error, Error.t()}
  def split(client, target, direction, layout, opts \\ [])

  def split(
        client,
        %Target{session_id: session_id, block_id: anchor} = target,
        direction,
        layout,
        opts
      )
      when id(session_id) and id(anchor) and direction in [:horizontal, :vertical] and
             is_map(layout) do
    fields = %{
      side: &(&1 in [:before, :after]),
      ratio: &ratio(&1),
      focus: &is_boolean/1,
      idempotency_key: &Domain.string/1
    }

    with {:ok, scope_opts} <- Target.options(client, target),
         {:ok, params} <- Domain.params(opts, fields),
         side = Map.get(params, "side", :after),
         params =
           Map.merge(params, %{
             "anchor_id" => anchor,
             "direction" => Atom.to_string(direction),
             "side" => Atom.to_string(side),
             "layout" => layout
           }),
         {:ok, %{payload: result} = meta} <-
           Domain.attached(
             client,
             session_id,
             "session.new_split",
             params,
             Keyword.put(scope_opts, :mode, :meta)
           ) do
      split_result(session_id, result, Target.scope(client, meta))
    end
  end

  def split(_client, _target, _direction, _layout, _opts), do: Error.result(:invalid_split)

  @doc "Describes a block and verifies the returned block ID."
  @spec describe(RexEx.client(), Target.t()) :: {:ok, map()} | {:error, Error.t()}
  def describe(client, %Target{session_id: sid, block_id: bid} = target)
      when id(sid) and id(bid) do
    args = %{"session_id" => sid, "block_id" => bid}

    case Generated.reviewed(client, "session.describe_block", args, target) do
      {:ok, %{"block" => %{"block_id" => ^bid, "creator_name" => creator} = block}}
      when is_binary(creator) ->
        {:ok, block}

      {:ok, _invalid} ->
        Domain.invalid_response()

      {:error, _error} = error ->
        error
    end
  end

  def describe(_client, _target), do: Error.result(:invalid_target)

  @doc "Focuses the target and returns the new session revision."
  @spec focus(RexEx.client(), Target.t()) :: {:ok, non_neg_integer()} | {:error, Error.t()}
  def focus(client, target), do: operation(client, target, "session.focus_block")

  @doc """
  Closes the target and returns the new session revision.
  Pass `undoable: true` to allow reopening the closed pane via `RexEx.Clients.undo_close/1`.
  """
  @spec close(RexEx.client(), Target.t(), keyword()) ::
          {:ok, non_neg_integer()} | {:error, Error.t()}
  def close(client, target, opts \\ [])

  def close(client, %Target{session_id: session_id, block_id: block_id} = target, opts)
      when id(session_id) and id(block_id) do
    with {:ok, extra} <- Domain.params(opts, %{undoable: &is_boolean/1}),
         {:ok, call_opts} <- Target.options(client, target) do
      params = Map.put(extra, "block_id", block_id)

      Domain.attached(client, session_id, "block.close", params, call_opts)
      |> Domain.revision()
    end
  end

  def close(_client, _target, _opts), do: Error.result(:invalid_target)

  @doc "Resizes the split border between two targets in the same session."
  @spec resize(RexEx.client(), Target.t(), Target.t(), :horizontal | :vertical, number()) ::
          {:ok, non_neg_integer()} | {:error, Error.t()}
  def resize(
        client,
        %Target{session_id: session_id, block_id: before} = first,
        %Target{session_id: session_id, block_id: following} = second,
        direction,
        ratio
      )
      when id(session_id) and id(before) and id(following) and before != following and
             direction in [:horizontal, :vertical] and ratio(ratio) do
    params = %{
      "before_block_id" => before,
      "after_block_id" => following,
      "direction" => Atom.to_string(direction),
      "ratio" => ratio
    }

    with {:ok, [epoch: _epoch, deadline: deadline] = opts} <- Target.options(client, first),
         {:ok, other} <- Target.options(client, second, deadline),
         true <- opts == other do
      Domain.attached(client, session_id, "session.resize_pane", params, opts)
      |> Domain.revision()
    else
      false -> Error.result(:connection_changed)
      {:error, _error} = error -> error
    end
  end

  def resize(_client, _before, _following, _direction, _ratio), do: Error.result(:invalid_split)

  @doc "Calls a creator-qualified block method using its documented argument object."
  @spec call_method(RexEx.client(), Target.t(), String.t(), map()) ::
          {:ok, term()} | {:error, Error.t()}
  def call_method(
        client,
        %Target{session_id: session_id, block_id: block_id} = target,
        method,
        args
      )
      when id(session_id) and id(block_id) and id(method) and is_map(args) and not is_struct(args) do
    with {:ok, opts} <- Target.options(client, target) do
      Domain.attached(client, session_id, method, %{"block_id" => block_id, "args" => args}, opts)
    end
  end

  def call_method(_client, _target, _method, _args), do: Error.result(:invalid_block_method)

  @doc "Focuses the next pane in the active window. Pass false to stop at the edge."
  @spec focus_next(RexEx.client(), String.t(), boolean()) ::
          {:ok, non_neg_integer()} | {:error, Error.t()}
  def focus_next(client, session_id, wrap \\ true) do
    Generated.reviewed(client, "session.focus_next_pane", %{
      "session_id" => session_id,
      "wrap" => wrap
    })
    |> Domain.revision()
  end

  @doc "Sets the block's label. An empty label restores the server's default."
  @spec set_label(RexEx.client(), Target.t(), String.t()) ::
          {:ok, non_neg_integer()} | {:error, Error.t()}
  def set_label(client, %Target{session_id: sid, block_id: bid} = target, label) do
    Generated.reviewed(
      client,
      "session.set_block_label",
      %{
        "session_id" => sid,
        "block_id" => bid,
        "label" => label
      },
      target
    )
    |> Domain.revision()
  end

  def set_label(_client, _target, _label), do: Error.result(:invalid_target)

  @doc "Focuses the previous pane. Pass false to stop at the edge."
  @spec focus_previous(RexEx.client(), String.t(), boolean()) ::
          {:ok, non_neg_integer()} | {:error, Error.t()}
  def focus_previous(client, sid, wrap \\ true),
    do:
      Domain.revision(
        Generated.reviewed(client, "session.focus_previous_pane", %{
          "session_id" => sid,
          "wrap" => wrap
        })
      )

  @doc "Moves focus in the given direction, optionally wrapping at the edge."
  @spec focus_direction(RexEx.client(), String.t(), :left | :right | :up | :down, boolean()) ::
          {:ok, non_neg_integer()} | {:error, Error.t()}
  def focus_direction(client, sid, direction, wrap \\ false)

  def focus_direction(client, sid, direction, wrap)
      when direction in [:left, :right, :up, :down] do
    args = %{"session_id" => sid, "direction" => Atom.to_string(direction), "wrap" => wrap}
    Domain.revision(Generated.reviewed(client, "session.focus_direction", args))
  end

  def focus_direction(_client, _sid, _direction, _wrap), do: Error.result(:invalid_direction)

  @doc "Changes zoom for the target and returns its resulting zoom state and revision."
  @spec zoom(RexEx.client(), Target.t(), boolean()) ::
          {:ok, %{zoomed: boolean(), revision: non_neg_integer()}} | {:error, Error.t()}
  def zoom(client, %Target{session_id: sid, block_id: bid} = target, zoom)
      when id(sid) and id(bid) and is_boolean(zoom) do
    args = %{"session_id" => sid, "block_id" => bid, "zoom" => zoom}

    case Generated.reviewed(client, "session.zoom_block", args, target) do
      {:ok, %{"block_id" => ^bid, "zoomed" => zoomed, "revision" => rev}}
      when is_boolean(zoomed) and is_integer(rev) and rev >= 0 ->
        {:ok, %{zoomed: zoomed, revision: rev}}

      {:ok, _invalid} ->
        Domain.invalid_response()

      {:error, _error} = error ->
        error
    end
  end

  def zoom(_client, _target, _zoom), do: Error.result(:invalid_target)

  @doc "Removes the block from its layout and leaves it running in the session."
  @spec detach(RexEx.client(), Target.t()) :: {:ok, non_neg_integer()} | {:error, Error.t()}
  def detach(client, target), do: operation(client, target, "session.detach_block")

  @doc "Swaps two blocks in the same session and returns the session revision."
  @spec swap(RexEx.client(), Target.t(), Target.t()) ::
          {:ok, non_neg_integer()} | {:error, Error.t()}
  def swap(client, first, other),
    do:
      Domain.revision(
        pair_call(client, first, other, "session.swap_blocks", "other_block_id", %{})
      )

  @doc "Moves a block beside another block in the same session. Accepts `:side`, `:direction` and `:ratio`."
  @spec move(RexEx.client(), Target.t(), Target.t(), keyword()) ::
          {:ok, map()} | {:error, Error.t()}
  def move(client, target, anchor, opts \\ []) do
    with {:ok, args} <-
           Domain.params(opts, %{
             side: &(&1 in [:before, :after]),
             direction: &(&1 in [:horizontal, :vertical]),
             ratio: &ratio/1
           }) do
      args =
        Map.new(args, fn {key, value} ->
          {key, if(is_atom(value), do: Atom.to_string(value), else: value)}
        end)

      case pair_call(client, target, anchor, "session.move_block", "anchor_block_id", args) do
        {:ok, %{"created_split_id" => split, "revision" => rev} = result}
        when id(split) and is_integer(rev) and rev >= 0 ->
          {:ok, result}

        {:ok, _invalid} ->
          Domain.invalid_response()

        {:error, _error} = error ->
          error
      end
    end
  end

  @doc "Claims ownership of a specific block. `:request` waits its turn and `:take` can replace the owner."
  @spec claim(RexEx.client(), Target.t(), :request | :take) ::
          {:ok, String.t() | nil} | {:error, Error.t()}
  def claim(client, target, mode \\ :request)

  def claim(client, target, mode) when mode in [:request, :take],
    do: ownership(client, target, "session.own_block", %{"mode" => Atom.to_string(mode)})

  def claim(_client, _target, _mode), do: Error.result(:invalid_options)

  @doc "Gives up this client's ownership claim and returns the resulting owner ID or nil."
  @spec release(RexEx.client(), Target.t()) :: {:ok, String.t() | nil} | {:error, Error.t()}
  def release(client, target), do: ownership(client, target, "session.disown_block", %{})

  defp ownership(client, %Target{session_id: sid, block_id: bid} = target, method, args)
       when id(sid) and id(bid) do
    args = Map.merge(args, %{"session_id" => sid, "block_ids" => [bid]})

    case Generated.reviewed(client, method, args, target) do
      {:ok, %{"blocks" => [%{"block_id" => ^bid} = block]}} ->
        case Map.get(block, "owner") do
          owner when is_nil(owner) or is_binary(owner) -> {:ok, owner}
          _invalid -> Domain.invalid_response()
        end

      {:ok, _invalid} ->
        Domain.invalid_response()

      {:error, _error} = error ->
        error
    end
  end

  defp ownership(_client, _target, _method, _args), do: Error.result(:invalid_target)

  defp pair_call(
         client,
         %Target{session_id: sid, block_id: bid} = first,
         %Target{session_id: sid, block_id: other_id} = other,
         method,
         other_key,
         args
       )
       when id(sid) and id(bid) and id(other_id) and bid != other_id do
    with {:ok, [epoch: epoch, deadline: deadline] = options} <- Target.options(client, first),
         {:ok, [epoch: ^epoch, deadline: ^deadline]} <- Target.options(client, other, deadline) do
      args = Map.merge(args, %{"block_id" => bid, other_key => other_id})
      Domain.attached(client, sid, method, args, options)
    else
      {:ok, _other_epoch} -> Error.result(:connection_changed)
      {:error, _error} = error -> error
    end
  end

  defp pair_call(_client, _first, _other, _method, _other_key, _args),
    do: Error.result(:invalid_target)

  defp operation(client, %Target{session_id: session_id, block_id: block_id} = target, method)
       when id(session_id) and id(block_id) do
    with {:ok, opts} <- Target.options(client, target) do
      Domain.attached(client, session_id, method, %{"block_id" => block_id}, opts)
      |> Domain.revision()
    end
  end

  defp operation(_client, _target, _method), do: Error.result(:invalid_target)

  defp split_result(session_id, %{"block_ids" => blocks, "revision" => rev} = data, scope)
       when is_list(blocks) and is_integer(rev) and rev >= 0 do
    if Enum.all?(blocks, &id(&1)) do
      {:ok,
       %{
         blocks: Enum.map(blocks, &%Target{session_id: session_id, block_id: &1, scope: scope}),
         data: data
       }}
    else
      Domain.invalid_response()
    end
  end

  defp split_result(_session_id, _result, _scope), do: Domain.invalid_response()
end
