defmodule CrewAgent.Images.Kernel do
  @moduledoc """
  Whether Cloud Hypervisor boots a guest kernel on x86-64 at its PVH
  entry point, which the kernel names in a PT_NOTE segment: Xen's
  `XEN_ELFNOTE_PHYS32_ENTRY` (note name "Xen", type 18), present when
  it's built with `CONFIG_PVH`. Guest images up to 0.3.2 were built
  without it, for Firecracker, which starts the kernel at its ELF entry.

  Cloud Hypervisor v54.1 loads the kernel with linux-loader 0.14.0's
  `Elf::load`, and these are its rules:

  - the ELF header: the magic, little-endian, `e_phentsize` exactly 56,
    `e_phoff` past the header and `e_entry` at 1 MiB or above
    (HIGH_RAM_START). The class isn't looked at: the header is read as
    ELF64's.
  - every one of the `e_phnum` program headers is read whole, in turn;
  - a PT_LOAD with bytes in the file is read whole;
  - each PT_NOTE is walked for the note (`parse_elf_note`), and the last
    one's answer is the one it boots by. The walk starts with a seek to
    its `p_offset`, empty segment or not, which fails past i64's
    maximum (Rust's `File::seek` passes `lseek` an i64) and fails the
    load; a seek past the end of the file doesn't;
  - notes are read at 4-byte alignment, whatever the segment's
    `p_align`, one after another while the next starts inside the
    segment's `p_filesz`; one that starts there is read from the file
    wherever it ends;
  - a PHYS32_ENTRY note named "Xen" with under 4 bytes of descriptor, a
    note whose aligned sizes don't fit 32 bits, or anything that can't
    be read fails the load.

  When the ELF load fails Cloud Hypervisor tries the file as a bzImage,
  which it boots without PVH; Crew ships only an uncompressed ELF
  `vmlinux`, so that isn't followed here. Nor is whether the loadable
  segments fit the VM's memory, which depends on its size. And the walk
  gives up after 4096 notes, where a kernel has a dozen.

  The kernel is tens of MiB, so only the headers and the notes are
  read, and nothing in the file makes this raise.
  """

  import Bitwise

  @pt_load 1
  @pt_note 4
  @phys32_entry 18
  @ehdr_size 64
  @phdr_size 56
  @nhdr_size 12
  @note_align 4
  @high_ram_start 0x10_0000
  @max_notes 4096
  @u32_max 0xFFFF_FFFF
  @i64_max 0x7FFF_FFFF_FFFF_FFFF
  @u64_max 0xFFFF_FFFF_FFFF_FFFF

  @doc "Whether Cloud Hypervisor boots the ELF kernel at `path` at its PVH entry."
  @spec pvh?(Path.t()) :: boolean()
  def pvh?(path) do
    case :file.open(path, [:read, :raw, :binary]) do
      {:ok, fd} ->
        try do
          load(fd) == :present
        after
          :file.close(fd)
        end

      {:error, _} ->
        false
    end
  rescue
    _ -> false
  end

  # :present, :absent (the last note segment has no PVH note), :ignored
  # (there's none), or :error (the load fails).
  defp load(fd) do
    with {:ok, size} <- :file.position(fd, :eof),
         {:ok, phoff, phnum} <- header(fd),
         {:ok, table} <- read_exact(fd, phoff, phnum * @phdr_size) do
      Enum.reduce_while(phdrs(table), :ignored, &segment(fd, size, &1, &2))
    else
      _ -> :error
    end
  end

  defp header(fd) do
    case read_exact(fd, 0, @ehdr_size) do
      {:ok,
       <<0x7F, "ELF", _class, 1, _::binary-size(10), _type::16, _machine::16, _version::32,
         entry::little-64, phoff::little-64, _shoff::64, _flags::32, _ehsize::16,
         @phdr_size::little-16, phnum::little-16, _::binary>>}
      when entry >= @high_ram_start and phoff >= @ehdr_size ->
        {:ok, phoff, phnum}

      _ ->
        :error
    end
  end

  defp phdrs(table) do
    for <<type::little-32, _flags::32, offset::little-64, _vaddr::64, paddr::little-64,
          filesz::little-64, memsz::little-64, _align::64 <- table>>,
        do: {type, offset, filesz, paddr, memsz}
  end

  defp segment(_fd, size, {@pt_load, offset, filesz, paddr, memsz}, found) when filesz > 0 do
    if offset + filesz <= size and paddr + memsz <= @u64_max,
      do: {:cont, found},
      else: {:halt, :error}
  end

  defp segment(_fd, _size, {@pt_note, offset, _, _, _}, _found) when offset > @i64_max,
    do: {:halt, :error}

  defp segment(fd, _size, {@pt_note, offset, filesz, _, _}, _found) do
    case notes(fd, offset, filesz, 0, @max_notes) do
      :error -> {:halt, :error}
      found -> {:cont, found}
    end
  end

  defp segment(_fd, _size, _phdr, found), do: {:cont, found}

  defp notes(_fd, _offset, filesz, at, _left) when at >= filesz, do: :absent
  defp notes(_fd, _offset, _filesz, _at, 0), do: :error

  defp notes(fd, offset, filesz, at, left) do
    with {:ok, <<namesz::little-32, descsz::little-32, type::little-32>>} <-
           read_exact(fd, offset + at, @nhdr_size),
         {:ok, pvh?} <- xen?(fd, offset + at + @nhdr_size, type, namesz) do
      if pvh?,
        do: entry(fd, offset + at + @nhdr_size + align(namesz), descsz),
        else: next(fd, offset, filesz, at, left, namesz, descsz)
    else
      _ -> :error
    end
  end

  # Only a PHYS32_ENTRY note with a 4-byte name has its name read.
  defp xen?(fd, at, @phys32_entry, 4) do
    with {:ok, name} <- read_exact(fd, at, 4), do: {:ok, name == "Xen\0"}
  end

  defp xen?(_fd, _at, _type, _namesz), do: {:ok, false}

  defp next(fd, offset, filesz, at, left, namesz, descsz) do
    {name, desc} = {align(namesz), align(descsz)}

    if name > @u32_max or desc > @u32_max,
      do: :error,
      else: notes(fd, offset, filesz, at + @nhdr_size + name + desc, left - 1)
  end

  # The 32-bit entry address.
  defp entry(_fd, _at, descsz) when descsz < 4, do: :error

  defp entry(fd, at, _descsz) do
    case read_exact(fd, at, 4) do
      {:ok, _} -> :present
      :error -> :error
    end
  end

  defp align(n), do: n + @note_align - 1 &&& -@note_align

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
