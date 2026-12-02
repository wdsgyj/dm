"""Create a reference using the unchanged locked official standalone driver.

Only the four official Mach-O packaging sources are extracted, into test output.
The caller uses those unmodified sources to package the official AOT snapshot.
"""
import hashlib
import json
from pathlib import Path
import sys
import tarfile

def main():
    root, out = map(Path, sys.argv[1:])
    entry = next(e for e in json.loads((root / 'required/sources.lock.json').read_text())['sources'] if e['id'] == 'dart-sdk')
    archive = root / 'required' / entry['archive']
    with archive.open('rb') as stream:
        digest = hashlib.sha256()
        for chunk in iter(lambda: stream.read(1024 * 1024), b''):
            digest.update(chunk)
        assert digest.hexdigest() == entry['sha256']
    names = ['dart2native_macho.dart', 'macho.dart', 'src/generate_utils.dart', 'src/macho_utils.dart']
    with tarfile.open(archive) as package:
        for name in names:
            target = out / 'official-packaging' / name
            target.parent.mkdir(parents=True, exist_ok=True)
            target.write_bytes(package.extractfile('pkg/dart2native/lib/' + name).read())
        target = out / 'main_options.h'
        target.write_bytes(package.extractfile('runtime/bin/main_options.h').read())
    (out / 'package-reference.dart').write_text("import 'official-packaging/dart2native_macho.dart';\nFuture<void> main(List<String> a) => writeAppendedMachOExecutable(a[0], a[1], a[2]);\n")
    (out / 'reference.c').write_text('extern int dm_dartaotruntime_main(int, char**);\nint main(int argc, char** argv) { return dm_dartaotruntime_main(argc, argv); }\n')


if __name__ == "__main__":
    main()
