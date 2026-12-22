#!/usr/bin/env python3
"""Recompress synthetic UnityFS bundles with the phone's own code and read them back independently (Mac/Xcode)."""
from pathlib import Path
import hashlib,os,struct,subprocess,tempfile
import lz4.block
ROOT=Path(__file__).resolve().parents[1];CHUNK=131072
def write(path,blocks,nodes,flags):
 meta=b'H'*16+struct.pack('>I',len(blocks))+b''.join(struct.pack('>IIH',u,len(c),f) for u,c,f in blocks)
 meta+=struct.pack('>I',len(nodes))+b''.join(struct.pack('>qqI',o,n,4)+name+b'\0' for o,n,name in nodes)
 packed=lz4.block.compress(meta,store_size=False);head=b'UnityFS\0'+struct.pack('>I',8)+b'5.x.x\0'+b'0.0.0\0';at=(len(head)+20+15)&~15
 body=at+len(packed);pad=-body%16 if flags&0x200 else 0;total=body+pad+sum(len(c) for _,c,_ in blocks)
 with open(path,'wb') as f:
  f.write((head+struct.pack('>QIII',total,len(packed),len(meta),flags)).ljust(at,b'\0')+packed+bytes(pad))
  for _,c,_ in blocks:f.write(c)
def read(path):
 with open(path,'rb') as f:
  d=f.read(256);assert d[:8]==b'UnityFS\0';p=12
  for _ in range(2):p=d.index(b'\0',p)+1
  total,packed,raw,flags=struct.unpack_from('>QIII',d,p);assert total==path.stat().st_size and flags==0xc3
  f.seek(total-packed);meta=lz4.block.decompress(f.read(packed),uncompressed_size=raw);count=struct.unpack_from('>I',meta,16)[0]
  f.seek((p+20+15)&~15);digest=hashlib.sha256();sizes=[]
  for i in range(count):
   u,c,flag=struct.unpack_from('>IIH',meta,20+10*i);x=f.read(c);assert flag in(0,3);x=lz4.block.decompress(x,uncompressed_size=u) if flag else x
   assert len(x)==u;digest.update(x);sizes.append(u)
  assert f.tell()==total-packed
 return digest.hexdigest(),sizes,meta[:16],meta[20+10*count:]
with tempfile.TemporaryDirectory(prefix='hollow-bundle-test-') as temp:
 work=Path(temp);driver=work/'driver.m'
 driver.write_text('''#import <Foundation/Foundation.h>
#include <sys/resource.h>
extern BOOL HLRecompressUnityBundle(NSURL *,NSURL *,NSDictionary **,NSError **);
int main(int argc,char **argv){@autoreleasepool{NSError *e=nil;BOOL ok=HLRecompressUnityBundle([NSURL fileURLWithPath:@(argv[1])],[NSURL fileURLWithPath:@(argv[2])],nil,&e);struct rusage r;getrusage(RUSAGE_SELF,&r);printf("%ld\\n",(long)r.ru_maxrss);if(!ok)fprintf(stderr,"%s\\n",e.localizedDescription.UTF8String);return ok?0:1;}}
''')
 tool=work/'test';subprocess.run(['xcrun','--sdk','macosx','clang','-O2','-fobjc-arc','-framework','Foundation',str(ROOT/'Sources/BundleCompression.m'),str(ROOT/'Vendor/lz4/lz4.c'),str(ROOT/'Vendor/lz4/lz4hc.c'),str(driver),'-o',str(tool)],check=True)
 def check(name,blocks,nodes,flags,data):
  source,out=work/(name+'.bundle'),work/(name+'.out');write(source,blocks,nodes,flags)
  peak=int(subprocess.run([str(tool),str(source),str(out)],check=True,capture_output=True,text=True).stdout)
  digest,sizes,head,tail=read(out);assert digest==hashlib.sha256(data).hexdigest() and head==b'H'*16
  assert all(s==CHUNK for s in sizes[:-1]) and 0<sizes[-1]<=CHUNK and sum(sizes)==len(data)
  assert tail==struct.pack('>I',len(nodes))+b''.join(struct.pack('>qqI',o,n,4)+x+b'\0' for o,n,x in nodes)
  assert not list(work.glob('*.partial'));print(name,len(data),'bytes, peak memory',peak);source.unlink();out.unlink();return peak
 # Like Sea of Sorrow's areabay atlas: one stored, streamed block larger than 256 MiB.
 unit=os.urandom(300000)+bytes(range(256))*2900;big=(unit*(420_000_000//len(unit)+1))[:417_900_128]
 assert check('large',[(len(big),big,0x40)],[(0,1000,b'CAB-a'),(1000,len(big)-1000,b'CAB-a.resS')],0x243,big)<120_000_000
 del big
 mixed=[os.urandom(70001),b'silk'*90000,b'x'];check('mixed',[(len(mixed[0]),mixed[0],0),(len(mixed[1]),lz4.block.compress(mixed[1],store_size=False),3),(1,b'x',0)],[(0,430002,b'CAB-b')],0x243,b''.join(mixed))
 # Damaged input must fail with the file named, and leave nothing behind.
 bad=work/'bad.bundle';write(bad,[(500,os.urandom(400),3)],[(0,500,b'CAB-c')],0x243);r=subprocess.run([str(tool),str(bad),str(work/'bad.out')],capture_output=True,text=True)
 assert r.returncode and not (work/'bad.out').exists() and not list(work.glob('*.partial')),r
print('Phone bundle compression checks passed.')
