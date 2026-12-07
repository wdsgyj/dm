import 'dart:ffi';

import 'package:analyzer/src/dart/analysis/experiments.dart';
import 'package:args/args.dart';
import 'package:vm/kernel_front_end.dart' as frontend;

import 'util.dart';
import 'pipeline_extensions.dart';

const targets = {
  'macos-arm64': ('macosx', 'arm64-apple-macos14.0', 'macos'),
  'ios-arm64': ('iphoneos', 'arm64-apple-ios15.0', 'ios'),
  'ios-simulator-arm64': (
    'iphonesimulator',
    'arm64-apple-ios15.0-simulator',
    'ios',
  ),
  'android-arm64': ('', 'aarch64-linux-android24', 'android'),
  'ohos-arm64': ('', 'aarch64-linux-ohos', 'linux'),
};

const executableTargets = {'macos-arm64', 'android-arm64', 'ohos-arm64'};

String get hostTarget => switch (Abi.current()) {
  Abi.macosArm64 => 'macos-arm64',
  Abi.androidArm64 => 'android-arm64',
  _ => Abi.current().toString().replaceAll('_', '-'),
};

ArgParser buildParser() => ArgParser()
  ..addOption(
    'C',
    defaultsTo: '.',
    help: 'Project directory containing pubspec.yaml; does not change cwd.',
  )
  ..addOption(
    'o',
    defaultsTo: './build',
    help: 'Build root: artifacts, analysis/, symbols/, logs/ and temporary work/. Relative to caller.',
  )
  ..addOption('target', allowed: targets.keys, defaultsTo: hostTarget)
  ..addOption('buildmode', allowed: ['exe', 'c-archive'], defaultsTo: 'exe')
  ..addOption('mode', allowed: ['profile', 'release'], defaultsTo: 'release')
  ..addFlag(
    'v',
    negatable: false,
    help: 'Show stage arguments, output and timings.',
  )
  ..addMultiOption(
    'ldflags',
    splitCommas: false,
    help: 'Additional clang++ link arguments (exe only); repeatable.',
  )
  ..addMultiOption(
    'sflags',
    splitCommas: false,
    help: 'Additional AOT backend arguments; repeatable.',
  )
  ..addMultiOption(
    'kflags',
    splitCommas: false,
    help: 'Additional Kernel frontend arguments; repeatable.',
  )
  ..addMultiOption('pipeline', splitCommas: false, help: pipelineOptionHelp)
  ..addOption(
    'packages',
    help: 'Explicit package_config.json; run dart pub get first.',
  )
  ..addOption('sdk', hide: true, help: 'Maintainer bootstrap link resources.')
  ..addFlag('link-tools', negatable: false, hide: true)
  ..addFlag('bundle-sdk', negatable: false, hide: true)
  ..addFlag(
    'obfuscate',
    help: 'Obfuscate Dart names (default: on in release, off in profile). Use -no-obfuscate to disable.',
  )
  ..addOption('debug-info', help: 'Directory for .dmsym Dart symbol bundles.')
  ..addMultiOption(
    'native-library',
    splitCommas: false,
    help: 'Native static archive merged into the program.',
  )
  ..addMultiOption(
    'export-symbol',
    splitCommas: false,
    help: 'Native C symbol retained/exported for FFI.',
  )
  ..addFlag('help', negatable: false);

String get buildUsage =>
    'Usage: dmr build [options]\n'
    'Native toolchains are discovered automatically from environment and installed SDKs.\n'
    '${buildParser().usage.replaceAllMapped(RegExp(r"--(?=[A-Za-z\[])"), (_) => "-")}';

