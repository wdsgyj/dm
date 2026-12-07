/* Public embedder usage example. The regression host extension_api.c exercises
 * these APIs against real AOT snapshots on macOS and mobile simulators.
 * Demonstrates a single application root with the standard main entrypoint.
 * It does not implement child-spawn or service creation adapters. A production
 * host must add those adapters to provide the full capabilities in the design.
 */
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "dm_api.h"

typedef struct {
  DM_IsolateGroupContext* dm;
} ExampleGroup;

typedef struct {
  DM_IsolateContext* dm;
} ExampleIsolate;

static void ExamplePrintError(const char* operation, const char* message) {
  fprintf(stderr, "%s: %s\n", operation,
          message != NULL ? message : "no diagnostic available");
}

static void ExampleShutdown(void* group_data, void* isolate_data) {
  ExampleIsolate* isolate = (ExampleIsolate*)isolate_data;
  (void)group_data;
  if (isolate != NULL) {
    DM_OnIsolateShutdown(isolate->dm);
  }
}

static void ExampleCleanup(void* group_data, void* isolate_data) {
  ExampleIsolate* isolate = (ExampleIsolate*)isolate_data;
  (void)group_data;
  if (isolate != NULL) {
    DM_OnIsolateCleanup(isolate->dm);
    isolate->dm = NULL;
    free(isolate);
  }
}

static void ExampleGroupCleanup(void* group_data) {
  ExampleGroup* group = (ExampleGroup*)group_data;
  char* error = NULL;
  if (group == NULL) {
    return;
  }
  error = DM_OnIsolateGroupCleanup(group->dm);
  if (error != NULL) {
    /* This sample treats a violated ownership invariant as fatal. A production
     * host must define its own non-reentrant reporting/shutdown policy. */
    ExamplePrintError("group cleanup", error);
    free(error);
    abort();
  }
  group->dm = NULL;
  free(group);
}

/* Compile-time type assignments: no casts or SDK-private declarations. */
void DM_ExampleCheckCallbackTypes(void) {
  Dart_FileOpenCallback open_callback = DM_OpenFile;
  Dart_FileReadCallback read_callback = DM_ReadFile;
  Dart_FileWriteCallback write_callback = DM_WriteFile;
  Dart_FileCloseCallback close_callback = DM_CloseFile;
  Dart_EntropySource entropy_callback = DM_GetEntropy;
  Dart_ServiceStreamListenCallback listen_callback = DM_ServiceStreamListen;
  Dart_ServiceStreamCancelCallback cancel_callback = DM_ServiceStreamCancel;
  Dart_EmbedderInformationCallback info_callback = DM_GetIOEmbedderInformation;
  Dart_IsolateShutdownCallback shutdown_callback = ExampleShutdown;
  Dart_IsolateCleanupCallback cleanup_callback = ExampleCleanup;
  Dart_IsolateGroupCleanupCallback group_callback = ExampleGroupCleanup;
  (void)open_callback;
  (void)read_callback;
  (void)write_callback;
  (void)close_callback;
  (void)entropy_callback;
  (void)listen_callback;
  (void)cancel_callback;
  (void)info_callback;
  (void)shutdown_callback;
  (void)cleanup_callback;
  (void)group_callback;
}

/* Reporting convenience for this example, not a DM API or error protocol.
 * Both Dart and DM native error strings have the same ownership convention. */
static bool ExampleCheckNativeResult(const char* operation, char* error) {
  if (error == NULL) {
    return true;
  }
  ExamplePrintError(operation, error);
  free(error);
  return false;
}

/* Call once in a fresh process on a host thread, without a current isolate.
 * Snapshot memory remains alive and executable through Dart_Cleanup.
 * Returns example execution success; the Dart process exit code is separate.
 * Dart error handles are inspected while their scope is still active. */
