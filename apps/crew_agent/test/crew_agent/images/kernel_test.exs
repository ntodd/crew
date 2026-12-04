defmodule CrewAgent.Images.KernelTest do
  @moduledoc """
  Whether Cloud Hypervisor v54.1 boots a guest kernel at its PVH entry
  (`CrewAgent.Images.Kernel`), read from small ELF files built here by
  linux-loader 0.14.0's rules: only the headers and the notes are read,
  and nothing in the file makes it raise.
  """
  use ExUnit.Case, async: true

  import CrewAgent.ElfFixtures

  alias CrewAgent.Images.Kernel

  setup do
    dir = Path.join(System.tmp_dir!(), "crew-kernel-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf(dir) end)
    %{dir: dir}
  end

  defp file(ctx, bytes) do
    path = Path.join(ctx.dir, "kernel-#{System.unique_integer([:positive])}")
    File.write!(path, bytes)
    path
  end

  defp pvh?(ctx, bytes), do: Kernel.pvh?(file(ctx, bytes))

  # Overwrites `size` bytes of `bin` at `at` with `value`, little-endian.
  defp patch(bin, at, size, value) do
    <<head::binary-size(^at), _::binary-size(^size), tail::binary>> = bin
    head <> <<value::little-size(size * 8)>> <> tail
  end

  test "finds Xen's PHYS32_ENTRY note", ctx do
    assert pvh?(ctx, kernel(pvh: true))
  end

  test "a kernel without it has no PVH entry, whatever other notes it has", ctx do
    refute pvh?(ctx, kernel(pvh: false))
    # The type alone isn't the note: it's Xen's.
    refute pvh?(ctx, kernel(notes: [{"GNU", 18, <<1, 2, 3, 4>>}]))
    refute pvh?(ctx, kernel(notes: []))
    # Without a PT_NOTE segment, the loader doesn't look for one.
    refute pvh?(ctx, kernel(segments: []))
  end

  # The loader sets what it found at each PT_NOTE segment in turn, so
  # the last one's is what it boots by.
  test "the last note segment decides", ctx do
    build_id = [{"GNU", 3, :binary.copy(<<0xAB>>, 20)}]
    refute pvh?(ctx, kernel(segments: [[pvh_note()], build_id]))
    assert pvh?(ctx, kernel(segments: [build_id, [pvh_note()]]))
    refute pvh?(ctx, kernel(segments: [[pvh_note()], []]))
  end

  # It seeks to each PT_NOTE's p_offset before it looks at the size, and
  # Rust's File::seek takes the offset as an i64: one past i64::MAX
  # fails the load, empty segment or not. Up to it, a seek past the end
  # of the file is fine, and an empty segment there has no note.
  test "a note segment whose offset can't be sought fails the load", ctx do
    whole = kernel(segments: [[], [pvh_note()]])
    first_note_offset = 64 + 56 + 8
    refute pvh?(ctx, patch(whole, first_note_offset, 8, 0xFFFF_FFFF_FFFF_FFFF))
    refute pvh?(ctx, patch(whole, first_note_offset, 8, 0x8000_0000_0000_0000))
    assert pvh?(ctx, patch(whole, first_note_offset, 8, 0x7FFF_FFFF_FFFF_FFFF))
  end

  # Whatever the segment's p_align: ELF notes are 4-byte aligned, and
  # the loader reads them so.
  test "reads the notes at 4-byte alignment", ctx do
    assert pvh?(ctx, kernel(pvh: true, align: 4, p_align: 8))
    # Laid out at 8, the GNU note's padding throws the walk off.
    refute pvh?(ctx, kernel(pvh: true, align: 8))
  end

  # The walk stops at a note that starts past the segment's p_filesz;
  # one that starts inside it is read from the file, wherever it ends.
  test "reads a note that starts inside its segment from the file", ctx do
    assert pvh?(ctx, kernel(notes: [pvh_note()], note_filesz: 1))
    refute pvh?(ctx, kernel(notes: [{"Linux", 6, "6.18.60"}, pvh_note()], note_filesz: 28))
  end

  test "a PHYS32_ENTRY note without a 32-bit entry fails the load, whatever follows", ctx do
    refute pvh?(ctx, kernel(notes: [{"Xen", 18, <<1, 2>>}, pvh_note()]))
  end

  test "a note segment that can't be read fails the load, even after a PVH one", ctx do
    bad = [{"Linux", 6, "6.18.60"}]
    whole = kernel(segments: [[pvh_note()], bad])
    # The second segment's first note's namesz, past what 32 bits hold
    # once aligned.
    second_note = 64 + 3 * 56 + 20
    refute pvh?(ctx, patch(whole, second_note, 4, 0xFFFF_FFFD))
    # And its p_offset past the end of the file.
    refute pvh?(ctx, patch(whole, 64 + 2 * 56 + 8, 8, byte_size(whole) + 4096))
  end

  test "e_phentsize must be ELF64's, 56", ctx do
    refute pvh?(ctx, kernel(pvh: true, phentsize: 64))
  end

  # Program headers inside the ELF header: the loader refuses e_phoff
  # under 64, though this table reads as a PT_NULL and then the real
  # ones.
  test "e_phoff must be past the ELF header", ctx do
    whole = kernel(pvh: true)
    refute pvh?(ctx, whole |> patch(32, 8, 8) |> patch(56, 2, 3))
  end

  # HIGH_RAM_START: Cloud Hypervisor loads nothing that starts below it.
  test "e_entry must be at 1 MiB or above", ctx do
    assert pvh?(ctx, kernel(pvh: true, entry: 0x10_0000))
    refute pvh?(ctx, kernel(pvh: true, entry: 0xF_FFFF))
  end

  # The loader reads the header as ELF64's without looking at the class,
  # so neither does this.
  test "the ELF class isn't looked at", ctx do
    assert pvh?(ctx, kernel(pvh: true, class: 1))
  end

  test "takes as many program headers as e_phnum says", ctx do
    assert pvh?(ctx, kernel(pvh: true, null_phdrs: 100))
  end

  test "takes a note segment bigger than 64 KiB", ctx do
    assert pvh?(ctx, kernel(notes: [{"Linux", 6, :binary.copy("x", 70_000)}, pvh_note()]))
  end

  # A bound of Crew's own, past any kernel's dozen notes: a walk that
  # long is no kernel.
  test "stops after 4096 notes", ctx do
    refute pvh?(ctx, kernel(notes: List.duplicate({"", 0, ""}, 4096) ++ [pvh_note()]))
    assert pvh?(ctx, kernel(notes: List.duplicate({"", 0, ""}, 4000) ++ [pvh_note()]))
  end

  test "a file cut short anywhere has no PVH entry", ctx do
    whole = kernel(pvh: true)

    # The last is inside the PT_LOAD segment, which the loader reads whole.
    for size <- [
          0,
          3,
          16,
          63,
          64,
          100,
          64 + 56 + 10,
          byte_size(whole) - 257,
          byte_size(whole) - 1
        ] do
      refute pvh?(ctx, binary_part(whole, 0, size)), "#{size} bytes"
    end
  end

  test "what isn't a little-endian ELF64 file has no PVH entry", ctx do
    refute pvh?(ctx, "the image's kernel")
    refute pvh?(ctx, :binary.copy(<<0>>, 4096))
    refute pvh?(ctx, kernel(pvh: true, data: 2))
    refute Kernel.pvh?(Path.join(ctx.dir, "missing"))
    refute Kernel.pvh?(ctx.dir)
  end

  test "offsets and counts past the file or past the limits are refused, not followed", ctx do
    huge = 0xFFFF_FFFF_FFFF_FFF0

    for bytes <- [
          # Program headers past the end of the file, or 64 Ki of them.
          header_only(huge, 56, 2),
          header_only(64, 56, 0xFFFF),
          # Program headers too small to be ELF64's.
          header_only(64, 8, 2),
          # A note segment past the end, or bigger than the file.
          header_only(64, 56, 1) <> note_phdr(huge, 64),
          header_only(64, 56, 1) <> note_phdr(120, 0x7FFF_FFFF)
        ] do
      refute pvh?(ctx, bytes)
    end
  end

  test "a PVH note whose descriptor isn't in the file has no PVH entry", ctx do
    bad = <<4::little-32, 0xFFFF_FFF0::little-32, 18::little-32, "Xen", 0>>
    refute pvh?(ctx, header_only(64, 56, 1) <> note_phdr(120, byte_size(bad)) <> bad)
  end
end