ArgResults parseBuildOptions(Iterable<String> raw) {
  final parser = buildParser();
  final input = raw.toList(), normalized = <String>[];
  for (var i = 0; i < input.length; ++i) {
    final arg = input[i];
    if (!arg.startsWith('-') || arg.startsWith('--') || arg == '-') {
      fail(
        'Invalid build option: $arg. Use single-dash options; see dmr build -help.',
      );
    }
    final equal = arg.indexOf('=');
    var name = arg.substring(1, equal < 0 ? arg.length : equal);
    if (['ndk', 'ohos-sdk'].contains(name)) {
      fail(
        '-$name is no longer supported; native toolchains are discovered automatically. '
        'Use Android/OHOS environment variables for a custom installation.',
      );
    }
    if (name == 'h') name = 'help';
    final option = parser.options[name == 'no-obfuscate' ? 'obfuscate' : name];
    if (option == null)
      fail('Unknown build option: $arg. Use dmr build -help.');
    if (option.isFlag) {
      if (equal >= 0) fail('Flag -$name does not take a value');
      normalized.add('--$name');
    } else {
      String value;
      if (equal >= 0) {
        value = arg.substring(equal + 1);
      } else {
        if (++i == input.length) fail('Missing value for -$name');
        value = input[i];
      }
      normalized.add('--$name=$value');
    }
  }
  final result = parser.parse(normalized);
  if (result['help']) return result;
  if (result['buildmode'] == 'c-archive' && result.wasParsed('ldflags')) {
    fail('-ldflags requires -buildmode exe; c-archive has no final link step.');
  }
  if (result['buildmode'] == 'exe' &&
      !executableTargets.contains(result['target'])) {
    fail(
      '-buildmode exe supports only macOS, Android and OHOS; use -buildmode c-archive for this target.',
    );
  }
  validateKernelFlags(extraFlags(result, 'kflags'));
  validateSnapshotFlags(extraFlags(result, 'sflags'));
  validateLinkFlags(extraFlags(result, 'ldflags'));
  resolvePipelineExtensions(result['pipeline'] as List<String>);
  return result;
}

List<String> extraFlags(ArgResults args, String name) => [
  for (final text in args[name] as List<String>) ...splitFlags(text, '-$name'),
];

// POSIX-style token boundaries only: no shell, variable, glob or command expansion.
List<String> splitFlags(String text, String option) {
  if (text.contains('\u0000')) fail('$option contains NUL');
  final result = <String>[];
  var token = StringBuffer(), quote = '', started = false;
  for (var i = 0; i < text.length; ++i) {
    final c = text[i];
    if (c == '\\' && quote != "'") {
      if (++i == text.length) fail('$option ends with an incomplete escape');
      final next = text[i];
      if (quote == '"' && !['"', '\\', r'$', '`', '\n'].contains(next))
        token.write('\\');
      if (next != '\n') {
        token.write(next);
        started = true;
      }
    } else if (quote.isNotEmpty) {
      if (c == quote) {
        quote = '';
      } else {
        token.write(c);
      }
    } else if (c == "'" || c == '"') {
      quote = c;
      started = true;
    } else if (RegExp(r'\s').hasMatch(c)) {
      if (started) {
        result.add(token.toString());
        token = StringBuffer();
        started = false;
      }
    } else {
      token.write(c);
      started = true;
    }
  }
  if (quote.isNotEmpty) fail('$option contains an unclosed quote');
  if (started) result.add(token.toString());
  return result;
}

void validateKernelFlags(List<String> flags) {
  final options = frontend.createCompilerArgParser().parse(flags);
  if (options.rest.isNotEmpty)
    fail('-kflags cannot specify another entry file or -- delimiter');
  const managed = {
    'platform',
    'packages',
    'output',
    'aot',
    'target',
    'target-os',
    'support-mirrors',
    'enable-asserts',
    'native-assets',
    'from-dill',
    'link-platform',
    'minimal-kernel',
    'split-output-by-packages',
    'filesystem-root',
    'filesystem-scheme',
    'source',
    'embed-sources',
    'invocation-modes',
    'help',
  };
  for (final name in managed) {
    if (options.wasParsed(name))
      fail('-kflags: $name is managed by dmr build; use its build options.');
  }
  final experiments = options['enable-experiment'] as List<String>? ?? [];
  for (final name in experiments.expand((e) => e.split(','))) {
    final feature = ExperimentStatus
        .knownFeatures[name.startsWith('no-') ? name.substring(3) : name];
    if (feature == null || feature.isExpired) fail('Unknown experiment: $name');
    if (!feature.channels.contains('stable'))
      fail('Experiment unavailable on stable channel: $name');
  }
  for (final value in options['define'] as List<String>) {
    if (value.split('=').first.startsWith('dart.vm.')) {
      fail('-kflags: dart.vm.* definitions are managed by dmr build.');
    }
  }
  if (flags.contains('--')) fail('-kflags cannot specify -- delimiter');
}

