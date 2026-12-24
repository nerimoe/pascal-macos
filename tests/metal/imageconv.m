// cv KW KH [w h fmt]: time of MPSImageConvolution
#import <Metal/Metal.h>
#import <MetalPerformanceShaders/MetalPerformanceShaders.h>
int main(int c,char**v){@autoreleasepool{
 id<MTLDevice> d=nil; for(id<MTLDevice> x in MTLCopyAllDevices()) if([x.name containsString:getenv("DEV")?@(getenv("DEV")):@"NVIDIA"]) d=x;
 int kw=atoi(v[1]),kh=atoi(v[2]),w=c>4?atoi(v[3]):3888,h=c>4?atoi(v[4]):5184,f=c>5?atoi(v[5]):70; int bpp=f==70||f==55?4:f==115?8:f==125?16:1;
 MTLTextureDescriptor*t=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:f width:w height:h mipmapped:NO]; t.usage=3; t.storageMode=MTLStorageModeManaged; id<MTLTexture> a=[d newTextureWithDescriptor:t],b=[d newTextureWithDescriptor:t]; size_t n=(size_t)w*h*bpp; uint8_t*p=malloc(n); for(size_t i=0;i<n;i++)p[i]=((uint32_t)i*2654435761u)>>24; if(f==125||f==55)for(size_t i=0;i<n/4;i++)((float*)p)[i]=((uint32_t)i*2654435761u>>8)/16777216.f; if(f==115)for(size_t i=0;i<n/2;i++)((uint16_t*)p)[i]=0x3000+(((uint32_t)i*2654435761u)>>20);
 [a replaceRegion:MTLRegionMake2D(0,0,w,h) mipmapLevel:0 withBytes:p bytesPerRow:w*bpp]; float*k=malloc(kw*kh*4),s=0; for(int y=0;y<kh;y++)for(int x=0;x<kw;x++){float q=exp(-(pow((x-kw/2)/(kw/5.+.1),2)+pow((y-kh/2)/(kh/5.+.1),2))/2)*(1+.1*x/kw+.07*y/kh);k[y*kw+x]=q;s+=q;} for(int i=0;i<kw*kh;i++)k[i]/=s;
 MPSImageConvolution*g=[[MPSImageConvolution alloc] initWithDevice:d kernelWidth:kw kernelHeight:kh weights:k]; g.edgeMode=getenv("ZERO")?MPSImageEdgeModeZero:MPSImageEdgeModeClamp; g.bias=getenv("BIAS")?atof(getenv("BIAS")):0; id<MTLCommandQueue> q=[d newCommandQueue];
 double best=1e9; for(int r=0;r<16;r++){ id<MTLCommandBuffer> cb=[q commandBuffer]; [g encodeToCommandBuffer:cb sourceTexture:a destinationTexture:b]; if(r==15){id<MTLBlitCommandEncoder> e=[cb blitCommandEncoder];[e synchronizeResource:b];[e endEncoding];} [cb commit];[cb waitUntilCompleted]; if(cb.error)printf("ERR %s\n",cb.error.description.UTF8String); if(r<15)best=MIN(best,cb.GPUEndTime-cb.GPUStartTime);}
 [b getBytes:p bytesPerRow:w*bpp fromRegion:MTLRegionMake2D(0,0,w,h) mipmapLevel:0]; if(getenv("OUT")){FILE*o=fopen(getenv("OUT"),"wb");fwrite(p,1,n,o);fclose(o);} uint32_t z=2166136261u; for(size_t i=0;i<n;i++)z=(z^p[i])*16777619u;
 printf("%dx%d on %dx%d fmt %d: %.2f ms hash %08x\n",kw,kh,w,h,f,best*1e3,z);
}}
