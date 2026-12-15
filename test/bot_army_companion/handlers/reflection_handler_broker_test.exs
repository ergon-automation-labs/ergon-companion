defmodule BotArmyCompanion.Handlers.ReflectionHandlerBrokerTest do
  use ExUnit.Case, async: true

  @moduletag :nats

  # Companion's PARA writer lives on air's broker, so this handler needs a second,
  # cross-cluster connection. That is legitimate and used to be done by hand:
  #
  #     Gnat.start_link(name: :para_air_conn, host: air_host, port: 4222)
  #     Gnat.request(conn, "para.fs.write", ...)
  #     Gnat.close(conn)
  #
  # Three defects in four lines, none of them visible at compile time:
  #
  #   * `port: 4222` is the fleet's broker as a literal. It bypasses
  #     `Connection.resolve_servers/2`, so the test-run guard never ran here.
  #   * `Gnat.close/1` does not exist (the function is `stop/1`), so whenever the
  #     fallback fired it raised `UndefinedFunctionError` *after* sending the
  #     request, crashing the handler instead of returning "PARA did not answer".
  #   * The process was named (`:para_air_conn`) and never supervised; a second call
  #     after a successful first one would meet `{:error, {:already_started, pid}}`.
  #
  # The rule these tests hold: this file asks another cluster through
  # `BotArmyLibraryRuntime.NATS.RemoteCluster`, which owns all three properties, and
  # does not open a Gnat link of its own. The check is textual on purpose — the
  # defect was a literal in the source, and a unit test cannot make a socket
  # misbehave in the way a wrong port does.
  @source "lib/bot_army_companion/handlers/reflection_handler.ex"

  # Comments here *name* the defects they replaced, so the assertions read code lines
  # only. A check that a comment can satisfy is not a check.
  defp code do
    @source
    |> File.read!()
    |> String.split("\n")
    |> Enum.reject(&(String.trim_leading(&1) |> String.starts_with?("#")))
    |> Enum.join("\n")
  end

  test "the handler does not open its own NATS link" do
    source = code()

    refute source =~ "Gnat.start_link",
           "#{@source} opens a Gnat link directly; use RemoteCluster.request/5 so the " <>
             "port is configured and a test run cannot reach the fleet's broker"

    refute source =~ "Gnat.close",
           "#{@source} calls Gnat.close/1, which does not exist (Gnat.stop/1 is the name)"
  end

  test "the cross-cluster port comes from configuration, not from a literal" do
    source = code()

    refute source =~ "port: 4222",
           "#{@source} hardcodes the fleet's broker port; read AIR_NATS_PORT instead"

    assert source =~ "AIR_NATS_PORT",
           "#{@source} should read the port from AIR_NATS_PORT (Salt writes it from the pillar)"
  end

  test "the handler asks the other cluster through the library module" do
    source = code()

    assert source =~ "RemoteCluster.request("
  end

  test "the fallback only fires when this node's broker had no responder" do
    source = code()

    assert source =~ ~s({:error, "No responders available for para.fs.write"}),
           "a cross-cluster retry must be justified by :no_responders, not by any error"
  end
end