bool DM_ExampleRunAOT(const uint8_t* snapshot_data,
                      const uint8_t* snapshot_instructions,
                      int64_t* out_exit_code) {
  bool success = false;
  DM_VMDisposition disposition = DM_VM_NEVER_INITIALIZED;
  Dart_InitializeParams params;
  Dart_IsolateFlags flags;
  Dart_Isolate isolate = NULL;
  Dart_Handle result;
  Dart_Handle core;
  Dart_Handle string_type;
  Dart_Handle arguments;
  ExampleGroup* group = NULL;
  ExampleIsolate* isolate_data = NULL;
  bool vm_initialized = false;
  char* error = NULL;

  if (snapshot_data == NULL || snapshot_instructions == NULL ||
      out_exit_code == NULL) {
    ExamplePrintError("arguments",
                      "snapshot pointers and exit output required");
    return false;
  }
  *out_exit_code = 0;
  memset(&params, 0, sizeof(params));
  params.shutdown_isolate = ExampleShutdown;
  params.cleanup_isolate = ExampleCleanup;
  params.cleanup_group = ExampleGroupCleanup;
  /* No initialize_isolate/create_group callbacks in this root-only sample. */

  if (!ExampleCheckNativeResult("embedder initialization",
                                DM_InitializeEmbedder(NULL))) {
    /* In a fresh process, this failed attempt owns its partial resources. */
    goto finish;
  }
  if (!ExampleCheckNativeResult("VM defaults", DM_ApplyVMDefaults(&params))) {
    goto finish;
  }
  {
    const char* vm_flags[] = {"--precompilation"};
    if (!ExampleCheckNativeResult("VM flags", Dart_SetVMFlags(1, vm_flags))) {
      goto finish;
    }
  }
  if (!ExampleCheckNativeResult("VM initialization",
                                Dart_Initialize(&params))) {
    disposition = DM_VM_INITIALIZATION_FAILED;
    goto finish;
  }
  vm_initialized = true;

  group = (ExampleGroup*)calloc(1, sizeof(*group));
  isolate_data = (ExampleIsolate*)calloc(1, sizeof(*isolate_data));
  if (group == NULL || isolate_data == NULL) {
    ExamplePrintError("host allocation", "out of memory");
    goto abandon;
  }
  if (!ExampleCheckNativeResult(
          "group context", DM_CreateIsolateGroupContext(NULL, &group->dm))) {
    goto abandon;
  }
  if (!ExampleCheckNativeResult(
          "isolate context",
          DM_CreateIsolateContext(group->dm, NULL, &isolate_data->dm))) {
    goto abandon;
  }
  Dart_IsolateFlagsInitialize(&flags);
  isolate = Dart_CreateIsolateGroup(
      "data:application/vnd.dm,embedded", "example", snapshot_data,
      snapshot_instructions, &flags, group, isolate_data, &error);
  if (isolate == NULL) {
    /* Locked upstream suppresses group cleanup on initial creation failure;
     * isolate cleanup may see NULL data. Our callbacks tolerate NULL data. */
    ExamplePrintError("root creation", error);
    free(error);
    goto abandon;
  }

  /* VM callbacks now own group and isolate_data, including later errors. */
  if (!ExampleCheckNativeResult("native assets",
                                DM_SetupNativeAssets(group->dm, NULL))) {
    Dart_ShutdownIsolate();
    goto finish;
  }
  Dart_EnterScope();
  result = DM_InitializeIsolate(isolate_data->dm, NULL);
  if (!Dart_IsError(result)) {
    core = Dart_LookupLibrary(Dart_NewStringFromCString("dart:core"));
    result = core;
    if (!Dart_IsError(result)) {
      string_type = Dart_GetNonNullableType(
          core, Dart_NewStringFromCString("String"), 0, NULL);
      result = string_type;
      if (!Dart_IsError(result)) {
        arguments = Dart_NewListOfTypeFilled(string_type,
                                             Dart_NewStringFromCString(""), 0);
        result = arguments;
        if (!Dart_IsError(result)) {
          result = DM_StartMain(isolate_data->dm, arguments);
        }
      }
    }
  }
  if (!Dart_IsError(result)) {
    result = DM_DrainMicrotasks(isolate_data->dm);
  }
  success = !Dart_IsError(result);
  if (!success) {
    ExamplePrintError("root startup", Dart_GetError(result));
  }
  Dart_ExitScope();
  Dart_ExitIsolate();

  if (success) {
    success = ExampleCheckNativeResult("make runnable",
                                       Dart_IsolateMakeRunnable(isolate));
  }
  Dart_EnterIsolate(isolate);
  if (success) {
    Dart_EnterScope();
    result = Dart_RunLoop();
    success = !Dart_IsError(result);
    if (!success) {
      ExamplePrintError("run loop", Dart_GetError(result));
    }
    Dart_ExitScope();
  }
  Dart_ShutdownIsolate();
  if (!ExampleCheckNativeResult("exit code", DM_GetExitCode(out_exit_code))) {
    success = false;
  }
  goto finish;

abandon:
  /* Only for contexts never transferred to successful VM creation. */
  if (isolate_data != NULL) {
    if (isolate_data->dm != NULL) {
      DM_OnIsolateCleanup(isolate_data->dm);
    }
    free(isolate_data);
  }
  if (group != NULL) {
    if (group->dm != NULL) {
      /* No isolate references remain here; failure violates ownership. */
      if (!ExampleCheckNativeResult("unbound group cleanup",
                                    DM_OnIsolateGroupCleanup(group->dm))) {
        abort();
      }
    }
    free(group);
  }

finish:
  if (vm_initialized) {
    error = Dart_Cleanup();
    disposition =
        error == NULL ? DM_VM_CLEANUP_SUCCEEDED : DM_VM_CLEANUP_FAILED;
    if (!ExampleCheckNativeResult("VM cleanup", error)) {
      success = false;
    }
  }
  if (!ExampleCheckNativeResult("embedder cleanup",
                                DM_CleanupEmbedder(disposition))) {
    success = false;
  }
  return success;
}
