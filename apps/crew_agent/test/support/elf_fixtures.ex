defmodule CrewAgent.ElfFixtures do
  @moduledoc """
  Small ELF64 files standing in for a guest kernel (`vmlinux`): an ELF
  header, program headers, and a PT_NOTE segment holding the given
  notes. `kernel(pvh: true)` carries Xen's PHYS32_ENTRY note, the PVH
  entry Cloud Hypervisor boots an x86-64 kernel at.
  """

  @pt_load 1
  @pt_note 4
  @phys32_entry 18

  @doc """
  An ELF64 little-endian executable. Options: `:pvh` (a Xen
  PHYS32_ENTRY note, default true), `:notes` (`{name, type, desc}`
  notes, in place of the default ones), `:align` (the notes' alignment,
  4 or 8), `:class` (2 is ELF64, 1 ELF32) and `:data` (1 little-endian,
  2 big-endian).
  """
  def kernel(opts \\ []) do
    notes =
      Keyword.get_lazy(opts, :notes, fn ->
        [{"Linux", 6, "6.18.60"}, {"GNU", 3, :binary.copy(<<0xAB>>, 20)}] ++
          if Keyword.get(opts, :pvh, true),
            do: [{"Xen", @phys32_entry, <<0x0100_0000::little-32>>}, {"Xen", 2, "linux"}],
            else: [{"Xen", 2, "linux"}]
      end)

    align = Keyword.get(opts, :align, 4)
    note_bytes = IO.iodata_to_binary(Enum.map(notes, &note(&1, align)))
    code = :binary.copy(<<0x90>>, 256)

    phnum = 2
    phoff = 64
    note_off = phoff + phnum * 56
    code_off = note_off + byte_size(note_bytes)

    phdrs =
      phdr(@pt_load, code_off, byte_size(code), 0x1000) <>
        phdr(@pt_note, note_off, byte_size(note_bytes), align)

    header(opts, phoff, phnum) <> phdrs <> note_bytes <> code
  end

  @doc "An ELF header with the given e_phoff, e_phentsize and e_phnum, and nothing after it."
  def header_only(phoff, phentsize, phnum),
    do: header([phentsize: phentsize], phoff, phnum)

  @doc "A PT_NOTE program header at `offset`, `size` bytes."
  def note_phdr(offset, size), do: phdr(@pt_note, offset, size, 4)

  defp header(opts, phoff, phnum) do
    class = Keyword.get(opts, :class, 2)
    data = Keyword.get(opts, :data, 1)
    phentsize = Keyword.get(opts, :phentsize, 56)

    <<0x7F, "ELF", class, data, 1, 0, 0::64, 2::little-16, 62::little-16, 1::little-32,
      0x0100_0000::little-64, phoff::little-64, 0::little-64, 0::little-32, 64::little-16,
      phentsize::little-16, phnum::little-16, 64::little-16, 0::little-16, 0::little-16>>
  end

  defp phdr(type, offset, size, align) do
    <<type::little-32, 4::little-32, offset::little-64, 0::little-64, 0::little-64,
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

  defp pad(bin, align) do
    n = rem(align - rem(byte_size(bin), align), align)
    bin <> <<0::size(n * 8)>>
  end
end
