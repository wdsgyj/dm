// Callable AOT driver. Unlike the upstream CLI, failures return to the caller.
// The complete VM/configuration is localized into this backend's object module.
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <memory>
#include <mutex>
#include <string>
#include <vector>

#include "bin/console.h"
#include "bin/dartutils.h"
#include "bin/eventhandler.h"
#include "bin/file.h"
#include "bin/isolate_data.h"
#include "bin/loader.h"
#include "bin/platform.h"
#include "bin/utils.h"
#include "include/dart_api.h"

#ifndef DM_BACKEND_ENTRY
#error DM_BACKEND_ENTRY is required
#endif

namespace {

std::mutex command_mutex;

struct Stream {
  FILE* file = nullptr;
  bool failed = false;

  explicit Stream(const char* path) {
    if (path) {
      file = fopen(path, "wb");
    }
  }

  ~Stream() {
    if (file) {
      fclose(file);
    }
  }

  static void Write(void* context, const uint8_t* data, intptr_t size) {
    auto* stream = static_cast<Stream*>(context);
    if (!stream || !stream->file || size < 0) {
      if (stream) {
        stream->failed = true;
      }
      return;
    }
    if (fwrite(data, 1, size, stream->file) != static_cast<size_t>(size)) {
      stream->failed = true;
    }
  }

  bool Finish() {
    if (file && fflush(file)) {
      failed = true;
    }
    return !failed;
  }
};

int Error(Dart_Handle value) {
  if (!Dart_IsError(value)) {
    return 0;
  }
  fprintf(stderr, "dm gen_snapshot: %s\n", Dart_GetError(value));
  return Dart_IsCompilationError(value) ? 254 : 255;
}

int Compile(const std::vector<uint8_t>& kernel, bool obfuscate,
            Dart_AotBinaryFormat format, const char* output, bool strip,
            const char* debug_path, const char* map_path) {
  Stream stream(output), debug(debug_path);
  if (!stream.file || (debug_path && !debug.file)) {
    fprintf(stderr, "dm gen_snapshot: cannot open output/debug file\n");
    return 255;
  }
  Dart_IsolateFlags flags;
  Dart_IsolateFlagsInitialize(&flags);
  flags.obfuscate = obfuscate;
  flags.load_vmservice_library = true;
  auto group = std::make_unique<dart::bin::IsolateGroupData>(
      nullptr, nullptr, nullptr, nullptr, false);
  char* error = nullptr;
  auto isolate = Dart_CreateIsolateGroupFromKernel(
      nullptr, nullptr, kernel.data(), kernel.size(), &flags, group.get(),
      nullptr, &error);
  if (!isolate) {
    fprintf(stderr, "dm gen_snapshot: %s\n",
            error ? error : "cannot create isolate");
    free(error);
    return 254;
  }
  Dart_EnterScope();
  int code = Error(
      Dart_SetEnvironmentCallback(dart::bin::DartUtils::EnvironmentCallback));
  if (!code) {
    code = Error(Dart_SetRootLibrary(
        Dart_LoadLibraryFromKernel(kernel.data(), kernel.size())));
  }
  if (!code) {
    code = Error(Dart_Precompile());
  }
  if (!code) {
    const char* name = strrchr(output, '/');
    name = name ? name + 1 : output;
    code = Error(Dart_CreateAppAOTSnapshotAsBinary(
        format, Stream::Write, &stream, strip, debug_path ? &debug : nullptr,
        name, output));
  }
  if (!code && map_path) {
    uint8_t* buffer = nullptr;
    intptr_t size = 0;
    code = Error(Dart_GetObfuscationMap(&buffer, &size));
    if (!code) {
      Stream map(map_path);
      Stream::Write(&map, buffer, size);
      if (!map.Finish() || !map.file) {
        code = 255;
      }
    }
  }
  if (!stream.Finish() || (debug_path && !debug.Finish())) {
    code = 255;
  }
  Dart_ExitScope();
  Dart_ShutdownIsolate();
  return code;
}

}  // namespace

