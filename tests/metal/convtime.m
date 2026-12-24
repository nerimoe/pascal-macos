// GPU time of repeated MPSGraph convolutions on the MX250. convtime [repeats]
#import <MetalPerformanceShadersGraph/MetalPerformanceShadersGraph.h>
int main(int c,char**v){@autoreleasepool{ int n=c>1?atoi(v[1]):30; id<MTLDevice> d=nil;
 for(id<MTLDevice> x in MTLCopyAllDevices()) if([x.name containsString:@"MX250"]) d=x; if(!d){puts("FAIL no MX250");return 1;}
 id<MTLCommandQueue> q=[d newCommandQueue];
 struct{int k,in,out,g,h,w;const char*s;} T[]={{3,64,64,1,270,480,"conv3x3 64"},{3,32,32,32,270,480,"depthwise3x3 32"},{1,64,64,1,270,480,"conv1x1 64"},{3,128,128,1,68,120,"conv3x3 128"}};
 for(int t=0;t<4;t++){@autoreleasepool{ MPSGraph*g=[MPSGraph new]; NSArray*is=@[@1,@(T[t].h),@(T[t].w),@(T[t].in)];
  NSUInteger wn=T[t].k*T[t].k*(T[t].in/T[t].g)*T[t].out; NSMutableData*w=[NSMutableData dataWithLength:wn*4]; float*wp=w.mutableBytes; for(NSUInteger i=0;i<wn;i++)wp[i]=((i*37)%101-50)/5000.f;
  NSUInteger xn=(NSUInteger)T[t].h*T[t].w*T[t].in; id<MTLBuffer> xb=[d newBufferWithLength:xn*4 options:0]; float*xp=xb.contents; for(NSUInteger i=0;i<xn;i++)xp[i]=(i%97)/97.f;
  MPSGraphTensor*x=[g placeholderWithShape:is dataType:MPSDataTypeFloat32 name:nil];
  MPSGraphTensor*k=[g constantWithData:w shape:@[@(T[t].k),@(T[t].k),@(T[t].in/T[t].g),@(T[t].out)] dataType:MPSDataTypeFloat32];
  MPSGraphConvolution2DOpDescriptor*cd=[MPSGraphConvolution2DOpDescriptor descriptorWithStrideInX:1 strideInY:1 dilationRateInX:1 dilationRateInY:1 groups:T[t].g paddingStyle:MPSGraphPaddingStyleTF_SAME dataLayout:MPSGraphTensorNamedDataLayoutNHWC weightsLayout:MPSGraphTensorNamedDataLayoutHWIO];
  MPSGraphTensor*y=[g absoluteWithTensor:x name:nil]; /* the input is in system memory */ for(int i=0;i<4;i++) y=[g reLUWithTensor:[g convolution2DWithSourceTensor:y weightsTensor:k descriptor:cd name:nil] name:nil];
  y=[g reductionSumWithTensor:y axes:@[@1,@2] name:nil];
  MPSGraphTensorData*xd=[[MPSGraphTensorData alloc]initWithMTLBuffer:xb shape:is dataType:MPSDataTypeFloat32];
  double best=1e9,sum=0; for(int i=0;i<n+12;i++)@autoreleasepool{ double a=CFAbsoluteTimeGetCurrent(); [g runWithMTLCommandQueue:q feeds:@{x:xd} targetTensors:@[y] targetOperations:nil]; double e=CFAbsoluteTimeGetCurrent()-a; if(i>=12){sum+=e; if(e<best)best=e;} }
  printf("%-18s mean %7.2f ms best %7.2f ms\n",T[t].s,sum/n*1e3,best*1e3); fflush(stdout);}}
}return 0;}
