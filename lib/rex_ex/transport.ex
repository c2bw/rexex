defmodule RexEx.Transport do
  @moduledoc false

  @callback open(binary(), pos_integer(), pid(), map()) :: {:ok, term()} | {:error, term()}
  @callback contract(term()) :: map()
  @callback continuation(term()) :: map() | nil
  @callback handoff(term(), pid()) :: {:ok, term()} | {:error, term()}
  @callback activate(term()) ::
              {:ok, term(), [map()]} | {:closed, term(), [map()], term()} | {:error, term()}
  @callback receive_message(term(), term()) ::
              {:ok, term(), [map()]}
              | {:closed, term(), [map()], term()}
              | {:error, term()}
              | :unknown
  @callback send_text(term(), binary(), integer(), (-> {:ok, pos_integer()} | {:error, :expired})) ::
              {:ok, term()} | {:error, term()}
  @callback close(term()) :: :ok
end
