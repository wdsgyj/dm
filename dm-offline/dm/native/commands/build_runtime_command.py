#!/usr/bin/env python3
"""Build dartaotruntime's CLI driver, sharing dm's linked AOT VM/runtime."""
from pathlib import Path
import argparse
import hashlib
import json
import subprocess
import sys
ROOT = Path(__file__).resolve().parents[3]
SDK = ROOT / 'projects/upstream/dart-sdk-stable'
sys.path.insert(0, str(SDK / 'tools'))
import gn
sys.path.insert(0, str(ROOT / 'projects/runtime/tools'))
from host_tools import llvm_bin

def run(command, **kwargs):
    subprocess.run(list(map(str, command)), check=True, **kwargs)

def main():
    # Only the AOT CLI driver receives this overlay. The runtime/JIT sources and
    # original archives stay unchanged; the callback supplies static buffers.
    sys.path.insert(0, str(ROOT / 'projects/patches'))
    from upstream_patches import manifest, prepare
    component = manifest()['components']['dart-aot-driver']
    overlay = ROOT / 'toolchains/patch-overlays/dart-aot-driver'
    prepare('dart-aot-driver', SDK, revision=component['revision'], output=overlay)
    import shutil
    source = SDK / 'runtime/bin/main_impl.cc'
    original = source.read_bytes()
    shutil.copy2(overlay / 'runtime/bin/main_impl.cc', source)
    try:
        build()
    finally:
        source.write_bytes(original)

def build():
    target = SDK / 'runtime/dm_driver'
    target.mkdir(exist_ok=True)
    (target / 'BUILD.gn').write_text('''static_library("driver") {
  complete_static_lib = true
  deps = [ "//runtime/bin:dartaotruntime_set", "//runtime/bin:common_embedder_dart_io_product", "//runtime/bin:native_assets_api_product", "//runtime/bin:shared_object_loaders_product" ]
}
''')
    parser = argparse.ArgumentParser()
    gn.AddCommonConfigurationArgs(parser); gn.AddCommonGnOptionArgs(parser); gn.AddOtherArgs(parser)
    args = parser.parse_args(['--mode=product','--arch=arm64']); gn.ProcessOptions(args)
    config = gn.ToGnArgs(args,'product','arm64','host','none',args.verify_sdk_hash,args.git_version)
    config.update(clang_prefix=subprocess.check_output(['xcrun','--find','clang'],text=True).strip().rsplit('/',1)[0],
                  dart_support_perfetto=False,exclude_kernel_service=True,include_experimental_vm_service=False)
    # The driver may be rebuilt alone by --reuse-native, before any Apple VM
    # build has prepared GN's unconditional local toolchain stamp.
    stamp = SDK / 'buildtools/mac-arm64/clang/.versions/clang.cipd_version'
    stamp.parent.mkdir(parents=True, exist_ok=True)
    identity = subprocess.check_output(['xcrun', 'clang', '--version'])
    stamp.write_text(json.dumps({'instance_id': 'local-xcode-' + hashlib.sha256(identity).hexdigest()[:16]}))
    wrapper = ROOT / 'toolchains/xcode-bin'
    wrapper.mkdir(parents=True, exist_ok=True)
    for tool in Path(config['clang_prefix']).iterdir():
        dest = wrapper / tool.name
        if not dest.exists():
            dest.symlink_to(tool)
    for name in ['llvm-ar', 'llvm-strip']:
        dest = wrapper / name
        if not dest.exists():
            dest.symlink_to(llvm_bin() / name)
    for name, target in [('bin', wrapper), ('lib', Path(config['clang_prefix']).parent / 'lib')]:
        dest = stamp.parent.parent / name
        if not dest.exists():
            dest.symlink_to(target)
    out = SDK / 'out/dm-host-backend-release'
    run([ROOT / 'toolchains/gn/gn','gen',out,'--root-target=//runtime/dm_driver:driver',
         '--args='+' '.join(gn.ToCommandLine(config))],cwd=SDK)
    run(['ninja','-C',out,'-j','6','runtime/dm_driver:driver'],cwd=SDK)
    archive = out / 'obj/runtime/dm_driver/libdriver.a'
    dest = ROOT / 'toolchains/inprocess/dartaotruntime'; dest.mkdir(parents=True,exist_ok=True)
    llvm = llvm_bin()
    output = dest / 'libdartaotruntime-driver.a'
    run([llvm/'llvm-objcopy','--redefine-sym','_main=_dm_dartaotruntime_main',archive,output])
    run([llvm/'llvm-strip','-S',output])
    (dest/'build.json').write_text(json.dumps({
        'symbol':'dm_dartaotruntime_main','command':'dartaotruntime','dispatch':'before-vm-start',
        'shared_runtime':'dm host release AOT runtime; no additional VM copy',
        'linked_service_snapshot':1,
        'archive_sha256':hashlib.sha256(output.read_bytes()).hexdigest(),
        'gn_args':config,
    },indent=2)+'\n')
    print('DM_NATIVE_AOT_DRIVER_PASS',output)
if __name__=='__main__':main()
