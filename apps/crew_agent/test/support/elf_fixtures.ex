defmodule CrewAgent.ElfFixtures do
  @moduledoc """
  Small ELF64 files standing in for a guest kernel (`vmlinux`): an ELF
  header, program headers, PT_NOTE segments holding the given notes, and
  a PT_LOAD segment of code at the end of the file. `kernel(pvh: true)`
  carries Xen's PHYS32_ENTRY note, the PVH entry Cloud Hypervisor boots
  an x86-64 kernel at.
  """

  import Bitwise

  @pt_null 0
  @pt_load 1
  @pt_note 4
  @phys32_entry 18

  @doc """
  An ELF64 little-endian executable. Options:

  - `:pvh`: a Xen PHYS32_ENTRY note among the default notes (default true);
  - `:notes`: `{name, type, desc}` notes, in place of the default ones;
  - `:segments`: a list of such note lists, one PT_NOTE segment each, in
    place of `:notes`' one;
  - `:align`: what the notes are padded to (4 or 8; default 4), and
    `:p_align`, the note segments' p_align (default `:align`);
  - `:note_filesz`: the note segments' p_filesz, in place of their size;
  - `:null_phdrs`: PT_NULL program headers ahead of the others;
  - `:entry`, `:phentsize`, `:class` (2 is ELF64, 1 ELF32) and `:data`
    (1 little-endian, 2 big-endian), for the ELF header.
  """
  def kernel(opts \\ []) do
    align = Keyword.get(opts, :align, 4)
    p_align = Keyword.get(opts, :p_align, align)
    phentsize = Keyword.get(opts, :phentsize, 56)

    segments =
      Keyword.get_lazy(opts, :segments, fn ->
        [Keyword.get_lazy(opts, :notes, fn -> default_notes(opts) end)]
      end)

    note_bins =
      Enum.map(segments, fn notes -> IO.iodata_to_binary(Enum.map(notes, &note(&1, align))) end)

    code = :binary.copy(<<0x90>>, 256)
    nulls = Keyword.get(opts, :null_phdrs, 0)
    phnum = nulls + 1 + length(note_bins)
    phoff = 64

    {note_phdrs, code_off} =
      Enum.map_reduce(note_bins, phoff + phnum * phentsize, fn bin, off ->
        filesz = Keyword.get(opts, :note_filesz, byte_size(bin))
        {phdr(@pt_note, off, filesz, p_align), off + byte_size(bin)}
      end)

    phdrs =
      List.duplicate(phdr(@pt_null, 0, 0, 0), nulls) ++
        [phdr(@pt_load, code_off, byte_size(code), 0x1000) | note_phdrs]

    IO.iodata_to_binary([
      header(opts, phoff, phnum),
      Enum.map(phdrs, &pad_to(&1, phentsize)),
      note_bins,
      code
    ])
  end

  defp default_notes(opts) do
    [{"Linux", 6, "6.18.60"}, {"GNU", 3, :binary.copy(<<0xAB>>, 20)}] ++
      if Keyword.get(opts, :pvh, true),
        do: [pvh_note(), {"Xen", 2, "linux"}],
        else: [{"Xen", 2, "linux"}]
  end

  @doc "Xen's PHYS32_ENTRY note, with a 32-bit entry address."
  def pvh_note, do: {"Xen", @phys32_entry, <<0x0100_0000::little-32>>}

  @doc "An ELF header with the given e_phoff, e_phentsize and e_phnum, and nothing after it."
  def header_only(phoff, phentsize, phnum),
    do: header([phentsize: phentsize], phoff, phnum)

  @doc "A PT_NOTE program header at `offset`, `size` bytes."
  def note_phdr(offset, size), do: phdr(@pt_note, offset, size, 4)

  defp header(opts, phoff, phnum) do
    class = Keyword.get(opts, :class, 2)
    data = Keyword.get(opts, :data, 1)
    phentsize = Keyword.get(opts, :phentsize, 56)
    entry = Keyword.get(opts, :entry, 0x0100_0000)

    <<0x7F, "ELF", class, data, 1, 0, 0::64, 2::little-16, 62::little-16, 1::little-32,
      entry::little-64, phoff::little-64, 0::little-64, 0::little-32, 64::little-16,
      phentsize::little-16, phnum::little-16, 64::little-16, 0::little-16, 0::little-16>>
  end

  defp phdr(type, offset, size, align) do
    <<type::little-32, 4::little-32, offset::little-64, 0::little-64, 0x0100_0000::little-64,
      size::little-64, size::little-64, align::little-64>>
  end

  defp note({name, type, desc}, align) do
    name = name <> <<0>>

    [
      <<byte_size(name)::little-32, byte_size(desc)::little-32, type::little-32>>,
      pad(name, align),
      pad(desc, align)
    ]
  end

  defp pad(bin, align), do: pad_to(bin, byte_size(bin) + align - 1 &&& -align)

  defp pad_to(bin, size) when byte_size(bin) >= size, do: bin
  defp pad_to(bin, size), do: bin <> <<0::size((size - byte_size(bin)) * 8)>>
end
