"""Execute the actual Kotlin/Groovy property readers against UTF-8 paths."""
import json
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / 'tools'))
from import_flutter import ROOT
from gradle_distribution import wrapper_directory


class GradleUnicodeTest(unittest.TestCase):
    def test_real_readers_preserve_unicode_sdk_paths(self):
        flutter = ROOT / 'build/workspace/flutter'
        entry = json.loads((ROOT / 'required/gradle.lock.json').read_text())
        distribution = (ROOT / 'build/sdk/flutter/bin/cache/fm-gradle-home' /
                        wrapper_directory(entry) / ('gradle-' + entry['version']))
        java = flutter / 'engine/src/flutter/third_party/java/openjdk/Contents/Home/bin/java'
        classpath = str(distribution / 'lib/*')
        readers = [
            ('templates/app/android.tmpl/settings.gradle.kts.tmpl', 'kotlin'),
            ('gradle/src/main/kotlin/FlutterAppPluginLoaderPlugin.kt', 'kotlin'),
            ('templates/module/android/host_app_ephemeral/settings.gradle.tmpl', 'groovy'),
        ]
        with tempfile.TemporaryDirectory(prefix='fm-properties-') as temporary:
            directory = Path(temporary)
            expected = str(directory / 'SDK 中文😀')
            (directory / 'local.properties').write_text('flutter.sdk=' + expected + '\n', encoding='utf-8')
            for index, (name, language) in enumerate(readers):
                with self.subTest(reader=name):
                    source = (flutter / 'packages/flutter_tools' / name).read_text()
                    reader = next(line.strip() for line in source.splitlines()
                                  if 'properties.load(it)' in line)
                    if language == 'kotlin':
                        code = ('import java.io.File\nimport java.util.Properties\n'
                                'fun main(args: Array<String>) {\n'
                                'fun file(name: String) = File(args[0], name)\n'
                                'val properties = Properties()\n'
                                'val localPropertiesFile = file("local.properties")\n' + reader + '\n'
                                'check(properties.getProperty("flutter.sdk") == args[1])\n}\n')
                        script = directory / 'Reader.kt'
                        script.write_text(code)
                        out = directory / ('classes' + str(index))
                        self.run_checked([java, '-cp', classpath, 'org.jetbrains.kotlin.cli.jvm.K2JVMCompiler',
                                          '-no-stdlib', '-no-reflect', '-classpath',
                                          str(distribution / 'lib/kotlin-stdlib-2.2.0.jar'),
                                          '-d', out, script])
                        self.run_checked([java, '-cp', str(out) + ':' + classpath, 'ReaderKt', directory, expected])
                    else:
                        script = directory / 'Reader.groovy'
                        script.write_text('def file(String name) { new File(args[0], name) }\n'
                                          'def properties = new Properties()\n' + reader + '\n'
                                          'assert properties.getProperty("flutter.sdk") == args[1]\n')
                        self.run_checked([java, '-cp', classpath, 'groovy.ui.GroovyMain', script, directory, expected])

    def run_checked(self, command):
        result = subprocess.run([str(p) for p in command], capture_output=True, text=True)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)


if __name__ == '__main__':
    unittest.main()
