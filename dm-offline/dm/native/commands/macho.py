"""Expose selected C entry symbols after localizing a Mach-O command module."""
import struct

def expose(path, names):
    data = bytearray(path.read_bytes())
    if struct.unpack_from('<I', data)[0] != 0xfeedfacf:
        raise ValueError('Expected a 64-bit little-endian Mach-O object')
    offset = 32
    symbols = None
    for _ in range(struct.unpack_from('<I', data, 16)[0]):
        command, size = struct.unpack_from('<II', data, offset)
        if command == 2:  # LC_SYMTAB
            symbols = struct.unpack_from('<IIII', data, offset + 8)
        offset += size
    if symbols is None:
        raise ValueError('Missing Mach-O symbol table')
    symoff, count, stroff, strsize = symbols
    found = set()
    for index in range(count):
        pos = symoff + 16 * index
        # N_STAB entries describe debugging information (for example N_FUN).
        # Their strings can equal an external function's linkage name, but they
        # are not linker definitions and must never be edited or counted.
        if data[pos + 4] & 0xe0:
            continue
        name_offset = struct.unpack_from('<I', data, pos)[0]
        if name_offset >= strsize:
            raise ValueError('Invalid Mach-O string offset')
        start = stroff + name_offset
        end = data.index(0, start, stroff + strsize)
        name = bytes(data[start:end]).decode('utf-8')
        if name not in names:
            continue
        if name in found or not (data[pos + 4] & 0x0e):
            raise ValueError('Missing/duplicate definition: ' + name)
        # N_PEXT is visibility, separate from N_EXT binding. LLVM objcopy's
        # Mach-O globalize/visibility switches do not clear this flag.
        data[pos + 4] = (data[pos + 4] | 0x01) & ~0x10
        found.add(name)
    if found != set(names):
        raise ValueError('Missing definitions: ' + repr(set(names) - found))
    path.write_bytes(data)
