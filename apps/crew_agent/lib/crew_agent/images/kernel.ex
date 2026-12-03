defmodule CrewAgent.Images.Kernel do
  @moduledoc """
  What a guest kernel offers Cloud Hypervisor. On x86-64 it loads an
  uncompressed ELF `vmlinux` and starts it only at its PVH entry point,
  which the kernel names in a PT_NOTE segment: Xen's
  `XEN_ELFNOTE_PHYS32_ENTRY` (note name "Xen", type 18), present when the
  kernel is built with `CONFIG_PVH`. Guest images up to 0.3.2 were built
  without it, for Firecracker, which starts the kernel at its ELF entry.

  The kernel is tens of MiB, so only the ELF header, the program headers
  and the note segments are read, each bounded, and nothing in the file
  makes this raise: anything that isn't a well-formed little-endian
  ELF64 file has no PVH entry.
  """

  import Bitwise

  @pt_note 4
  @phys32_entry 18
  @ehdr_size 64
  @phdr_size 56
  # vmlinux has a handful of program headers and a notes segment of a
  # few hundred bytes.
  @max_phnum 64
  @max_phentsize 256
  @max_note_bytes 64 * 1024

  @doc "Whether the ELF file at `path` has Xen's PHYS32_ENTRY note, the PVH entry."
  @spec pvh?(Path.t()) :: boolean()
  def pvh?(path) do
    case :file.open(path, [:read, :raw, :binary]) do
      {:ok, fd} ->
        try do
          find_pvh(fd)
        after
          :file.close(fd)
        end

      {:error, _} ->
        false
    end
  rescue
    _ -> false
  end

  defp find_pvh(fd) do
    with {:ok, phoff, phentsize, phnum} <- header(fd),
         {:ok, table} <- read_exact(fd, phoff, phentsize * phnum) do
      table
      |> phdrs(phentsize)
      |> Enum.any?(&note_segment_has_pvh?(fd, &1))
    else
      _ -> false
    end
  end

  # e_ident: the magic, ELFCLASS64, ELFDATA2LSB; then e_phoff, e_phentsize
  # and e_phnum.
  defp header(fd) do
    case read_exact(fd, 0, @ehdr_size) do
      {:ok,
       <<0x7F, "ELF", 2, 1, _::binary-size(10), _type::16, _machine::16, _version::32, _entry::64,
         phoff::little-64, _shoff::64, _flags::32, _ehsize::16, phentsize::little-16,
         phnum::little-16, _::binary>>}
      when phentsize >= @phdr_size and phentsize <= @max_phentsize and phnum in 1..@max_phnum ->
        {:ok, phoff, phentsize, phnum}

      _ ->
        :error
    end
  end

  defp phdrs(table, phentsize) do
    for <<entry::binary-size(^phentsize) <- table>>,
        <<@pt_note::little-32, _flags::32, offset::little-64, _vaddr::64, _paddr::64,
          filesz::little-64, _memsz::64, align::little-64, _::binary>> <- [entry],
        do: {offset, filesz, align}
  end

  defp note_segment_has_pvh?(fd, {offset, size, align}) do
    size <= @max_note_bytes and
      case read_exact(fd, offset, size) do
        {:ok, notes} -> pvh_note?(notes, if(align == 8, do: 8, else: 4))
        _ -> false
      end
  end

  # Each note: namesz, descsz and type, then the name and the descriptor,
  # each padded to the segment's alignment. A note whose sizes run past
  # the segment ends the search.
  defp pvh_note?(<<namesz::little-32, descsz::little-32, type::little-32, rest::binary>>, align) do
    name_len = pad(namesz, align)
    desc_len = pad(descsz, align)

    case rest do
      <<name::binary-size(^name_len), desc::binary-size(^desc_len), more::binary>> ->
        (type == @phys32_entry and binary_part(name, 0, namesz) == "Xen\0" and descsz >= 4 and
           byte_size(desc) >= 4) or pvh_note?(more, align)

      _ ->
        false
    end
  end

  defp pvh_note?(_notes, _align), do: false

  defp pad(n, align), do: n + align - 1 &&& -align

  # Exactly `size` bytes at `offset`, or :error: a file cut short is no
  # better than one without the note.
  defp read_exact(_fd, _offset, 0), do: {:ok, <<>>}

  defp read_exact(fd, offset, size) when offset >= 0 and offset + size <= 1 <<< 62 do
    case :file.pread(fd, offset, size) do
      {:ok, data} when byte_size(data) == size -> {:ok, data}
      _ -> :error
    end
  end

  defp read_exact(_fd, _offset, _size), do: :error
end
