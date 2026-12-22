#!/usr/bin/env python3
"""Convert small project-authored Mac libraries with the phone's own converter (Mac/Xcode)."""
from pathlib import Path
import subprocess,struct,sys,tempfile
ROOT=Path(__file__).resolve().parents[1];sys.path.insert(0,str(ROOT/'tools'))
import native_imports
def commands(data):
 count=struct.unpack_from('<I',data,16)[0];pos=32
 for _ in range(count):
  cmd,size=struct.unpack_from('<II',data,pos);yield cmd,data[pos:pos+size];pos+=size
with tempfile.TemporaryDirectory(prefix='hollow-macho-test-') as temp:
 work=Path(temp);driver=work/'driver.m'
 driver.write_text('''#import <Foundation/Foundation.h>
extern NSData *HLConvertMacMachO(NSData *,NSDictionary *,NSDictionary *,NSError **);
int main(int argc,char **argv){@autoreleasepool{NSError *e=nil;NSDictionary *map=argc>4?@{@(argv[3]):@(argv[4])}:@{};NSData *d=HLConvertMacMachO([NSData dataWithContentsOfFile:@(argv[1])],map,@{},&e);if(!d){fprintf(stderr,"%s\\n",e.description.UTF8String);return 1;}return [d writeToFile:@(argv[2]) atomically:YES]?0:1;}}
''')
 tool=work/'test';subprocess.run(['xcrun','--sdk','macosx','clang','-fobjc-arc','-framework','Foundation',str(ROOT/'Sources/MachOConverter.m'),str(driver),'-o',str(tool)],check=True)
 (work/'a.c').write_text('int answer(void){return 42;}\n')
 def build(name,*flags):
  out=work/name;subprocess.run(['xcrun','--sdk','macosx','clang','-target','arm64-apple-macos11','-dynamiclib',str(work/'a.c'),'-o',str(out),*flags],check=True);return out
 # Like a Burst bundle: imports nothing and has no room for another load command.
 tight=build('tight.dylib','-nostdlib','-Wl,-headerpad,0');out=work/'tight.out'
 assert not native_imports.dylibs(tight),native_imports.dylibs(tight)
 subprocess.run([str(tool),str(tight),str(out)],check=True)
 converted=list(commands(out.read_bytes()))
 assert all(cmd!=0x8000001c for cmd,_ in converted)
 assert [struct.unpack_from('<I',c,8)[0] for cmd,c in converted if cmd==0x32]==[2]
 # A library with dependencies still gets the shim search path and its mapped import.
 old='/usr/lib/libSystem.B.dylib';new='@rpath/libShim_libSystem.dylib'
 roomy=build('roomy.dylib','-Wl,-headerpad,1000');out=work/'roomy.out'
 subprocess.run([str(tool),str(roomy),str(out),old,new],check=True)
 assert native_imports.dylibs(out)==[new]
 assert any(cmd==0x8000001c and b'@executable_path/Frameworks\0' in c for cmd,c in commands(out.read_bytes()))
print('Phone Mach-O converter checks passed.')
