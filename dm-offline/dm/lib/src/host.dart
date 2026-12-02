import 'util.dart';
import 'tool_wrappers.dart' show sdkServiceSnapshots;
import 'project_commands.dart';

// Native terminal commands run before starting the Dart host VM. Their original
// CLI exit policy is preserved. The compile pipeline instead calls the
// reentrant, status-returning backend API from Dart via FFI.
String toolHost(String standalone, Map<String, dynamic> modules) {
  final direct = modules.entries.where((entry) => entry.value['dispatch'] == 'before-vm-start');
  final snapshots = modules.values.where((entry) => entry['cli_symbol'] != null);
  final legacy = snapshots.singleWhere((entry) =>
      entry['target'] == 'macos-arm64' && entry['runtime_mode'] == 'release');
  return '''#define main dm_program_main
$standalone
#undef main
${direct.map((entry) => 'extern int ${entry.key}(int, char**);').join('\n')}
${snapshots.map((entry) => 'extern int ${entry['cli_symbol']}(int, char**);').join('\n')}
static int dm_snapshot_command(int argc, char** argv) {
  const char* target = "macos-arm64";
  const char* mode = "release";
  char** native = malloc(((size_t)argc + 1) * sizeof(char*));
  if (!native) return 70;
  int count = 1; native[0] = argv[0];
  int help = 0;
  for (int i = 1; i < argc; ++i) {
    if (!strcmp(argv[i], "--target") || !strcmp(argv[i], "--runtime-mode")) {
      int is_target = !strcmp(argv[i], "--target");
      if (++i == argc) { fprintf(stderr, "dmr gen_snapshot: missing selector value\\n"); free(native); return 64; }
      if (is_target) target = argv[i]; else mode = argv[i];
    } else if (!strncmp(argv[i], "--target=", 9)) target = argv[i] + 9;
    else if (!strncmp(argv[i], "--runtime-mode=", 15)) mode = argv[i] + 15;
    else {
      if (!strcmp(argv[i], "--help") || !strcmp(argv[i], "-h")) help = 1;
      native[count++] = argv[i];
    }
  }
  native[count] = NULL;
  if (!strcmp(target, "ios-simulator-arm64")) target = "ios-arm64";
  if (!strcmp(target, "ohos-arm64")) target = "linux-arm64";
  int (*command)(int, char**) = NULL;
${snapshots.map((entry) => '  if (!strcmp(target, ${quote(entry['target'])}) && !strcmp(mode, ${quote(entry['runtime_mode'])})) command = ${entry['cli_symbol']};').join('\n')}
  if (!command) { fprintf(stderr, "dmr gen_snapshot: unsupported target/mode %s/%s\\n", target, mode); free(native); return 64; }
  if (help) {
    fprintf(stdout, "dmr gen_snapshot [--target=<target>] [--runtime-mode=<mode>] <gen_snapshot options>\\n"
      "  --target: macos-arm64 (default), android-arm64, ios-arm64, ios-simulator-arm64, ohos-arm64\\n"
      "  --runtime-mode: release (default), profile\\n"
      "All backends run on the macOS arm64 host; selectors choose generated code.\\n"
      "iOS Simulator shares the iOS snapshot backend; final linking uses the Simulator ABI.\\n\\n");
    fflush(stdout);
  }
  int code = command(count, native);
  free(native);
  return code;
}
// Preserve the dartaotruntime namespace even when invoked directly as dm.
// Only canonical artifacts next to this SDK executable are linked services.
static int dm_linked_service(int argc, char** argv, int* handled) {
  *handled = 0;
  if (argc < 3 || strcmp(argv[1], "dartaotruntime")) return 0;
  const char* name = strrchr(argv[2], '/'); name = name ? name + 1 : argv[2];
  const char* service = NULL;
${sdkServiceSnapshots.entries.map((e) => '  if (!strcmp(name, ${quote(e.key)})) service = ${quote(e.value)};').join('\n')}
  if (!service) return 0;
  char executable[PATH_MAX], actual[PATH_MAX], expected[PATH_MAX], canonical[PATH_MAX];
  if (!realpath(argv[2], actual)) return 0;
  if (!realpath(argv[0], executable)) {
    uint32_t size = sizeof(executable);
    if (_NSGetExecutablePath(executable, &size)) return 0;
    char resolved[PATH_MAX];
    if (!realpath(executable, resolved)) return 0;
    strcpy(executable, resolved);
  }
  char* slash = strrchr(executable, '/'); if (!slash) return 0; *slash = 0;
  int length = snprintf(expected, sizeof(expected), "%s/snapshots/%s", executable, name);
  if (length < 0 || (size_t)length >= sizeof(expected) || !realpath(expected, canonical) || strcmp(actual, canonical)) return 0;
  *handled = 1;
  char** forwarded = malloc(((size_t)argc + 1) * sizeof(char*));
  if (!forwarded) return 70;
  forwarded[0] = argv[0]; forwarded[1] = "internal"; forwarded[2] = (char*)service;
  for (int i = 3; i < argc; ++i) forwarded[i] = argv[i];
  forwarded[argc] = NULL;
  int code = dm_program_main(argc, forwarded);
  free(forwarded); return code;
}
int main(int argc, char** argv) {
  // Normalize only the project command (or help topic), never tool options,
  // program arguments or the upstream dm gen_snapshot namespace.
  if (argc > 2 && !strcmp(argv[1], "run")) {
    int index = !strcmp(argv[2], "help") ? 3 : 2;
    if (index < argc) {
${projectCommandAliases.entries.map((entry) => '      if (!strcmp(argv[index], ${quote(entry.key)})) argv[index] = ${quote(entry.value)};').join('\n')}
    }
  }
  int handled;
  int service_code = dm_linked_service(argc, argv, &handled);
  if (handled) return service_code;
  // Legacy SDK route: upstream parses every argument, including unknown flags.
  if (argc > 1 && !strcmp(argv[1], "gen_snapshot")) return ${legacy['cli_symbol']}(argc - 1, argv + 1);
  // dm selectors belong exclusively to the project command namespace.
  if (argc == 4 && !strcmp(argv[1], "run") && !strcmp(argv[2], "help") && !strcmp(argv[3], "gen_snapshot")) {
    char* help[] = {"gen_snapshot", "--help", NULL};
    return dm_snapshot_command(2, help);
  }
  if (argc > 2 && !strcmp(argv[1], "run") && !strcmp(argv[2], "gen_snapshot")) return dm_snapshot_command(argc - 2, argv + 2);
${direct.map((entry) => '  if (argc > 1 && !strcmp(argv[1], ${quote(entry.value['command'])})) return ${entry.key}(argc - 1, argv + 1);').join('\n')}
  return dm_program_main(argc, argv);
}
''';
}