extern "C" __attribute__((visibility("default"))) int DM_BACKEND_ENTRY(
    int argc, char** argv) {
  std::lock_guard<std::mutex> lock(command_mutex);
  const char* input = nullptr;
  const char* output = nullptr;
  const char* debug = nullptr;
  const char* map = nullptr;
  const char* kind = nullptr;
  bool strip = false, obfuscate = false;
  std::vector<const char*> vm_flags = {
      "--new_gen_semi_max_size=32", "--new_gen_growth_factor=4",
      "--deterministic", "--precompilation", "--target_unknown_cpu"};
  for (int i = 1; i < argc; ++i) {
    const char* arg = argv[i];
    if (!strcmp(arg, "--version")) {
      fprintf(stdout, "Dart SDK version: %s\n", Dart_VersionString());
      return 0;
    }
    if (!strcmp(arg, "--help")) {
      fprintf(
          stdout,
          "dm gen_snapshot [--target=<platform>] "
          "[--runtime-mode=profile|release] --snapshot_kind=app-aot-assembly "
          "--assembly=<output> [VM flags] <kernel>\n");
      return 0;
    }
    if (!strncmp(arg, "--snapshot_kind=", 16)) {
      kind = arg + 16;
    } else if (!strncmp(arg, "--assembly=", 11)) {
      output = arg + 11;
    } else if (!strncmp(arg, "--elf=", 6)) {
      output = arg + 6;
    } else if (!strncmp(arg, "--macho=", 8)) {
      output = arg + 8;
    } else if (!strncmp(arg, "--coff=", 7)) {
      output = arg + 7;
    } else if (!strncmp(arg, "--save-debugging-info=", 22)) {
      debug = arg + 22;
    } else if (!strncmp(arg, "--save-obfuscation-map=", 23)) {
      map = arg + 23;
    } else if (!strcmp(arg, "--strip")) {
      strip = true;
    } else if (!strcmp(arg, "--obfuscate")) {
      obfuscate = true;
    } else if (arg[0] == '-') {
      vm_flags.push_back(arg);
    } else if (!input) {
      input = arg;
    } else {
      fprintf(stderr,
              "dm gen_snapshot: exactly one kernel input is required\n");
      return 64;
    }
  }
  Dart_AotBinaryFormat format;
  if (kind && !strcmp(kind, "app-aot-assembly")) {
    format = Dart_AotBinaryFormat_Assembly;
  } else if (kind && !strcmp(kind, "app-aot-elf")) {
    format = Dart_AotBinaryFormat_Elf;
  } else if (kind && !strcmp(kind, "app-aot-macho-dylib")) {
    format = Dart_AotBinaryFormat_MachO_Dylib;
  } else if (kind && !strcmp(kind, "app-aot-coff")) {
    format = Dart_AotBinaryFormat_PECoff_Obj;
  } else {
    fprintf(stderr, "dm gen_snapshot: an app-aot snapshot kind is required\n");
    return 64;
  }
  if (!input || !output || (map && !obfuscate)) {
    fprintf(stderr,
            "dm gen_snapshot: missing input/output or obfuscation option\n");
    return 64;
  }
  std::vector<uint8_t> kernel;
  FILE* file = fopen(input, "rb");
  if (!file) {
    fprintf(stderr, "dm gen_snapshot: cannot open %s\n", input);
    return 255;
  }
  uint8_t chunk[65536];
  size_t count;
  while ((count = fread(chunk, 1, sizeof(chunk), file)) != 0) {
    kernel.insert(kernel.end(), chunk, chunk + count);
  }
  const bool read_error = ferror(file);
  fclose(file);
  if (read_error || kernel.empty()) {
    fprintf(stderr, "dm gen_snapshot: invalid kernel input\n");
    return 255;
  }
  using namespace dart::bin;
  if (!Platform::Initialize()) {
    return 255;
  }
  Console::SaveConfig();
  Loader::InitOnce();
  DartUtils::SetOriginalWorkingDirectory();
  TimerUtils::InitOnce();
  char* error = Dart_SetVMFlags(vm_flags.size(), vm_flags.data());
  if (error) {
    fprintf(stderr, "dm gen_snapshot: %s\n", error);
    free(error);
    return 255;
  }
  EventHandler::Start();
  Dart_InitializeParams params = {};
  params.version = DART_INITIALIZE_PARAMS_CURRENT_VERSION;
  params.file_open = DartUtils::OpenFile;
  params.file_read = DartUtils::ReadFile;
  params.file_write = DartUtils::WriteFile;
  params.file_close = DartUtils::CloseFile;
  params.entropy_source = DartUtils::EntropySource;
  params.start_kernel_isolate = false;
  error = Dart_Initialize(&params);
  if (error) {
    fprintf(stderr, "dm gen_snapshot: %s\n", error);
    free(error);
    EventHandler::Stop();
    return 255;
  }
  int code = Compile(kernel, obfuscate, format, output, strip, debug, map);
  error = Dart_Cleanup();
  if (error) {
    fprintf(stderr, "dm gen_snapshot cleanup: %s\n", error);
    free(error);
    code = 255;
  }
  EventHandler::Stop();
  return code;
}
