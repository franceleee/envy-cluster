defmodule Pool.Epmd do
  @moduledoc """
  Tells Erlang where the other PCs are: always 127.0.0.1, at the port cluster.json gives them.

  On the PC itself the pool listens at that port. The ports of the others are the near ends of SSH tunnels (Pool.Link)
  that carry it over. So the traffic is encrypted, and only who has the SSH key can reach it.
  """

  def start_link, do: :ignore
  def register_node(name, port), do: register_node(name, port, :inet)
  # The number tells a restarted node from the one before.
  def register_node(_name, _port, _family), do: {:ok, rem(System.os_time(:second), 0xFFFFFFF0) + 4}

  def listen_port_please(name, _host), do: port(name)

  def address_please(name, _host, _family) do
    with {:ok, port} <- port(name), do: {:ok, {127, 0, 0, 1}, port, 6}
  end

  def port_please(name, host), do: port_please(name, host, :infinity)

  def port_please(name, _host, _timeout) do
    case port(name) do
      {:ok, port} -> {:port, port, 6}
      _ -> :noport
    end
  end

  def names(_host), do: {:error, :address}

  defp port(name) do
    case Pool.Config.get().nodes[name |> to_string() |> Pool.Config.short()] do
      nil -> {:error, :nxdomain}
      node -> {:ok, node.port}
    end
  end
end
