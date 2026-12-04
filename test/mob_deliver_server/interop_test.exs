defmodule MobDeliverServer.InteropTest do
  # The wire contract, checked against the real client: what this server
  # publishes and serves, mob_deliver (a test-only dep) verifies and fetches.
  # Not async: builds toggle a global compiler option.
  use ExUnit.Case, async: false

  alias MobDeliver.Client
  alias MobDeliverServer.Storage.FS
  alias MobDeliverServer.TestHelpers

  @moduletag :tmp_dir

  setup %{tmp_dir: tmp_dir} do
    names = for i <- 1..40, do: TestHelpers.unique_module("Interop.Screen#{i}_")

    sources =
      Map.new(names, fn name ->
        {"#{name}.ex", "defmodule #{name} do\n  def id, do: #{inspect(name)}\nend\n"}
      end)

    mobile = TestHelpers.write_sources(Path.join(tmp_dir, "mobile"), sources)
    {:ok, build} = MobDeliverServer.build(mobile)

    private = MobDeliverServer.Manifest.generate_private_key()
    storage = {FS, root: Path.join(tmp_dir, "store")}

    {:ok, published} =
      MobDeliverServer.publish(build,
        app: "com.example.app",
        channel: "production",
        private_key: private,
        min_app_version: "1.4.0",
        force_update_after: ~U[2026-10-19 00:00:00Z],
        storage: storage
      )

    # Mounted under /deliver the way Phoenix's `forward` does it.
    plug_opts = MobDeliverServer.Plug.init(storage: storage)

    mounted = fn %Plug.Conn{path_info: ["deliver" | rest]} = conn ->
      Plug.forward(conn, rest, MobDeliverServer.Plug, plug_opts)
    end

    client_opts = [
      endpoint: "https://deliver.example/deliver/",
      app: "com.example.app",
      channel: :production,
      trusted_publish_key: MobDeliverServer.Manifest.public_key_string(private),
      req_options: [plug: mounted]
    ]

    %{
      build: build,
      published: published,
      private: private,
      client_opts: client_opts,
      storage: storage
    }
  end

  test "a published 40-module manifest verifies with MobDeliver.Manifest.verify/3", ctx do
    trusted = ctx.client_opts[:trusted_publish_key]

    assert {:ok, manifest} =
             MobDeliver.Manifest.verify(ctx.published.body, trusted,
               app: "com.example.app",
               channel: "production"
             )

    assert map_size(manifest.modules) == 40
    assert manifest.modules == Map.new(ctx.build, fn {key, {sha, _beam}} -> {key, sha} end)
    assert manifest.min_app_version == "1.4.0"
    assert manifest.force_update_after == ~U[2026-10-19 00:00:00Z]
  end

  test "both sides compute the same signing payload", ctx do
    {:ok, fields} = JSON.decode(ctx.published.body)

    tricky =
      Map.put(fields, "x", %{
        "s" => List.to_string(Enum.to_list(0..0x1F)) <> "é/\"\\",
        "l" => [-1, true, nil]
      })

    assert MobDeliverServer.Manifest.signing_payload(tricky) ==
             MobDeliver.Manifest.signing_payload(tricky)
  end

  test "the client fetches the manifest and every BEAM through the plug", ctx do
    assert {:ok, manifest, body} = Client.fetch_manifest(ctx.client_opts)
    assert body == ctx.published.body

    for {key, sha} <- manifest.modules do
      {^sha, beam} = ctx.build[key]
      assert Client.fetch_beam(sha, ctx.client_opts) == {:ok, beam}
    end

    [{key, sha} | _] = Enum.to_list(manifest.modules)
    {:ok, beam} = Client.fetch_beam(sha, ctx.client_opts)
    module = MobDeliver.Manifest.key_module(key)
    {:module, ^module} = :code.load_binary(module, ~c"delivered", beam)
    assert module.id() == key
  end

  test "the client works with the plug given as Req's {plug, opts}", ctx do
    opts =
      Keyword.merge(ctx.client_opts,
        endpoint: "https://deliver.example",
        req_options: [plug: {MobDeliverServer.Plug, storage: ctx.storage}]
      )

    assert {:ok, _manifest, body} = Client.fetch_manifest(opts)
    assert body == ctx.published.body
  end

  test "the client rejects what the server says isn't there", ctx do
    assert Client.fetch_manifest(Keyword.put(ctx.client_opts, :channel, "beta")) ==
             {:error, {:http_status, 404}}

    assert Client.fetch_beam(String.duplicate("0", 64), ctx.client_opts) ==
             {:error, {:http_status, 404}}

    other_key =
      MobDeliverServer.Manifest.public_key_string(
        MobDeliverServer.Manifest.generate_private_key()
      )

    assert Client.fetch_manifest(Keyword.put(ctx.client_opts, :trusted_publish_key, other_key)) ==
             {:error, :invalid_signature}
  end

  # The publish directory served as plain files, as GitHub Pages would: GET
  # only, the FS layout as it is. Needs a mob_deliver with
  # `endpoint_type: :static` (excluded otherwise, see test_helper.exs).
  @tag :static_endpoint
  test "the client's static mode reads the publish directory as it is", ctx do
    {FS, root: root} = ctx.storage

    files = fn
      %Plug.Conn{method: "GET", path_info: ["ota" | rest]} = conn ->
        case File.read(Path.join([root | rest])) do
          {:ok, bytes} -> Plug.Conn.send_resp(conn, 200, bytes)
          {:error, _} -> Plug.Conn.send_resp(conn, 404, "")
        end

      conn ->
        Plug.Conn.send_resp(conn, 405, "")
    end

    opts =
      Keyword.merge(ctx.client_opts,
        endpoint: "https://example.github.io/ota",
        endpoint_type: :static,
        req_options: [plug: files]
      )

    assert {:ok, manifest, body} = Client.fetch_manifest(opts)
    assert body == ctx.published.body

    for {_key, sha} <- Enum.take(manifest.modules, 3) do
      {^sha, beam} = Enum.find_value(ctx.build, fn {_, {s, b}} -> s == sha && {s, b} end)
      assert Client.fetch_beam(sha, opts) == {:ok, beam}
    end
  end

  # The client's replay floor (MobDeliver.Floor) refuses a manifest that
  # isn't newer than the newest it has verified, so a second publish in the
  # same second must still be dated after the first. The first is dated a
  # minute ahead so the clock can't move past it between the two.
  # Needs a mob_deliver with the replay floor (see test_helper.exs).
  @tag :capture_log
  @tag :replay_floor
  test "the installer takes a publish made in the same second as the one it installed", ctx do
    opts = [
      app: "com.example.app",
      channel: "production",
      private_key: ctx.private,
      storage: ctx.storage
    ]

    first_at = DateTime.utc_now() |> DateTime.add(60) |> DateTime.truncate(:second)
    {:ok, first} = MobDeliverServer.publish(ctx.build, [issued_at: first_at] ++ opts)
    device = start_device(ctx.tmp_dir, ctx.client_opts)
    assert MobDeliver.Installer.check(device) == {:ok, :installed}
    assert MobDeliver.Store.active_id(device[:store]) == MobDeliver.Store.manifest_id(first.body)

    {:ok, second} = MobDeliverServer.publish(Map.new(Enum.take(ctx.build, 1)), opts)
    relaunch(device)

    assert MobDeliver.Installer.check(device) == {:ok, :installed}
    assert MobDeliver.Store.active_id(device[:store]) == MobDeliver.Store.manifest_id(second.body)
    assert second.fields["issued_at"] == first_at |> DateTime.add(1) |> DateTime.to_iso8601()
  end

  # A device's processes as the client's own tests start them.
  defp start_device(tmp_dir, client_opts) do
    n = System.unique_integer([:positive])

    [store, gate, watchdog, single_flight] =
      for p <- ~w(store gate wd sf), do: :"interop_#{p}_#{n}"

    verify =
      &MobDeliver.Manifest.verify(&1, client_opts[:trusted_publish_key],
        app: client_opts[:app],
        channel: "production"
      )

    start_supervised!({MobDeliver.Store, name: store, root: Path.join(tmp_dir, "device")},
      id: store
    )

    start_supervised!({MobDeliver.SingleFlight, name: single_flight}, id: single_flight)
    start_supervised!({MobDeliver.Watchdog, name: watchdog, store: store}, id: watchdog)

    start_supervised!(
      {MobDeliver.Gate,
       name: gate, store: store, verify: verify, app_version: "2.0.0", on_change: fn _ -> :ok end},
      id: gate
    )

    [
      store: store,
      gate: gate,
      watchdog: watchdog,
      single_flight: single_flight,
      app_version: "2.0.0",
      client_opts: client_opts,
      verify: verify
    ]
  end

  # The next launch boots the installed manifest on probation and reaches
  # first idle; only then does the watchdog let another install in.
  defp relaunch(device) do
    stop_supervised!(device[:watchdog])

    start_supervised!({MobDeliver.Watchdog, name: device[:watchdog], store: device[:store]},
      id: device[:watchdog]
    )

    {:ok, :armed} = MobDeliver.Watchdog.on_boot(device[:watchdog], device[:verify])
    :ok = MobDeliver.Watchdog.mark_stable(device[:watchdog])
  end

  test "every min_app_version publish accepts is one the client's gate can compare" do
    accepted = ~w(1 1.4 1.4.0 10.20.30 0.0.1 007.1 1.4.0.99)
    # "+1" parses on the client (Integer.parse/1) but isn't a version anyone means.
    rejected = ["", " 1", "1.", ".1", "1..2", "v1.4", "1.4-beta", "1.0-debug", "+1", "-1", "1,4"]

    assert Enum.filter(accepted ++ rejected, &MobDeliverServer.valid_app_version?/1) == accepted

    for version <- accepted do
      assert MobDeliver.Gate.compare(version, version) == {:ok, :eq}
      assert MobDeliver.Gate.compare(version, "999") == {:ok, :lt}
    end
  end
end
