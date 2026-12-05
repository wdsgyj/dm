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
 compiler = [os.environ['DM_BOOTSTRAP_DM'], 'run', 'gen_snapshot', '--runtime-mode=profile']
 run([*compiler,'--snapshot_kind=core',
      '--snapshot_data='+str(data),'--snapshot_text='+str(text),ROOT/'toolchains/dart-sdk/lib/_internal/vm_platform.dill'])
 # Embed the original CFE service and platform just as upstream dartvm does.
 # No second VM, extracted helper executable or network fetch is involved.
 platform=ROOT/'toolchains/dart-sdk/lib/_internal/vm_platform.dill'
 service=target/'kernel_service.dill'
 project=Path(os.environ['DM_DART_PROJECT'])
 run([os.environ['DM_BOOTSTRAP_DM'],'gen_kernel','--platform='+str(platform),
      '--packages='+str(project/'.dart_tool/package_config.json'),'--no-aot',
      '--no-embed-sources','-Dsdk_hash='+subprocess.check_output(
          ['git','rev-parse','--short=10','HEAD'],cwd=SDK,text=True).strip(),
      '-o',service,project.parent/'vendor/vm/bin/kernel_service.dart'])
 assembly=[]
 for symbol,path,section in [('kDartCoreSnapshotData',data,'__const'),
                             ('kDartCoreSnapshotText',text,'__text'),
                             ('kKernelServiceDill',service,'__const'),
                             ('kPlatformDill',platform,'__const')]:
  assembly.append(f' .section __TEXT,{section}\n .p2align 4\n .globl _{symbol}\n_{symbol}:\n .incbin "{path}"\n')
  if symbol in {'kKernelServiceDill','kPlatformDill'}:
   assembly.append(f' .p2align 3\n .globl _{symbol}Size\n_{symbol}Size:\n .quad {path.stat().st_size}\n')
 (target/'core.S').write_text(''.join(assembly))
 (target/'BUILD.gn').write_text('''source_set("core") { sources = [ "core.S" ] }
static_library("jit") {
  complete_static_lib = true
  deps = [ ":core", "//runtime/bin:dartvm_set", "//runtime/bin:common_embedder_dart_io", "//runtime/bin:native_assets_api", "//runtime:libdart_jit", "//runtime/platform:libdart_platform_jit" ]
}
''')
 parser=argparse.ArgumentParser();gn.AddCommonConfigurationArgs(parser);gn.AddCommonGnOptionArgs(parser);gn.AddOtherArgs(parser)
 args=parser.parse_args(['--mode=release','--arch=arm64']);gn.ProcessOptions(args)
 config=gn.ToGnArgs(args,'release','arm64','host','none',args.verify_sdk_hash,args.git_version)
 config.update(clang_prefix=subprocess.check_output(['xcrun','--find','clang'],text=True).strip().rsplit('/',1)[0],
               dart_support_perfetto=True,exclude_kernel_service=False,include_experimental_vm_service=False)
 # Standalone rebuilds need the same local Xcode toolchain stamp as full builds.
 stamp=SDK/'buildtools/mac-arm64/clang/.versions/clang.cipd_version'
 stamp.parent.mkdir(parents=True,exist_ok=True)
 identity=subprocess.check_output(['xcrun','clang','--version'])
 stamp.write_text(json.dumps({'instance_id':'local-xcode-'+hashlib.sha256(identity).hexdigest()[:16]}))
 wrapper=ROOT/'toolchains/xcode-bin';wrapper.mkdir(parents=True,exist_ok=True)
 for tool in Path(config['clang_prefix']).iterdir():
  tool_dest=wrapper/tool.name
  if not tool_dest.exists():tool_dest.symlink_to(tool)
 for name in ['llvm-ar','llvm-strip']:
  tool_dest=wrapper/name
  if not tool_dest.exists():tool_dest.symlink_to(llvm_bin()/name)
 for name,path in [('bin',wrapper),('lib',Path(config['clang_prefix']).parent/'lib')]:
  tool_dest=stamp.parent.parent/name
  if not tool_dest.exists():tool_dest.symlink_to(path)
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
 (dest/'build.json').write_text(json.dumps({'symbol':'dm_dartvm_main','command':'dartvm','dispatch':'before-vm-start','jit_capabilities':1,
   'execution':'original nonproduct JIT with embedded kernel service, debugger and VM service; entered before VM initialization',
   'archive_sha256':hashlib.sha256(output.read_bytes()).hexdigest(),'gn_args':config},indent=2)+'\n')
 print('DM_NATIVE_JIT_PASS',output)
if __name__=='__main__':main()