void validateSnapshotFlags(List<String> flags) {
  const managed = {
    'snapshot_kind',
    'assembly',
    'elf',
    'macho',
    'coff',
    'snapshot_data',
    'snapshot_text',
    'vm_snapshot_data',
    'vm_snapshot_instructions',
    'isolate_snapshot_data',
    'isolate_snapshot_instructions',
    'save_debugging_info',
    'save_obfuscation_map',
    'obfuscate',
    'strip',
    'dwarf_stack_traces',
    'help',
    'version',
    'precompilation',
    'product',
    'enable_asserts',
    'sound_null_safety',
    'null_safety',
    'precompiled_mode',
    'loading_unit_manifest',
    'optimization_counter_threshold',
  };
  for (final flag in flags) {
    if (!flag.startsWith('--') || flag == '--') {
      fail(
        '-sflags expects backend flags in --name or --name=value form: $flag',
      );
    }
    var name = flag.substring(2).split('=').first.replaceAll('-', '_');
    if (name.startsWith('no_')) name = name.substring(3);
    if (managed.contains(name) ||
        name.startsWith('target') ||
        name.startsWith('snapshot_')) {
      fail('-sflags: $flag conflicts with configuration managed by dmr build.');
    }
  }
}

void validateLinkFlags(List<String> flags) {
  const driver = {
    '-o',
    '--output',
    '-target',
    '--target',
    '-arch',
    '-isysroot',
    '--sysroot',
    '-m32',
    '-m64',
    '-c',
    '-S',
    '-E',
    '-shared',
    '-dynamiclib',
    '-static',
    '-r',
    '-e',
    '--entry',
    '-nostdlib',
    '-nodefaultlibs',
    '-nostartfiles',
    '-s',
    '-Xclang',
    '-mllvm',
  };
  const linker = {
    '-o',
    '--output',
    '-arch',
    '-platform_version',
    '-macos_version_min',
    '-ios_version_min',
    '-ios_simulator_version_min',
    '-syslibroot',
    '-e',
    '--entry',
    '-dylib',
    '-bundle',
    '-r',
    '-static',
    '-s',
    '--strip-all',
    '--strip-debug',
    '--oformat',
    '-pie',
    '-no_pie',
    '--no-pie',
    '--build-id',
  };

  void check(String flag, Set<String> reserved) {
    final name = flag.split('=').first;
    if (reserved.contains(name) || flag.startsWith('@')) {
      fail(
        '-ldflags: $flag conflicts with configuration managed by dmr build.',
      );
    }
  }

  for (var i = 0; i < flags.length; ++i) {
    final flag = flags[i];
    check(flag, driver);
    if ((flag.startsWith('-o') &&
            !flag.startsWith('-objc') &&
            !flag.startsWith('-object')) ||
        flag.startsWith('-mmacosx-version-min') ||
        flag.startsWith('-miphoneos-version-min') ||
        flag.startsWith('-mios-simulator-version-min')) {
      fail(
        '-ldflags: $flag conflicts with configuration managed by dmr build.',
      );
    }
    if (flag.startsWith('-Wl,')) {
      for (final part in flag.substring(4).split(',')) {
        check(part, linker);
      }
    } else if (flag == '-Xlinker' && i + 1 < flags.length) {
      check(flags[++i], linker);
    }
  }
}
