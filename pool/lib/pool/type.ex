defmodule Pool.Type do
  @moduledoc """
  A kind of task, described by a file in `tasks/`. See the README for the format.
  `{name}` is filled in for parameters, `{tool:name}` for a program from cluster.json.
  """

  def all do
    for path <- Path.wildcard(Pool.Config.home("tasks/*.json")), do: path |> File.read!() |> Jason.decode!() |> check!()
  end

  def fetch(name) do
    case Enum.find(all(), &(&1["name"] == name)) do
      nil -> {:error, "there is no task type #{inspect(name)}"}
      type -> {:ok, type}
    end
  end

  def check!(%{"name" => n, "run" => [_ | _], "files" => f, "needs" => %{"cores" => _, "ram_mb" => _}} = type)
      when is_binary(n) and is_list(f) do
    case type["prepare"] do
      nil -> type
      %{"cache" => c, "run" => [_ | _]} when is_binary(c) -> type
      _ -> raise ArgumentError, "prepare needs a cache and a run: #{n}"
    end
  end

  def check!(other), do: raise(ArgumentError, "not a complete task file: #{inspect(other["name"])}")

  def needs(type) do
    n = type["needs"]
    words = type["run"] ++ (type["prepare"]["run"] || [])
    tools = for word <- words, [_, tool] <- Regex.scan(~r/\{tool:([\w.-]+)\}/, word), uniq: true, do: tool
    %{cores: n["cores"], ram_mb: n["ram_mb"], gpu: n["gpu"] == true, nvidia: n["nvidia"] == true, tools: tools}
  end

  @doc "Defaults from the file, then what was asked for. Unknown or missing ones are an error."
  def params(type, given) do
    known = type["params"] || %{}
    extra = Map.keys(given) -- Map.keys(known)
    all = Map.merge(known, given)
    missing = for {k, nil} <- all, do: k

    cond do
      extra != [] -> {:error, "unknown: #{Enum.join(extra, ", ")}"}
      missing != [] -> {:error, "missing: #{Enum.join(missing, ", ")}"}
      true -> {:ok, Map.new(all, fn {k, v} -> {k, if(is_list(v), do: Enum.map(v, &to_string/1), else: to_string(v))} end)}
    end
  end

  @doc "Fills in a command. A word that is just `{list}` becomes as many words as the list has."
  def fill(words, vars) do
    Enum.flat_map(words, fn word ->
      with [_, key] <- Regex.run(~r/^\{([\w:.-]+)\}$/, word), list when is_list(list) <- Map.get(vars, key) do
        list
      else
        _ -> [Regex.replace(~r/\{([\w:.-]+)\}/, word, fn _, key -> value!(vars, key) end)]
      end
    end)
  end

  defp value!(vars, key) do
    case Map.fetch(vars, key) do
      {:ok, v} when is_binary(v) -> v
      _ -> raise ArgumentError, "{#{key}} is not known"
    end
  end
end
