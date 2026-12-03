defmodule CrewAgent.Images.KernelTest do
  @moduledoc """
  Whether a guest kernel has a PVH entry (`CrewAgent.Images.Kernel`),
  read from small ELF files built here: only the headers and the notes
  are read, and nothing in the file makes it raise.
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

  test "finds Xen's PHYS32_ENTRY note", ctx do
    assert Kernel.pvh?(file(ctx, kernel(pvh: true)))
  end

  test "finds it in notes aligned to 8 bytes", ctx do
    assert Kernel.pvh?(file(ctx, kernel(pvh: true, align: 8)))
  end

  test "a kernel without it has no PVH entry, whatever other notes it has", ctx do
    refute Kernel.pvh?(file(ctx, kernel(pvh: false)))
    # The type alone isn't the note: it's Xen's.
    refute Kernel.pvh?(file(ctx, kernel(notes: [{"GNU", 18, <<1, 2, 3, 4>>}])))
    refute Kernel.pvh?(file(ctx, kernel(notes: [])))
  end

  test "a file cut short anywhere has no PVH entry", ctx do
    whole = kernel(pvh: true)

    for size <- [0, 3, 16, 63, 64, 100, 64 + 56 + 10, byte_size(whole) - 257] do
      refute Kernel.pvh?(file(ctx, binary_part(whole, 0, size))), "#{size} bytes"
    end
  end

  test "what isn't a little-endian ELF64 file has no PVH entry", ctx do
    refute Kernel.pvh?(file(ctx, "the image's kernel"))
    refute Kernel.pvh?(file(ctx, :binary.copy(<<0>>, 4096)))
    refute Kernel.pvh?(file(ctx, kernel(pvh: true, class: 1)))
    refute Kernel.pvh?(file(ctx, kernel(pvh: true, data: 2)))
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
          # A note segment past the end, or bigger than any kernel's.
          header_only(64, 56, 1) <> note_phdr(huge, 64),
          header_only(64, 56, 1) <> note_phdr(120, 0x7FFF_FFFF)
        ] do
      refute Kernel.pvh?(file(ctx, bytes))
    end
  end

  test "a note whose sizes run past its segment ends the search", ctx do
    bad = <<4::little-32, 0xFFFF_FFF0::little-32, 18::little-32, "Xen", 0>>
    bytes = header_only(64, 56, 1) <> note_phdr(120, byte_size(bad)) <> bad
    refute Kernel.pvh?(file(ctx, bytes))
  end
end
