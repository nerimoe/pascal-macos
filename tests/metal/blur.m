// blur [sigma] [w h] [fmt]: time of MPSImageGaussianBlur per kernel
#import <Metal/Metal.h>
#import <MetalPerformanceShaders/MetalPerformanceShaders.h>
int main(int c,char**v){@autoreleasepool{
 id<MTLDevice> d=nil; for(id<MTLDevice> x in MTLCopyAllDevices()) if([x.name containsString:getenv("DEV")?@(getenv("DEV")):@"NVIDIA"]) d=x;
 float sg=c>1?atof(v[1]):2; int w=c>3?atoi(v[2]):4208,h=c>3?atoi(v[3]):3120; int f=c>4?atoi(v[4]):MTLPixelFormatRGBA8Unorm;
 int bpp=f==MTLPixelFormatRGBA8Unorm?4:f==MTLPixelFormatR8Unorm?1:f==MTLPixelFormatRGBA32Float?16:f==MTLPixelFormatRGBA16Float?8:4;
 MTLTextureDescriptor*t=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:f width:w height:h mipmapped:NO]; t.usage=MTLTextureUsageShaderRead|MTLTextureUsageShaderWrite; t.storageMode=MTLStorageModeManaged;
 id<MTLTexture> a=[d newTextureWithDescriptor:t],b=[d newTextureWithDescriptor:t]; uint8_t*p=malloc((size_t)w*h*bpp);
 for(size_t i=0;i<(size_t)w*h*bpp;i++)p[i]=(i*2654435761u)>>24; if(f==MTLPixelFormatRGBA32Float||f==MTLPixelFormatR32Float)for(size_t i=0;i<(size_t)w*h*bpp/4;i++)((float*)p)[i]=(i*2654435761u>>8)/16777216.f;
 [a replaceRegion:MTLRegionMake2D(0,0,w,h) mipmapLevel:0 withBytes:p bytesPerRow:w*bpp];
 id<MTLCommandQueue> q=[d newCommandQueue]; MPSImageGaussianBlur*g=[[MPSImageGaussianBlur alloc] initWithDevice:d sigma:sg]; g.edgeMode=MPSImageEdgeModeClamp;
 double best=1e9; for(int r=0;r<6;r++){ id<MTLCommandBuffer> cb=[q commandBuffer]; [g encodeToCommandBuffer:cb sourceTexture:a destinationTexture:b]; if(r==5){id<MTLBlitCommandEncoder> e=[cb blitCommandEncoder];[e synchronizeResource:b];[e endEncoding];} [cb commit];[cb waitUntilCompleted]; if(cb.error)printf("ERR %s\n",cb.error.description.UTF8String); if(r<5)best=MIN(best,cb.GPUEndTime-cb.GPUStartTime);}
 [b getBytes:p bytesPerRow:w*bpp fromRegion:MTLRegionMake2D(0,0,w,h) mipmapLevel:0]; uint32_t k=2166136261u; for(size_t i=0;i<(size_t)w*h*bpp;i++)k=(k^p[i])*16777619u;
 if(getenv("OUT")){FILE*o=fopen(getenv("OUT"),"wb");fwrite(p,bpp,(size_t)w*h,o);fclose(o);}
 printf("sigma %.2f %dx%d fmt %d: %.2f ms hash %08x\n",sg,w,h,f,best*1e3,k);
}}
