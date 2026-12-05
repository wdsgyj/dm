#!/usr/bin/env python3
"""Build an offline parser oracle from the locked, unpatched native Dart driver.

No VM or SDK binary is built. Only OS/filesystem/logging containers are stubbed;
option registration macros, matching, command classification and argument
partitioning are the original source bytes. This is not a second parser model.
"""
import argparse
import hashlib
import json
from pathlib import Path
import subprocess
import tarfile

ROOT = Path(__file__).resolve().parents[2]


def build(output):
    output = Path(output).resolve()
    if not output.is_relative_to(ROOT / 'build'):
        raise ValueError('Oracle must live under build/')
    output.mkdir(parents=True, exist_ok=True)
    lock = json.loads((ROOT / 'required/sources.lock.json').read_text())
    source = next(s for s in lock['sources'] if s['id'] == 'dart-sdk')
    archive = ROOT / 'required' / source['archive']
    if hashlib.sha256(archive.read_bytes()).hexdigest() != source['sha256']:
        raise ValueError('Locked Dart source checksum mismatch')
    with tarfile.open(archive) as package:
        def read(name):
            return package.extractfile('runtime/bin/' + name).read().decode()
        header = read('options.h')
        header = header[header.index('typedef bool (*OptionProcessorCallback)'):header.index('}  // namespace bin')]
        # The trailing #if in the class is balanced within this range only in
        # the complete header, so use the entire original class and strip its
        # preprocessor guards rather than altering any fields or declarations.
        declarations = read('dartdev_options.h')
        declarations = declarations[declarations.index('// A list of options'):declarations.index('}  // namespace bin')]
        declarations = '\n'.join(line for line in declarations.splitlines()
                                 if not line.startswith(('#if', '#endif')))
        options = read('options.cc')
        options = options[options.index('OptionProcessor* OptionProcessor::first_'):options.index('static bool IsPrefix')]
        parser = read('dartdev_options.cc')
        parser = parser[parser.index('static bool PotentialDartdevCommand'):parser.index('void Options::PrintVersion')]
        file_header = read('file.h')
        uri_class = file_header[file_header.index('class UriDecoder {'):file_header.index('}  // namespace bin')]
        file_source = read('file.cc')
        uri_impl = file_source[file_source.index('UriDecoder::UriDecoder'):file_source.index('}  // namespace bin', file_source.index('UriDecoder::UriDecoder'))]
        common = read('common_options.h')
        match = common[common.index('static bool IsOption'):common.index('}  // namespace bin')]
    prefix = r'''
#include <cassert>
#include <cstdarg>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <filesystem>
#include <iostream>
#include <sstream>
#include <string>
#include <vector>
#define DART_PRECOMPILED_RUNTIME
#define ASSERT(x) assert(x)
#define USE(x) (void)(x)
#define DISALLOW_ALLOCATION()
#define DISALLOW_COPY_AND_ASSIGN(x)
#define DISALLOW_IMPLICIT_CONSTRUCTORS(x)
std::string messages;
struct Syslog { static void PrintErr(const char* fmt, ...) {
  char buffer[4096]; va_list args; va_start(args, fmt);
  vsnprintf(buffer, sizeof(buffer), fmt, args); va_end(args); messages += buffer;
}};
namespace dart {
class SimpleHashMap;
namespace bin {
struct CommandLineOptions {
  std::vector<std::string> args;
  void AddArgument(const char* value) { args.emplace_back(value); }
  void Reset() { args.clear(); }
};
// URI decoding uses the original class below; only stat/container APIs are
// substitutes. Match File::UriToPath's POSIX file:/// handling.
URI_DECODER_SOURCE
struct File { static bool ExistsUri(void*, const char* uri) {
  const char* path = (strlen(uri) >= 8 && strncmp(uri, "file:///", 8) == 0) ? uri + 7 : uri;
  UriDecoder decoder(path); if (!decoder.decoded()) return false;
  std::error_code error;
  auto status = std::filesystem::status(decoder.decoded(), error);
  return !error && std::filesystem::exists(status) && !std::filesystem::is_directory(status);
}};
struct Platform {
  static void SetExecutableName(const char*) {}
  static void SetExecutableArguments(int, char**) {}
};
'''
    suffix = r'''
// ProcessVMOptions is registered last and handles every -D/--define prefix
// first, so the environment callback cannot observe those options here.
bool Options::ProcessEnvironmentOption(const char*, CommandLineOptions*) { return false; }
} }
std::string quote(const std::string& value) {
  std::ostringstream out; out << '"';
  for (unsigned char c : value) {
    if (c == '"' || c == '\\') out << '\\' << c;
    else if (c < 32) { char hex[7]; snprintf(hex, sizeof(hex), "\\u%04x", c); out << hex; }
    else out << c;
  }
  out << '"'; return out.str();
}
void list(const std::vector<std::string>& args) {
  std::cout << '['; bool first = true;
  for (auto& arg : args) { if (!first) std::cout << ','; first = false; std::cout << quote(arg); }
  std::cout << ']';
}
int main(int argc, char** argv) {
  using namespace dart::bin;
  CommandLineOptions host, vm, dev; bool direct;
  bool success = Options::ParseDartDevArguments(argc, argv, &host, &vm, &dev, &direct);
  std::cout << "{\"direct\":" << (direct ? "true" : "false")
    << ",\"native\":" << (success ? "false" : "true")
    << ",\"help\":" << (Options::help_option() ? "true" : "false")
    << ",\"version\":" << (Options::version_option() ? "true" : "false")
    << ",\"verbose\":" << (Options::verbose_option() ? "true" : "false")
    << ",\"vm\":"; list(vm.args); std::cout << ",\"dartdev\":"; list(dev.args);
  std::cout << ",\"diagnostics\":" << quote(messages) << "}\n";
}
'''
    cpp = output / 'original-driver.cc'
    cpp.write_text(prefix.replace('URI_DECODER_SOURCE', uri_class + uri_impl) + header + declarations + match + options + parser + suffix)
    subprocess.run(['xcrun', 'clang++', '-std=c++17', '-O1', str(cpp), '-o', str(output / 'original-driver')], check=True)
    (output / 'provenance.json').write_text(json.dumps({
        'source_sha256': source['sha256'],
        'sdk_revision': '00891b1a251ec6b56a9819c6e2fedad7a9de5372',
        'parser': 'Unpatched runtime/bin/dartdev_options.cc + options.cc + option registration macros',
        'stubs': 'CommandLineOptions container, OS regular-file existence, Platform argv storage, Syslog; unreachable environment callback',
    }, indent=2) + '\n')


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--out', required=True)
    build(parser.parse_args().out)
