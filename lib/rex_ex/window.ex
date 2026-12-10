defmodule RexEx.Window do
  @moduledoc "A newly created window with its initial block targets."

  import RexEx.Domain, only: [id: 1]
  alias RexEx.{Domain, Target}

  @enforce_keys [:id, :revision, :blocks, :data]
  defstruct [:id, :revision, :blocks, :data]

  @type t :: %__MODULE__{
          id: String.t(),
          revision: non_neg_integer(),
          blocks: [Target.t()],
          data: map()
        }

  @doc false
  def from_payload(
        session_id,
        %{"window_id" => id, "block_ids" => blocks, "revision" => rev} = data,
        scope
      )
      when id(id) and is_integer(rev) and rev >= 0 do
    blocks = if is_nil(blocks), do: [], else: blocks

    if is_list(blocks) and Enum.all?(blocks, &valid_id?/1) do
      targets = Enum.map(blocks, &%Target{session_id: session_id, block_id: &1, scope: scope})
      {:ok, %__MODULE__{id: id, revision: rev, blocks: targets, data: data}}
    else
      Domain.invalid_response()
    end
  end

  def from_payload(_session_id, _payload, _scope), do: Domain.invalid_response()

  defp valid_id?(value), do: id(value)
end
