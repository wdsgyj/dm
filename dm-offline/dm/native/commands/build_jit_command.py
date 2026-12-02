#!/usr/bin/env python3
"""Link the official JIT VM entry as an isolated native command module."""
from pathlib import Path
import argparse
import hashlib
import json
import os
import subprocess
import sys
from macho import expose
ROOT=Path(__file__).resolve().parents[3]
SDK=ROOT/'projects/upstream/dart-sdk-stable'
sys.path.insert(0,str(SDK/'tools'))
import gn
sys.path.insert(0, str(ROOT / 'projects/runtime/tools'))
from host_tools import llvm_bin

def run(command,**kwargs):subprocess.run(list(map(str,command)),check=True,**kwargs)

def main():
 target=SDK/'runtime/dm_jit';target.mkdir(exist_ok=True)
 dest=ROOT/'toolchains/inprocess/dartvm';dest.mkdir(parents=True,exist_ok=True)
 data=target/'core_data.bin';text=target/'core_text.bin'
 compiler = [os.environ['DM_BOOTSTRAP_DM'], 'gen_snapshot'] if 'DM_BOOTSTRAP_DM' in os.environ else [ROOT/'toolchains/dart-sdk/bin/utils/gen_snapshot']
 run([*compiler,'--snapshot_kind=core',
      '--snapshot_data='+str(data),'--snapshot_text='+str(text),ROOT/'toolchains/dart-sdk/lib/_internal/vm_platform_product.dill'])
 (target/'core.S').write_text(''' .section __TEXT,__const
 .p2align 4
 .globl _kDartCoreSnapshotData
_kDartCoreSnapshotData:
 .incbin "'''+str(data)+'''"
 .section __TEXT,__text
 .p2align 4
 .globl _kDartCoreSnapshotText
_kDartCoreSnapshotText:
 .incbin "'''+str(text)+'''"
''')
 (target/'BUILD.gn').write_text('''source_set("core") { sources = [ "core.S" ] }
static_library("jit") {
  complete_static_lib = true
  deps = [ ":core", "//runtime/bin:dartvm_set", "//runtime/bin:common_embedder_dart_io_product", "//runtime/bin:native_assets_api_product", "//runtime:libdart_jit", "//runtime/platform:libdart_platform_jit" ]
}
''')
 parser=argparse.ArgumentParser();gn.AddCommonConfigurationArgs(parser);gn.AddCommonGnOptionArgs(parser);gn.AddOtherArgs(parser)
 args=parser.parse_args(['--mode=product','--arch=arm64']);gn.ProcessOptions(args)
 config=gn.ToGnArgs(args,'product','arm64','host','none',args.verify_sdk_hash,args.git_version)
 config.update(clang_prefix=subprocess.check_output(['xcrun','--find','clang'],text=True).strip().rsplit('/',1)[0],
               dart_support_perfetto=False,exclude_kernel_service=True,include_experimental_vm_service=False)
 out=SDK/'out/dm-host-jit-release'
 run([ROOT/'toolchains/gn/gn','gen',out,'--root-target=//runtime/dm_jit:jit','--args='+' '.join(gn.ToCommandLine(config))],cwd=SDK)
 run(['ninja','-C',out,'-j',os.environ.get('DM_JOBS','10'),'runtime/dm_jit:jit'],cwd=SDK)
 archive=out/'obj/runtime/dm_jit/libjit.a';raw=dest/'raw.o'
 version=subprocess.check_output(['xcrun','--sdk','macosx','--show-sdk-version'],text=True).strip()
 run(['xcrun','ld','-r','-arch','arm64','-platform_version','macos','14.0',version,'-keep_private_externs','-all_load',archive,'-o',raw])
 llvm=llvm_bin()
 obj=dest/'dartvm.o'
 run([llvm/'llvm-objcopy','--redefine-sym','_main=_dm_dartvm_main',raw,obj])
 exports=dest/'exports.txt';exports.write_text('_dm_dartvm_main\n')
 run(['xcrun','nmedit','-s',exports,obj]);expose(obj,{'_dm_dartvm_main'});run([llvm/'llvm-strip','-S',obj])
 output=dest/'libdartvm.a';run(['xcrun','libtool','-static','-o',output,obj]);raw.unlink()
 (dest/'build.json').write_text(json.dumps({'symbol':'dm_dartvm_main','command':'dartvm','dispatch':'from-dart',
   'execution':'isolated statically linked JIT entry; Kernel input compiled by dm Dart frontend',
   'archive_sha256':hashlib.sha256(output.read_bytes()).hexdigest(),'gn_args':config},indent=2)+'\n')
 print('DM_NATIVE_JIT_PASS',output)
if __name__=='__main__':main()
