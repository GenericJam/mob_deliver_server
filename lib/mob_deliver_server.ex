defmodule MobDeliverServer do
  @moduledoc """
  Reference server for [mob_deliver](https://github.com/GenericJam/mob_deliver)
  wire format v1.

  Three pieces, one per stage:

    * `build/2` compiles a Phoenix project's `mobile/` tree into
      content-addressed BEAMs;
    * `publish/2` stores the BEAMs and a signed manifest in a
      `MobDeliverServer.Storage`;
    * `MobDeliverServer.Plug` serves `POST /manifest` and
      `GET /beam/:sha256` from that storage.

  `mix mob_deliver.gen.key` and `mix mob_deliver.publish` wrap the first
  two for CI.
  """

  alias MobDeliverServer.Manifest
  alias MobDeliverServer.Storage

  @typedoc "Module key (`\"MyApp.HomeScreen\"`, `\":my_mod\"`) => `{sha, beam}`."
  @type build :: %{String.t() => {Storage.sha(), binary()}}

  @typedoc "What `publish/2` wrote: the manifest body and its fields."
  @type published :: %{body: binary(), fields: Manifest.fields()}

  @default_storage {MobDeliverServer.Storage.FS, root: "mob_deliver_publish"}

  @doc """
  Compiles `source` — a directory (every `**/*.ex` under it) or a list of
  `.ex` files — and returns each module's stripped BEAM and its SHA-256.

  Compiles against the current code path, so modules the sources use
  (`use MyAppWeb.MobileScreen`, the app's own modules) must already be
  compiled and loadable; `mix mob_deliver.publish` runs `mix compile`
  first. Modules this call loads that weren't loaded before are unloaded
  again afterwards.

  ## Determinism

  The same source compiled by the same toolchain yields the same SHA, so
  an unchanged module keeps its blob across publishes and devices don't
  refetch it. Elixir embeds the absolute source path in the `CInf`,
  `Dbgi` and `Docs` chunks, so each BEAM is stripped to the chunks the VM
  needs to load and run it — `:beam_lib.significant_chunks/0` plus `Attr`,
  the same set `Mix.Release` keeps with `strip_beams: true`. Debug info
  and docs don't ship to devices. The `Line` chunk keeps source paths
  relative to the current working directory (Elixir's default
  `:relative_paths`), so compile from the project root — as the mix task
  does — for SHAs that don't depend on where the checkout lives.

  ## Options

    * `:tmp_dir` — parent of the scratch directory the compiler writes to
      (default `System.tmp_dir!/0`); removed afterwards.
  """
  @spec build(Path.t() | [Path.t()], keyword()) ::
          {:ok, build()} | {:error, {:compile_failed, [map()]} | {:no_sources, term()}}
  def build(source, opts \\ []) do
    case source_files(source) do
      [] -> {:error, {:no_sources, source}}
      files -> compile(files, opts)
    end
  end

  @doc """
  Stores every BEAM of `build` and then the signed manifest for it, so a
  manifest is never visible before the blobs it references.

  ## Options

    * `:app` (required) — app id, e.g. `"com.example.myapp"`;
    * `:channel` (required) — e.g. `"production"`;
    * `:private_key` (required) — key-file form, see
      `MobDeliverServer.Manifest`;
    * `:min_app_version` — lowest native app version the manifest
      supports: dotted numeric, e.g. `"1.4.0"` (the form the client's
      forced-update gate compares; anything else is rejected, since the
      client would ignore it and leave the gate open);
    * `:force_update_after` — `DateTime` or ISO 8601 string; after it,
      clients below `:min_app_version` must update from the store.
      Requires `:min_app_version`: without a floor the client ignores it;
    * `:issued_at` — `DateTime` (default now); clients follow the
      newest `issued_at` for the forced-update gate, and refuse a
      manifest that isn't newer than the newest they have verified (the
      replay floor). So a publish is always dated after the manifest it
      replaces: by default one second after it when the clock isn't
      already later (two publishes in one second, or a replaced manifest
      dated in the future); an explicit `:issued_at` that isn't later is
      `{:error, {:issued_at_not_after_current, issued_at, current}}`.
      Only a replaced manifest signed by `:private_key`'s key for the same
      app and channel counts: anyone who can write to the storage (a
      static host's branch) could otherwise plant one dated far in the
      future and hold back every later publish. Any other current
      manifest stops the publish with
      `{:error, {:unverified_current_manifest, reason}}` (`reason`:
      `:malformed`, `:invalid_signature` — e.g. another key —, or
      `{:other_app_or_channel, app, channel}`) and no manifest is written.
      Found before the blob upload, nothing is written; found by the
      re-check after it (storage without `lock/4`, or a writer outside the
      lock), the uploaded blobs stay: content-addressed and unreferenced,
      `MobDeliverServer.Storage.FS.prune/2` (or your storage's
      equivalent) removes them;
    * `:replace_unverified` — `true` to publish over such a manifest
      anyway, dated by the clock alone (a key rotation, or a manifest you
      replaced on purpose); default `false`. Check what is there first:
      devices that verified a manifest dated after this publish refuse it;
    * `:storage` — `{module, config}` (default
      `{MobDeliverServer.Storage.FS, root: "mob_deliver_publish"}`).

  The read of the manifest being replaced, the blob uploads and the
  manifest write run under the storage's `lock/4`
  (`MobDeliverServer.Storage`), so a publish that overlaps another to the
  same app + channel fails with `{:error, {:locked, detail}}` instead of
  racing it. Storage without `lock/4` must be serialised by the caller.
  """
  @spec publish(build(), keyword()) :: {:ok, published()} | {:error, term()}
  def publish(build, opts) when is_map(build) do
    {storage_mod, storage_config} = Keyword.get(opts, :storage, @default_storage)
    private_key = Keyword.fetch!(opts, :private_key)

    with {:ok, fields} <- manifest_fields(build, opts),
         {:ok, _seed} <- Manifest.decode_private_key(private_key) do
      current = %{
        explicit?: Keyword.has_key?(opts, :issued_at),
        public_key: Manifest.public_key_string(private_key),
        replace_unverified?: Keyword.get(opts, :replace_unverified, false)
      }

      locked(storage_mod, storage_config, fields, fn ->
        # Checked before anything is written (an explicit issued_at that
        # isn't later fails fast) and again after the blob uploads, for
        # storage without lock/4, where another publish may have replaced
        # the manifest meanwhile.
        with {:ok, fields} <- after_current(fields, current, storage_mod, storage_config),
             :ok <- put_blobs(build, storage_mod, storage_config),
             {:ok, fields} <- after_current(fields, current, storage_mod, storage_config) do
          body = Manifest.sign(fields, private_key)

          case storage_mod.put_manifest(storage_config, fields["app"], fields["channel"], body) do
            :ok -> {:ok, %{body: body, fields: fields}}
            {:error, reason} -> {:error, {:put_manifest, reason}}
          end
        end
      end)
    end
  end

  defp locked(storage_mod, config, fields, fun) do
    Code.ensure_loaded(storage_mod)

    if function_exported?(storage_mod, :lock, 4),
      do: storage_mod.lock(config, fields["app"], fields["channel"], fun),
      else: fun.()
  end

  # mob_deliver devices never use a manifest that isn't newer than the
  # newest one they've verified (its replay floor), so a publish dated at or
  # before the one it replaces would be refused by every device that saw
  # that one.
  defp after_current(fields, current, storage_mod, config) do
    case storage_mod.get_manifest(config, fields["app"], fields["channel"]) do
      {:ok, body} ->
        with {:ok, current_at} <- current_issued_at(body, fields, current) do
          dated_after(fields, current_at, current.explicit?)
        end

      {:error, :not_found} ->
        {:ok, fields}

      {:error, reason} ->
        {:error, {:get_manifest, reason}}
    end
  end

  defp dated_after(fields, nil, _explicit?), do: {:ok, fields}

  defp dated_after(fields, current, explicit?) do
    {:ok, issued_at, 0} = DateTime.from_iso8601(fields["issued_at"])

    cond do
      DateTime.after?(issued_at, current) ->
        {:ok, fields}

      explicit? ->
        {:error,
         {:issued_at_not_after_current, fields["issued_at"], DateTime.to_iso8601(current)}}

      true ->
        {:ok, %{fields | "issued_at" => current |> DateTime.add(1) |> DateTime.to_iso8601()}}
    end
  end

  # Only a manifest this key signed for this app and channel sets the date
  # to beat; `nil` when an unverified one is to be replaced regardless.
  defp current_issued_at(body, %{"app" => app, "channel" => channel}, current) do
    case Manifest.verify(body, current.public_key) do
      {:ok, %{"app" => ^app, "channel" => ^channel} = verified} ->
        verified_issued_at(verified)

      {:ok, verified} ->
        unverified({:other_app_or_channel, verified["app"], verified["channel"]}, current)

      {:error, reason} ->
        unverified(reason, current)
    end
  end

  defp unverified(_reason, %{replace_unverified?: true}), do: {:ok, nil}
  defp unverified(reason, _current), do: {:error, {:unverified_current_manifest, reason}}

  defp verified_issued_at(%{"issued_at" => iso}) when is_binary(iso) do
    case DateTime.from_iso8601(iso) do
      {:ok, datetime, _offset} ->
        {:ok, datetime |> DateTime.shift_zone!("Etc/UTC") |> DateTime.truncate(:second)}

      {:error, _} ->
        {:error, :unreadable_current_manifest}
    end
  end

  defp verified_issued_at(_fields), do: {:error, :unreadable_current_manifest}

  @doc """
  The manifest `modules` key for `module`: `"MyApp.HomeScreen"` for Elixir
  modules, `":my_mod"` for Erlang ones (`inspect/1`'s shape).
  """
  @spec module_key(module()) :: String.t()
  def module_key(module) when is_atom(module) do
    case Atom.to_string(module) do
      "Elixir." <> name -> name
      name -> ":" <> name
    end
  end

  @doc """
  Validates and normalises the forced-update fields of `publish/2`'s
  options (`:min_app_version`, `:force_update_after`) without building or
  writing anything, so a caller can fail before compiling.

  Returns `{:ok, {min_app_version, force_update_after}}` (either may be
  `nil`; the deadline as a UTC ISO 8601 string) or
  `{:error, {:invalid, field, value}}` /
  `{:error, {:force_update_after_without_min_app_version, deadline}}`.
  """
  @spec gate_fields(keyword()) ::
          {:ok, {String.t() | nil, String.t() | nil}} | {:error, term()}
  def gate_fields(opts) do
    with {:ok, min_app_version} <- min_app_version(Keyword.get(opts, :min_app_version)),
         {:ok, force_update_after} <-
           datetime(:force_update_after, Keyword.get(opts, :force_update_after)) do
      if force_update_after && is_nil(min_app_version),
        do: {:error, {:force_update_after_without_min_app_version, force_update_after}},
        else: {:ok, {min_app_version, force_update_after}}
    end
  end

  @doc """
  Whether `version` is a dotted numeric app version (`"1"`, `"1.4"`,
  `"1.4.0"`): one or more `.`-separated runs of ASCII digits. Every such
  string is comparable by the client's forced-update gate
  (`MobDeliver.Gate`, missing segments count as 0); the gate leaves
  itself open for anything it can't compare.
  """
  @spec valid_app_version?(term()) :: boolean()
  def valid_app_version?(version) when is_binary(version) and version != "",
    do: version |> :binary.split(".", [:global]) |> Enum.all?(&digits?/1)

  def valid_app_version?(_), do: false

  defp digits?(""), do: false
  defp digits?(part), do: part |> :binary.bin_to_list() |> Enum.all?(&(&1 in ?0..?9))

  defp source_files(files) when is_list(files), do: files

  defp source_files(dir) when is_binary(dir) do
    if File.dir?(dir), do: dir |> Path.join("**/*.ex") |> Path.wildcard() |> Enum.sort(), else: []
  end

  defp compile(files, opts) do
    tmp = scratch_dir!(Keyword.get_lazy(opts, :tmp_dir, &System.tmp_dir!/0))
    loaded_before = MapSet.new(:code.all_loaded(), &elem(&1, 0))
    previous_options = Code.compiler_options(ignore_module_conflict: true)

    try do
      case Kernel.ParallelCompiler.compile_to_path(files, tmp, return_diagnostics: true) do
        {:ok, modules, _warnings} ->
          unload_new(modules, loaded_before)
          {:ok, Map.new(modules, &built_module(&1, tmp))}

        {:error, errors, _warnings} ->
          {:error, {:compile_failed, errors}}
      end
    after
      Code.compiler_options(previous_options)
      File.rm_rf(tmp)
    end
  end

  # Created exclusively under a random name: `System.unique_integer/1` is
  # only unique within one VM, and two publishes sharing a scratch dir
  # would hash and sign each other's BEAMs.
  defp scratch_dir!(parent) do
    File.mkdir_p!(parent)
    dir = Path.join(parent, "mob_deliver_server_build_" <> random_suffix())

    case File.mkdir(dir) do
      :ok -> dir
      {:error, :eexist} -> scratch_dir!(parent)
      {:error, reason} -> raise File.Error, reason: reason, action: "make directory", path: dir
    end
  end

  @doc false
  @spec random_suffix() :: String.t()
  def random_suffix, do: Base.url_encode64(:crypto.strong_rand_bytes(12), padding: false)

  defp built_module(module, dir) do
    beam = dir |> Path.join(Atom.to_string(module) <> ".beam") |> File.read!() |> strip()
    {module_key(module), {sha256(beam), beam}}
  end

  defp strip(beam) do
    {:ok, {_module, chunks}} =
      :beam_lib.chunks(beam, [~c"Attr" | :beam_lib.significant_chunks()], [:allow_missing_chunks])

    {:ok, stripped} =
      :beam_lib.build_module(for {_, data} = chunk <- chunks, is_binary(data), do: chunk)

    stripped
  end

  defp unload_new(modules, loaded_before) do
    for module <- modules, not MapSet.member?(loaded_before, module) do
      :code.purge(module)
      :code.delete(module)
    end

    :ok
  end

  defp sha256(binary), do: Base.encode16(:crypto.hash(:sha256, binary), case: :lower)

  defp manifest_fields(build, opts) do
    app = Keyword.fetch!(opts, :app)
    channel = opts |> Keyword.fetch!(:channel) |> to_string()

    with :ok <- check_name(:app, app),
         :ok <- check_name(:channel, channel),
         {:ok, modules} <- modules(build),
         {:ok, issued_at} <- issued_at(opts),
         {:ok, {min_app_version, force_update_after}} <- gate_fields(opts) do
      fields =
        %{
          "manifest_version" => 1,
          "app" => app,
          "channel" => channel,
          "issued_at" => issued_at,
          "min_app_version" => min_app_version,
          "force_update_after" => force_update_after,
          "modules" => modules
        }
        |> Map.reject(fn {_, value} -> is_nil(value) end)

      {:ok, fields}
    end
  end

  # required: unlike the optional force_update_after, nil isn't "absent"
  defp issued_at(opts) do
    case Keyword.get_lazy(opts, :issued_at, &DateTime.utc_now/0) do
      nil -> {:error, {:invalid, :issued_at, nil}}
      issued_at -> datetime(:issued_at, issued_at)
    end
  end

  defp check_name(field, name) do
    if Storage.valid_name?(name), do: :ok, else: {:error, {:invalid, field, name}}
  end

  defp modules(build) do
    Enum.reduce_while(build, {:ok, %{}}, fn {key, {sha, beam}}, {:ok, acc} ->
      if is_binary(key) and key != "" and is_binary(beam) and sha256(beam) == sha,
        do: {:cont, {:ok, Map.put(acc, key, "sha256:" <> sha)}},
        else: {:halt, {:error, {:invalid, :build, key}}}
    end)
  end

  defp datetime(_field, nil), do: {:ok, nil}

  defp datetime(field, iso) when is_binary(iso) do
    case DateTime.from_iso8601(iso) do
      {:ok, datetime, _offset} -> datetime(field, datetime)
      {:error, _} -> {:error, {:invalid, field, iso}}
    end
  end

  defp datetime(_field, %DateTime{} = datetime) do
    {:ok,
     datetime
     |> DateTime.shift_zone!("Etc/UTC")
     |> DateTime.truncate(:second)
     |> DateTime.to_iso8601()}
  end

  defp datetime(field, other), do: {:error, {:invalid, field, other}}

  defp min_app_version(nil), do: {:ok, nil}

  defp min_app_version(version) do
    if valid_app_version?(version),
      do: {:ok, version},
      else: {:error, {:invalid, :min_app_version, version}}
  end

  defp put_blobs(build, storage_mod, storage_config) do
    build
    |> Enum.uniq_by(fn {_key, {sha, _beam}} -> sha end)
    |> Enum.reduce_while(:ok, fn {_key, {sha, beam}}, :ok ->
      case storage_mod.put_blob(storage_config, sha, beam) do
        :ok -> {:cont, :ok}
        {:error, reason} -> {:halt, {:error, {:put_blob, sha, reason}}}
      end
    end)
  end
end
