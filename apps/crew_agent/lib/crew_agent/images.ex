defmodule CrewAgent.Images do
  @moduledoc """
  Guest images on this box (§13.1): `images/<image_id>/` holds `kernel`,
  `rootfs.ext4` (read-only), `manifest.json` and `manifest.sig`.

  Preparing one (download, verify, decompress) is
  `CrewAgent.Images.Prepare`, which builds it in `images/.<image_id>.tmp/`
  and renames it into place. This is what VMs need from it: whether an
  image is ready, and a clone of its root filesystem (§12.5), which is
  never a full copy.
  """

  alias CrewAgent.Config
  alias CrewAgent.Images.Prepare
  alias CrewProtocol.Text

  def dir(config, image_id), do: Path.join(Config.images_dir(config), image_id)

  @doc "Where a prepare builds the image. Not a UUID, so never in the inventory."
  def tmp_dir(config, image_id), do: Path.join(Config.images_dir(config), ".#{image_id}.tmp")

  @doc "Whether the image is prepared here, and this box can boot it (`usable/2`)."
  def ready?(config, image_id),
    do: prepared?(config, image_id) and usable(config, image_id) == :ok

  # A prepare laid it out: kernel, root filesystem and the ready marker.
  defp prepared?(config, image_id) do
    d = dir(config, image_id)

    File.exists?(Path.join(d, "rootfs.ext4")) and File.exists?(Path.join(d, "kernel")) and
      File.exists?(Path.join(d, "ready"))
  end

  @no_pvh "the image's kernel isn't an ELF vmlinux with a PVH entry, which Crew needs to boot " <>
            "an x86-64 guest under Cloud Hypervisor (guest images up to 0.3.2 were built " <>
            "without one): make a newer x64 image the default"

  @doc """
  Whether this box can boot the image's kernel: `:ok`, or `{:error,
  why}` for the admin. Crew boots an x86-64 guest under Cloud
  Hypervisor only from an ELF `vmlinux` with a PVH entry
  (`CrewAgent.Images.Kernel`), which guest images up to 0.3.2 lack; on
  arm64 it boots the `Image` as it is, and the other drivers take any
  kernel.
  """
  def usable(config, image_id), do: kernel_usable(config, kernel(config, image_id))

  @doc "`usable/2` for a kernel at `path`."
  def kernel_usable(config, path) do
    if config.driver in ["firecracker", "cloud-hypervisor"] and Config.guest_arch() == "x64" and
         not CrewAgent.Images.Kernel.pvh?(path),
       do: {:error, @no_pvh},
       else: :ok
  end

  @doc "The images prepared here that this box can't boot, with why (`usable/2`)."
  def unusable(config) do
    for id <- ls(Config.images_dir(config)),
        CrewProtocol.uuid?(id),
        prepared?(config, id),
        {:error, why} <- [usable(config, id)],
        do: {id, why}
  end

  def kernel(config, image_id), do: Path.join(dir(config, image_id), "kernel")

  @doc """
  Clones the image's root filesystem to `dest` and sizes it to the VM's
  disk: `clonefile(2)` on macOS (`cp -c`), `cp --reflink=always` on
  Linux. Fails rather than copying.
  """
  def clone(config, image_id, dest, disk_gib) do
    src = Path.join(dir(config, image_id), "rootfs.ext4")

    args =
      case :os.type() do
        {:unix, :darwin} -> ["-c", src, dest]
        _ -> ["--reflink=always", src, dest]
      end

    case System.cmd("cp", args, stderr_to_stdout: true) do
      {_, 0} ->
        File.touch(Path.join(dir(config, image_id), "last-used"))
        File.chmod!(dest, 0o600)
        {_, 0} = System.cmd("truncate", ["-s", "#{disk_gib}G", dest], stderr_to_stdout: true)
        dest

      {out, _} ->
        raise "cloning the root filesystem failed (no full copies): #{String.trim(out)}"
    end
  end

  @doc "The images here and their states, for `box.inventory`."
  def inventory(config) do
    case File.ls(Config.images_dir(config)) do
      {:ok, ids} ->
        for id <- ids, CrewProtocol.uuid?(id) do
          %{id: id, state: if(ready?(config, id), do: "ready", else: "failed")}
        end

      _ ->
        []
    end
  end

  @doc """
  `image.prepare` (§13.1): download, verify and convert
  (`CrewAgent.Images.Prepare`, which takes `opts`). An image that's
  already ready is reported ready at once. The null driver has nothing to
  download, so the image is marked ready.
  """
  def prepare(image, config \\ Config.get(), opts \\ []) do
    cond do
      config.driver == "null" ->
        d = dir(config, image.id)
        File.mkdir_p!(d)
        for f <- ["kernel", "rootfs.ext4", "ready"], do: File.write!(Path.join(d, f), "")
        report(image.id, "ready", 100, nil)
        :ok

      config.dev and is_binary(config.dev_image_dir) ->
        prepare_from_dir(config, image, config.dev_image_dir)

      prepared?(config, image.id) ->
        report_prepared(config, image.id)

      true ->
        sweep(config, image.id)
        Prepare.run(config, image, opts)
    end
  end

  # A temp dir nothing has written to for this long belongs to a prepare
  # that's gone (an agent restart, an op.cancel): one still running
  # writes as it downloads and converts.
  @abandoned_s 600

  @doc """
  Removes other images' temp dirs left by prepares that were cut short
  and won't be resumed, before a prepare needs the room. `keep_id`'s is
  kept, to resume.
  """
  def sweep(config, keep_id) do
    cutoff = System.os_time(:second) - @abandoned_s
    keep = tmp_dir(config, keep_id)

    for name <- ls(Config.images_dir(config)),
        String.starts_with?(name, ".") and String.ends_with?(name, ".tmp"),
        path = Path.join(Config.images_dir(config), name),
        path != keep,
        newest_mtime(path) < cutoff do
      File.rm_rf(path)
    end

    :ok
  end

  defp ls(dir) do
    case File.ls(dir) do
      {:ok, names} -> names
      _ -> []
    end
  end

  defp newest_mtime(dir) do
    [dir | Enum.map(ls(dir), &Path.join(dir, &1))]
    |> Enum.map(fn p ->
      case File.stat(p, time: :posix) do
        {:ok, %{mtime: t}} -> t
        _ -> 0
      end
    end)
    |> Enum.max()
  end

  @doc """
  The images here in the order an image pressure report offers them for
  eviction: first those prepared here that this box can't boot
  (`unusable/1`, say a 0.3.2 x64 image after a move to Cloud
  Hypervisor), which hold room their replacement may need; then the
  ready ones, least recently used first. Images prepared before access
  tracking count from their ready marker. A VM's image is the control
  plane's to spare, and `image.remove` refuses one in use.
  """
  def oldest_first(config) do
    unusable = for {id, _why} <- unusable(config), do: id
    ready = for %{id: id, state: "ready"} <- inventory(config), do: id
    Enum.take(by_age(config, unusable) ++ by_age(config, ready), 100)
  end

  defp by_age(config, ids) do
    ids
    |> Enum.map(fn id ->
      base = dir(config, id)
      {mtime(Path.join(base, "last-used")) || mtime(Path.join(base, "ready")) || 0, id}
    end)
    |> Enum.sort()
    |> Enum.map(&elem(&1, 1))
  end

  defp mtime(path) do
    case File.stat(path, time: :posix) do
      {:ok, stat} -> stat.mtime
      _ -> nil
    end
  end

  def remove(image_id) do
    config = Config.get()

    if CrewAgent.VMs.image_in_use?(image_id) do
      {:error, "image_in_use", "a VM on this box still uses the image"}
    else
      with {:ok, _} <- File.rm_rf(dir(config, image_id)),
           {:ok, _} <- File.rm_rf(tmp_dir(config, image_id)) do
        CrewAgent.Reporter.report_inventory()
        :ok
      else
        {:error, reason, _} ->
          {:error, "remove_failed", :file.format_error(reason) |> to_string()}
      end
    end
  end

  # Development (CREW_DEV_IMAGE_DIR): a local `Image` (or `kernel`) and
  # `rootfs.ext4`, cloned in, for a real driver without a download.
  defp prepare_from_dir(config, image, src) do
    d = dir(config, image.id)
    kernel = Enum.find(["kernel", "Image"], &File.regular?(Path.join(src, &1)))

    with true <- kernel != nil and File.exists?(Path.join(src, "rootfs.ext4")),
         :ok <- File.mkdir_p(d),
         {_, 0} <- copy_dev(Path.join(src, kernel), Path.join(d, "kernel")),
         {_, 0} <- copy_dev(Path.join(src, "rootfs.ext4"), Path.join(d, "rootfs.ext4")),
         :ok <- File.chmod(Path.join(d, "kernel"), 0o444),
         :ok <- File.chmod(Path.join(d, "rootfs.ext4"), 0o440),
         :ok <- File.write(Path.join(d, "ready"), "") do
      report_prepared(config, image.id)
    else
      other ->
        report(image.id, "failed", 0, "copying the development image failed: #{inspect(other)}")
        {:error, "image_failed", "copying the development image failed"}
    end
  end

  # A clone where the filesystem can (APFS, XFS), a copy where it can't:
  # GNU cp's -c is SELinux contexts, not clonefile.
  defp copy_dev(src, dest) do
    args =
      case :os.type() do
        {:unix, :darwin} -> ["-c", src, dest]
        _ -> ["--reflink=auto", src, dest]
      end

    System.cmd("cp", args, stderr_to_stdout: true)
  end

  # An image laid out here: ready, or failed with why this box can't
  # boot it. Kept either way; an image.remove takes it.
  defp report_prepared(config, image_id) do
    case usable(config, image_id) do
      :ok ->
        report(image_id, "ready", 100, nil)
        :ok

      {:error, why} ->
        report(image_id, "failed", 0, why)
        {:error, "image_unusable", why}
    end
  end

  @doc false
  def report(id, state, progress, error) do
    {:ok, event} =
      CrewProtocol.Event.new("image.state", %{
        image_id: id,
        state: state,
        progress: progress,
        error: error && error |> Text.scrub() |> Text.cut(1024) |> elem(0)
      })

    CrewAgent.Outbox.push(event)
  end
end
