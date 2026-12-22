#import <Foundation/Foundation.h>
#import <CommonCrypto/CommonDigest.h>
#import "../Vendor/lz4/lz4.h"
#import "../Vendor/lz4/lz4hc.h"
#include <stdio.h>
static uint32_t B32(const uint8_t *p){return (uint32_t)p[0]<<24|(uint32_t)p[1]<<16|(uint32_t)p[2]<<8|p[3];}
static uint64_t B64(const uint8_t *p){return (uint64_t)B32(p)<<32|B32(p+4);}
static void W32(uint8_t *p,uint32_t v){p[0]=v>>24;p[1]=v>>16;p[2]=v>>8;p[3]=v;}
static void W64(uint8_t *p,uint64_t v){W32(p,(uint32_t)(v>>32));W32(p+4,(uint32_t)v);}
static BOOL BF(NSError **error,NSString *message){if(error)*error=[NSError errorWithDomain:@"HollowBundle" code:1 userInfo:@{NSLocalizedDescriptionKey:message}];return NO;}
// Parse the supported UnityFS8 layout with bounded metadata and independent block bounds.
static NSDictionary *BRead(FILE *f,NSError **error){
 uint8_t h[1024];size_t got=fread(h,1,sizeof(h),f);if(got<48||memcmp(h,"UnityFS\0",8)||B32(h+8)!=8){BF(error,@"Unsupported Unity bundle header.");return nil;}NSUInteger at=12;for(int i=0;i<2;i++){while(at<got&&h[at])at++;if(at>=got)return nil;at++;}if(at+20>got)return nil;NSUInteger patch=at;uint64_t total=B64(h+at);uint32_t packed=B32(h+at+8),raw=B32(h+at+12),flags=B32(h+at+16);at=(at+20+15)&~15UL;
 if(fseeko(f,0,SEEK_END)||ftello(f)<0||(uint64_t)ftello(f)!=total||!packed||!raw||packed>32*1024*1024||raw>32*1024*1024||(flags&~0x2ffU)||total<at||packed>total-at)return nil;
 uint64_t meta=(flags&128)?total-packed:at;NSMutableData *p=[NSMutableData dataWithLength:packed],*m=[NSMutableData dataWithLength:raw];if(fseeko(f,meta,SEEK_SET)||fread(p.mutableBytes,1,packed,f)!=packed)return nil;unsigned mode=flags&63;if(mode==0){if(packed!=raw)return nil;memcpy(m.mutableBytes,p.bytes,raw);}else if((mode!=2&&mode!=3)||LZ4_decompress_safe(p.bytes,m.mutableBytes,packed,raw)!=(int)raw)return nil;
 const uint8_t *b=m.bytes;if(raw<24)return nil;uint32_t count=B32(b+16);if(count>1000000||(uint64_t)count*10+24>raw)return nil;uint64_t payload=(flags&128)?at:at+packed;if(flags&512)payload=(payload+15)&~15ULL;uint64_t sum=0,unpacked=0;
 for(uint32_t i=0;i<count;i++){const uint8_t *r=b+20+i*10;uint32_t u=B32(r),c=B32(r+4);unsigned mode=r[9]&63;if(!u||!c||(mode!=0&&mode!=2&&mode!=3)||(mode==0&&u!=c)||(mode&&(u>256*1024*1024||c>256*1024*1024)))return nil;sum+=c;unpacked+=u;}
 if(payload>total||sum>total-payload||((flags&128)&&(payload>meta||sum>meta-payload)))return nil;
 NSUInteger nodeStart=20+(NSUInteger)count*10,pos=nodeStart;uint32_t nodes=B32(b+pos);pos+=4;if(nodes>1000000)return nil;for(uint32_t i=0;i<nodes;i++){if(pos+20>raw)return nil;uint64_t o=B64(b+pos),n=B64(b+pos+8);if(o>unpacked||n>unpacked-o)return nil;pos+=20;while(pos<raw&&b[pos])pos++;if(pos>=raw)return nil;pos++;}if(pos!=raw)return nil;
 return @{@"header":[NSData dataWithBytes:h length:at],@"patch":@(patch),@"metadata":m,@"payload":@(payload),@"blocks":@(count),@"nodes":@(nodes),@"node_start":@(nodeStart),@"total":@(total)};
}
// Hands the decoded stream to consume in order. Stored blocks (one per bundle in the Mac games, up to
// hundreds of MB) are read in bounded pieces, never as a whole.
static BOOL BDecode(FILE *file,NSDictionary *layout,BOOL(^consume)(NSData *),NSData **digest,NSError **error){
 if(fseeko(file,[layout[@"payload"] unsignedLongLongValue],SEEK_SET))return BF(error,@"Unity block decode or write failed.");NSData *metadata=layout[@"metadata"];const uint8_t *b=metadata.bytes;CC_SHA256_CTX hash;CC_SHA256_Init(&hash);BOOL okay=YES;
 for(uint32_t i=0;okay&&i<[layout[@"blocks"] unsignedIntValue];i++){const uint8_t *r=b+20+i*10;uint32_t u=B32(r),c=B32(r+4);unsigned mode=r[9]&63;
  for(uint32_t left=c;okay&&left;){@autoreleasepool{uint32_t take=mode?c:MIN(left,(uint32_t)1048576);NSMutableData *packed=[NSMutableData dataWithLength:take],*raw=mode?[NSMutableData dataWithLength:u]:packed;
   okay=fread(packed.mutableBytes,1,take,file)==take;if(okay&&mode)okay=LZ4_decompress_safe(packed.bytes,raw.mutableBytes,c,u)==(int)u;
   if(okay){CC_SHA256_Update(&hash,raw.bytes,(CC_LONG)raw.length);if(consume)okay=consume(raw);}
   left-=take;}}
 }
 if(!okay)return BF(error,@"Unity block decode or write failed.");uint8_t bytes[32];CC_SHA256_Final(bytes,&hash);if(digest)*digest=[NSData dataWithBytes:bytes length:32];return YES;
}
static NSString *BName(NSString *message,NSURL *source){return [NSString stringWithFormat:@"%@ (%@)",message,source.lastPathComponent];}
// Same layout as the Mac builder: independent 128 KiB LZ4HC blocks, stored when they do not shrink.
BOOL HLRecompressUnityBundle(NSURL *source,NSURL *destination,NSDictionary **report,NSError **error){
 NSString *input=source.URLByResolvingSymlinksInPath.path,*output=destination.URLByResolvingSymlinksInPath.path;if([input isEqual:output])return BF(error,@"Bundle output must be separate from original.");FILE *in=fopen(input.fileSystemRepresentation,"rb");if(!in)return BF(error,BName(@"Cannot read original bundle.",source));NSDictionary *layout=BRead(in,error);if(!layout){fclose(in);return BF(error,BName(@"Unsupported or malformed Unity bundle.",source));}
 NSString *partial=[output stringByAppendingFormat:@".%@.partial",NSUUID.UUID.UUIDString];FILE *out=fopen(partial.fileSystemRepresentation,"wb+");if(!out){fclose(in);return BF(error,BName(@"Cannot create compressed bundle.",source));}
 enum{BChunk=131072};NSData *original=layout[@"metadata"];NSUInteger nodeStart=[layout[@"node_start"] unsignedIntegerValue];NSMutableData *header=[layout[@"header"] mutableCopy],*records=[NSMutableData new];
 int bound=LZ4_compressBound(BChunk);uint8_t *chunk=malloc(BChunk),*small=malloc(bound);void *state=malloc(LZ4_sizeofStateHC());__block NSUInteger held=0;NSData *originalHash=nil;
 BOOL okay=chunk&&small&&state&&fwrite(header.bytes,1,header.length,out)==header.length;
 BOOL(^flush)(void)=^BOOL{int size=LZ4_compress_HC_extStateHC(state,(const char *)chunk,(char *)small,(int)held,bound,12);if(size<=0)return NO;BOOL use=(NSUInteger)size<held;uint32_t stored=use?(uint32_t)size:(uint32_t)held;
  uint8_t record[10]={0};W32(record,(uint32_t)held);W32(record+4,stored);record[9]=use?3:0;[records appendBytes:record length:10];held=0;return fwrite(use?small:chunk,1,stored,out)==stored;};
 if(okay)okay=BDecode(in,layout,^BOOL(NSData *raw){const uint8_t *bytes=raw.bytes;NSUInteger left=raw.length;while(left){NSUInteger n=MIN(left,(NSUInteger)BChunk-held);memcpy(chunk+held,bytes,n);held+=n;bytes+=n;left-=n;if(held==BChunk&&!flush())return NO;}return YES;},&originalHash,error);
 if(okay&&held)okay=flush();
 free(chunk);free(small);free(state);fclose(in);
 // Content hash field and node directory stay byte-identical; only the block list is new.
 NSMutableData *meta=[[original subdataWithRange:NSMakeRange(0,16)] mutableCopy];uint8_t count4[4];W32(count4,(uint32_t)(records.length/10));[meta appendBytes:count4 length:4];[meta appendData:records];[meta appendData:[original subdataWithRange:NSMakeRange(nodeStart,original.length-nodeStart)]];
 uint64_t total=0;if(okay){NSMutableData *packed=[NSMutableData dataWithLength:LZ4_compressBound((int)meta.length)];int count=LZ4_compress_HC(meta.bytes,packed.mutableBytes,(int)meta.length,(int)packed.length,12);okay=count>0&&fwrite(packed.bytes,1,count,out)==(size_t)count;if(okay){off_t end=ftello(out);okay=end>=0;total=end;NSUInteger patch=[layout[@"patch"] unsignedIntegerValue];W64((uint8_t *)header.mutableBytes+patch,total);W32((uint8_t *)header.mutableBytes+patch+8,count);W32((uint8_t *)header.mutableBytes+patch+12,(uint32_t)meta.length);W32((uint8_t *)header.mutableBytes+patch+16,0xc3);okay=okay&&!fseeko(out,0,SEEK_SET)&&fwrite(header.bytes,1,header.length,out)==header.length;}}if(fclose(out))okay=NO;
 // Independent read-back parser; unchanged directory bytes plus complete decoded-stream SHA covers every node.
 if(okay){FILE *check=fopen(partial.fileSystemRepresentation,"rb");NSDictionary *parsed=check?BRead(check,error):nil;NSData *hash=nil;okay=parsed&&BDecode(check,parsed,nil,&hash,error)&&[hash isEqual:originalHash];NSUInteger start=[parsed[@"node_start"] unsignedIntegerValue];NSData *actual=parsed[@"metadata"];if(okay)okay=actual.length-start==original.length-nodeStart&&!memcmp((uint8_t *)actual.bytes+start,(uint8_t *)original.bytes+nodeStart,original.length-nodeStart);if(check)fclose(check);}
 if(okay)okay=[NSFileManager.defaultManager moveItemAtPath:partial toPath:output error:error];if(!okay){[NSFileManager.defaultManager removeItemAtPath:partial error:nil];if(error&&!*error)BF(error,BName(@"Lossless bundle verification failed.",source));return NO;}
 if(report)*report=@{@"original_bytes":layout[@"total"],@"compressed_bytes":@(total),@"nodes":layout[@"nodes"],@"decoded_stream_sha256_identical":@YES,@"directory_metadata_identical":@YES};return YES;
}
