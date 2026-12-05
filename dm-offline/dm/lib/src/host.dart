import 'util.dart';
import 'tool_wrappers.dart' show sdkServiceSnapshots;
import 'project_commands.dart';

// Native terminal commands run before starting the Dart host VM. Their original
// CLI exit policy is preserved. The compile pipeline instead calls the
// reentrant, status-returning backend API from Dart via FFI.
String toolHost(String standalone, Map<String, dynamic> modules) {
  final jitModule = modules['dm_dartvm_main'];
  if (jitModule == null ||
      jitModule['jit_capabilities'] != 1 ||
      jitModule['dispatch'] != 'before-vm-start') {
    fail(
      'Linked tools require the host JIT with embedded kernel service. '
      'Rebuild native resources from the maintained offline scripts.',
    );
  }
  final direct = modules.entries.where(
    (entry) => entry.value['dispatch'] == 'before-vm-start',
  );
  final jit = direct.where((entry) => entry.value['command'] == 'dartvm');
  final snapshots = modules.values.where(
    (entry) => entry['cli_symbol'] != null,
  );
  final legacy = snapshots.singleWhere(
    (entry) =>
        entry['target'] == 'macos-arm64' && entry['runtime_mode'] == 'release',
  );
  return '''#define main dm_program_main
$standalone
#undef main
${direct.map((entry) => 'extern int ${entry.key}(int, char**);').join('\n')}
${snapshots.map((entry) => 'extern int ${entry['cli_symbol']}(int, char**);').join('\n')}
// Preserve upstream SDK executable discovery while entering the JIT before
// either VM starts. In particular spawned services find bin/snapshots and lib.
${jit.map((entry) => '''static int dm_jit_command(int argc, char** argv) {
  char executable[PATH_MAX], dart[PATH_MAX], named[PATH_MAX + 32], resolved[PATH_MAX + 32];
  uint32_t size = sizeof(executable);
  if (_NSGetExecutablePath(executable, &size)) return 70;
  char actual[PATH_MAX];
  if (!realpath(executable, actual)) return 70;
  char* slash = strrchr(actual, '/'); if (!slash) return 70; *slash = 0;
  int length = snprintf(dart, sizeof(dart), "%s/dart", actual);
  if (length < 0 || (size_t)length >= sizeof(dart)) return 70;
  if (access(dart, F_OK)) {
    if (!realpath(executable, dart)) return 70;
  }
  snprintf(named, sizeof(named), "--executable-name=%s", dart);
  snprintf(resolved, sizeof(resolved), "--resolved-executable-name=%s", dart);
  char** forwarded = malloc(((size_t)argc + 2) * sizeof(char*));
  if (!forwarded) return 70;
  forwarded[0] = dart; forwarded[1] = named; forwarded[2] = resolved;
  for (int i = 2; i < argc; ++i) forwarded[i + 1] = argv[i];
  forwarded[argc + 1] = NULL;
  int code = ${entry.key}(argc + 1, forwarded);
  free(forwarded); return code;
}
''').join('\n')}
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
// The original AOT CLI owns VM options and lifecycle. Its optional callback
// selects the linked application only for a canonical SDK service artifact.
#include <stdbool.h>
static const char* dm_service_snapshot = NULL;
extern bool (*dm_linked_aot_snapshot)(const char*, const uint8_t**, const uint8_t**);
static int dm_snapshot_hex(unsigned char c) {
  if (c >= '0' && c <= '9') return c - '0';
  if (c >= 'a' && c <= 'f') return c - 'a' + 10;
  if (c >= 'A' && c <= 'F') return c - 'A' + 10;
  return -1;
}
// Match the runner's POSIX File::UriToPath before comparing file identity.
// In particular file:/// and percent-encoded UTF-8 work through either route;
// literal # and ? remain filename bytes, not URI query/fragment separators.
static int dm_snapshot_realpath(const char* script, char* actual) {
  if (!script) return 0;
  const unsigned char* source = (const unsigned char*)script;
  if (!strncmp(script, "file:///", 8)) source += 7;
  char decoded[PATH_MAX]; size_t n = 0;
  while (*source) {
    if (n + 1 >= sizeof(decoded)) return 0;
    if (*source == '%') {
      if (!source[1] || !source[2]) return 0;
      int h = dm_snapshot_hex(source[1]), l = dm_snapshot_hex(source[2]);
      if (h < 0 || l < 0) return 0;
      decoded[n++] = (char)((h << 4) | l); source += 3;
    } else decoded[n++] = (char)*source++;
  }
  decoded[n] = 0;
  return realpath(decoded, actual) != NULL;
}
static bool dm_service_buffers(const char* script, const uint8_t** data,
                            const uint8_t** text) {
  char actual[PATH_MAX], selected[PATH_MAX];
  if (!script || !dm_service_snapshot || !dm_snapshot_realpath(script, actual) ||
      !dm_snapshot_realpath(dm_service_snapshot, selected) || strcmp(actual, selected)) return false;
  const DmProgram* program = dm_program_get();
  *data = program->snapshot_data; *text = program->snapshot_text;
  return true;
}
static int dm_linked_service(int argc, char** argv, int* handled) {
  *handled = 0;
  if (argc < 3) return 0;
  // Private re-entry retains dart CLI error handling across execv. It never
  // changes which options the original AOT runner parses.
  int dart_cli = !strcmp(argv[1], "_dart-service");
  if (!dart_cli && strcmp(argv[1], "dartaotruntime")) return 0;
  int script = 2;
  // Upstream OptionProcessor accepts long flags, -D definitions and its three
  // short aliases. Values for VM/runner options are embedded with '='. '--'
  // is not an upstream separator and must not expose a later service path.
  while (script < argc && ((argv[script][0] == '-' && argv[script][1] == '-' && argv[script][2]) ||
         !strncmp(argv[script], "-D", 2) || !strcmp(argv[script], "-h") ||
         !strcmp(argv[script], "-v") || !strcmp(argv[script], "-r"))) ++script;
  if (script == argc) return 0;
  const char* service = NULL;
  char executable[PATH_MAX], actual[PATH_MAX], expected[PATH_MAX], canonical[PATH_MAX];
  if (!dm_snapshot_realpath(argv[script], actual)) return 0;
  if (!realpath(argv[0], executable)) {
    uint32_t size = sizeof(executable);
    if (_NSGetExecutablePath(executable, &size)) return 0;
    char resolved[PATH_MAX];
    if (!realpath(executable, resolved)) return 0;
    strcpy(executable, resolved);
  }
  char* slash = strrchr(executable, '/'); if (!slash) return 0; *slash = 0;
  int length;
${sdkServiceSnapshots.entries.map((e) => '''  length = snprintf(expected, sizeof(expected), "%s/snapshots/%s", executable, ${quote(e.key)});
  if (length >= 0 && (size_t)length < sizeof(expected) && realpath(expected, canonical) && !strcmp(actual, canonical)) service = ${quote(e.value)};''').join('\n')}
  if (!service) return 0;
  *handled = 1;
  char** forwarded = malloc(((size_t)argc + 2) * sizeof(char*));
  if (!forwarded) return 70;
  // Drop the dm namespace, keep every runner option, then adapt only the
  // application argv for dm's linked service main. No VM flag becomes app argv.
  forwarded[0] = argv[0];
  for (int i = 2; i <= script; ++i) forwarded[i - 1] = argv[i];
  forwarded[script] = dart_cli ? "_dart-service" : "internal";
  forwarded[script + 1] = (char*)service;
  for (int i = script + 1; i < argc; ++i) forwarded[i + 1] = argv[i];
  forwarded[argc + 1] = NULL;
  dm_service_snapshot = argv[script];
  dm_linked_aot_snapshot = dm_service_buffers;
  int code = dm_dartaotruntime_main(argc + 1, forwarded);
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
${direct.where((entry) => entry.value['command'] != 'dartvm').map((entry) => '  if (argc > 1 && !strcmp(argv[1], ${quote(entry.value['command'])})) return ${entry.key}(argc - 1, argv + 1);').join('\n')}
${jit.map((_) => '  if (argc > 1 && !strcmp(argv[1], "dartvm")) return dm_jit_command(argc, argv);').join('\n')}
  return dm_program_main(argc, argv);
}
''';
}
