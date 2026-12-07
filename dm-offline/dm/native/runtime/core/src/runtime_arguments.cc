#include <algorithm>
#include <cstdlib>
#include <cstring>
#include <string>
#include <vector>

#include "internal/dm_session.h"

/* Converts standalone options to the same typed configuration used by hosts.
 * Classification is checked against the pinned main_options.h audit. */
extern "C" DmStatus dm_runtime_configure_arguments(
    const char* executable, uint32_t count, const char* const* arguments) {
  if (count && !arguments) {
    return DM_INVALID_ARGUMENT;
  }
  auto options = dm_runtime_options_init();
  options.executable = executable;
#ifndef PRODUCT
  options.flags |= DM_RUNTIME_NETWORK_PROFILING;
#endif
  auto service = dm_service_options_init();
  service.port = 8181;
  service.address = "localhost";
  bool enable_service = false;
  std::vector<const char*> flags = {"--new_gen_semi_max_size=32",
                                    "--new_gen_growth_factor=4"};
  std::vector<const char*> visible;
  bool help = false, version = false, depfile = false, snapshot_depfile = false;
  for (uint32_t i = 0; i < count; ++i) {
    if (!arguments[i]) {
      return DM_INVALID_ARGUMENT;
    }
    std::string arg(arguments[i]);

    // Upstream stops parsing on the first non-option in DART_VM_OPTIONS.
    // Its remaining tokens are discarded rather than passed to main.
    if (arg.rfind("--", 0) && arg.rfind("-D", 0) && arg != "-v" &&
        arg != "-h" && arg != "-r") {
      break;
    }
    auto equal = arg.find('=');

    // The official service callback also accepts the historical :port spelling.
    auto normalized = arg;
    std::replace(normalized.begin(), normalized.end(), '-', '_');
    if (equal == std::string::npos &&
        normalized.rfind("__enable_vm_service:", 0) == 0) {
      equal = arg.find(':');
    }
    auto name = arg.substr(0, equal);
    std::replace(name.begin(), name.end(), '-', '_');
    const char* value =
        equal == std::string::npos ? nullptr : arguments[i] + equal + 1;
    if (value && !*value &&
        (name == "__root_certs_file" || name == "__root_certs_cache" ||
         name == "__namespace" || name == "__executable_name" ||
         name == "__resolved_executable_name" ||
         name == "__script_uri_override" || name == "__packages" ||
         name == "__write_service_info" ||
         name == "__delete_temp_dir_on_shutdown" || name == "__depfile" ||
         name == "__snapshot_depfile" || name == "__depfile_output_filename" ||
         name == "__resident_server_info_file" ||
         name == "__resident_compiler_info_file")) {
      return DM_INVALID_ARGUMENT;
    }
    bool internal = name == "__executable_name" ||
                    name == "__resolved_executable_name" ||
                    name == "__script_uri_override";
    if (!internal) {
      visible.push_back(arguments[i]);
    }
    if ((name == "__help" || name == "_h") && !value) {
      help = true;
    } else if (name == "__version" && !value) {
      version = true;
    } else if (name == "__enable_vm_service") {
      enable_service = true;
      if (value) {
        // main_options.cc intentionally uses atoi (including empty -> free
        // port).
        int port = std::atoi(value);
        if (port < -1 || port > 65535) {
          return DM_INVALID_ARGUMENT;
        }
        service.port = port < 0 ? 0 : static_cast<uint16_t>(port);
        if (port == -1) {
          service.flags |= DM_SERVICE_NO_AUTOSTART;
        } else {
          service.flags &= ~DM_SERVICE_NO_AUTOSTART;
        }
        const char* slash = std::strchr(value, '/');
        if (slash) {
          service.address = slash + 1;
        }
      }
    } else if (name == "__root_certs_file" && value) {
      options.root_certs_file = value;
    } else if (name == "__root_certs_cache" && value) {
      options.root_certs_cache = value;
    } else if (name == "__namespace" && value) {
      options.namespace_root = value;
    } else if (name == "__executable_name" &&
               value) { /* ignored by upstream env parsing */
    } else if (name == "__resolved_executable_name" && value) { /* likewise */
    } else if (name == "__script_uri_override" && value) {
      options.script_uri_override = value;
    } else if (name == "__packages" && value) {
      options.packages_override = value;
    } else if (name == "__delete_temp_dir_on_shutdown" && value) {
      options.cleanup_directory = value;
    } else if (name == "__depfile" && value) {
      options.exit_depfile = value;
      depfile = true;
    } else if (name == "__snapshot_depfile" && value) {
      options.exit_depfile = value;
      snapshot_depfile = true;
    } else if (name == "__depfile_output_filename" && value) {
      options.exit_depfile_target = value;
    } else if (name == "__verbosity" && value) {
      if (std::strcmp(value, "error") && std::strcmp(value, "warning") &&
          std::strcmp(value, "info") && std::strcmp(value, "all")) {
        return DM_INVALID_ARGUMENT;
      }
    } else if (name == "__write_service_info" && value) {
      service.info_file = value;
    } else if (name == "__disable_service_auth_codes" && !value) {
      service.flags |= DM_SERVICE_DISABLE_AUTH;
    } else if (name == "__disable_service_origin_check" && !value) {
      service.flags |= DM_SERVICE_DISABLE_ORIGIN_CHECK;
    } else if (name == "__enable_service_port_fallback" && !value) {
      service.flags |= DM_SERVICE_PORT_FALLBACK;
    } else if (name == "__deterministic" && !value) {
      options.flags |= DM_RUNTIME_DETERMINISTIC;
      service.flags |= DM_SERVICE_DETERMINISTIC;
    } else if (name == "__short_socket_read" && !value) {
      options.flags |= DM_RUNTIME_SHORT_SOCKET_READ;
    } else if (name == "__short_socket_write" && !value) {
      options.flags |= DM_RUNTIME_SHORT_SOCKET_WRITE;
    } else if (name == "__delayed_filewatch_callback" && !value) {
      options.flags |= DM_RUNTIME_DELAYED_FILEWATCH;
    } else if (name == "__long_ssl_cert_evaluation" && !value) {
      options.flags |= DM_RUNTIME_LONG_SSL_EVALUATION;
    } else if (name == "__bypass_trusting_system_roots" && !value) {
      options.flags |= DM_RUNTIME_BYPASS_SYSTEM_ROOTS;
    } else if (name == "__disable_exit" && !value) {
      options.flags |= DM_RUNTIME_DISABLE_EXIT;
    } else if (name == "__suppress_core_dump" && !value) {
      options.flags |= DM_RUNTIME_SUPPRESS_CORE_DUMP;
    } else if (name == "__trace_loading" && !value) {
      options.flags |= DM_RUNTIME_TRACE_LOADING;
    } else if (name == "__mark_main_isolate_as_system_isolate" && !value) {
      options.flags |= DM_RUNTIME_SYSTEM_ISOLATE;
    } else if (name == "__profile_microtasks" && !value) {
      options.flags |= DM_RUNTIME_PROFILE_MICROTASKS;
    }
    // dm never launches external debugging servers and uses the original
    // service protocol. compile-all has no work in an AOT runtime.
    else if ((name == "__no_dds" || name == "__no_serve_devtools" ||
              name == "__no_serve_observatory" ||
              name == "__disable_experimental_vm_service" ||
              name == "__disable_dart_dev" || name == "__compile_all" ||
              name == "_v" || name == "__verbose" || name == "__resident" ||
              name == "_r") &&
             !value) {
    }
    // These cannot change constants already compiled into an AOT program.
    else if (arg.rfind("-D", 0) == 0 || name == "__define") {
    } else if (name == "__observe" || name == "__hot_reload_test_mode" ||
               name == "__hot_reload_rollback_test_mode" ||
               name == "__load_module_snapshot" || name == "__snapshot" ||
               name == "__snapshot_kind") {
      return DM_NOT_SUPPORTED;
    } else if ((name == "__resident_server_info_file" ||
                name == "__resident_compiler_info_file") &&
               value) {
#ifndef PRODUCT
      return DM_NOT_SUPPORTED;
#endif
    } else if (((name == "__serve_devtools" || name == "__serve_observatory" ||
                 name == "__print_dtd") &&
                !value) ||
               name == "__dds") {
#ifndef PRODUCT
      // dm Profile exposes the VM service directly; external UI/daemon
      // processes and their assets are deliberately outside this runtime.
      return DM_NOT_SUPPORTED;
#endif
    } else {
      flags.push_back(arguments[i]);
    }
  }
  if (depfile && snapshot_depfile) {
    return DM_INVALID_ARGUMENT;
  }
  if (options.exit_depfile && !options.exit_depfile_target) {
    return DM_INVALID_ARGUMENT;
  }
  if (help) {
    return DM_HELP_REQUESTED;
  }
  if (version) {
    return DM_VERSION_REQUESTED;
  }
  options.vm_flags = flags.data();
  options.vm_flag_count = flags.size();
  options.executable_arguments = visible.data();
  options.executable_argument_count = visible.size();
  if (enable_service) {
    options.service = &service;
  }
  return dm_runtime_configure(&options);
}
