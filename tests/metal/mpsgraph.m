// mpsgraph: runs small MPSGraph networks on the NVIDIA device and compares every output with the Intel GPU.
//   clang -fobjc-arc -O2 -o mpsgraph mpsgraph.m -framework Metal -framework Foundation -framework MetalPerformanceShadersGraph -framework MetalPerformanceShaders
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <MetalPerformanceShadersGraph/MetalPerformanceShadersGraph.h>
#include <math.h>
typedef MPSGraphTensor *(^Net)(MPSGraph *g, MPSGraphTensor *x);
static NSData *rnd(NSUInteger n, unsigned seed, float scale) {
    NSMutableData *d = [NSMutableData dataWithLength:n * 4]; float *p = d.mutableBytes; unsigned s = seed * 2654435761u + 1;
    for (NSUInteger i = 0; i < n; i++) { s = s * 1664525u + 1013904223u; p[i] = ((s >> 8) / 8388608.0f - 1) * scale; }
    return d;
}
static MPSGraphTensor *konst(MPSGraph *g, NSArray<NSNumber *> *sh, unsigned seed, float scale) {
    NSUInteger n = 1; for (NSNumber *v in sh) n *= v.unsignedIntegerValue;
    return [g constantWithData:rnd(n, seed, scale) shape:sh dataType:MPSDataTypeFloat32];
}
static MPSGraphTensor *conv(MPSGraph *g, MPSGraphTensor *x, int in, int out, int k, int s, int dil, unsigned seed) {
    MPSGraphConvolution2DOpDescriptor *d = [MPSGraphConvolution2DOpDescriptor descriptorWithStrideInX:s strideInY:s dilationRateInX:dil dilationRateInY:dil
        groups:1 paddingStyle:MPSGraphPaddingStyleTF_SAME dataLayout:MPSGraphTensorNamedDataLayoutNHWC weightsLayout:MPSGraphTensorNamedDataLayoutHWIO];
    return [g convolution2DWithSourceTensor:x weightsTensor:konst(g, @[@(k), @(k), @(in), @(out)], seed, 1.0f / sqrtf(in * k * k)) descriptor:d name:nil];
}
static MPSGraphTensor *dw(MPSGraph *g, MPSGraphTensor *x, int c, int k, int s, unsigned seed) {
    MPSGraphDepthwiseConvolution2DOpDescriptor *d = [MPSGraphDepthwiseConvolution2DOpDescriptor descriptorWithStrideInX:s strideInY:s dilationRateInX:1 dilationRateInY:1
        paddingLeft:0 paddingRight:0 paddingTop:0 paddingBottom:0 paddingStyle:MPSGraphPaddingStyleTF_SAME dataLayout:MPSGraphTensorNamedDataLayoutNHWC weightsLayout:MPSGraphTensorNamedDataLayoutHWIO];
    return [g depthwiseConvolution2DWithSourceTensor:x weightsTensor:konst(g, @[@(k), @(k), @(c), @1], seed, 1.0f / k) descriptor:d name:nil];
}
static MPSGraphTensor *relu6(MPSGraph *g, MPSGraphTensor *x) {
    return [g clampWithTensor:x minValueTensor:[g constantWithScalar:0 dataType:MPSDataTypeFloat32] maxValueTensor:[g constantWithScalar:6 dataType:MPSDataTypeFloat32] name:nil];
}
static MPSGraphTensor *bias(MPSGraph *g, MPSGraphTensor *x, int c, unsigned seed) {
    return [g additionWithPrimaryTensor:x secondaryTensor:konst(g, @[@1, @1, @1, @(c)], seed, 0.3f) name:nil];
}
static NSData *run(id<MTLDevice> dev, Net net, NSArray *shape, NSString *__strong *why) {
    @autoreleasepool {
        MPSGraph *g = [MPSGraph new];
        MPSGraphTensor *x = [g placeholderWithShape:shape dataType:MPSDataTypeFloat32 name:nil], *y = net(g, x);
        NSUInteger n = 1; for (NSNumber *v in shape) n *= v.unsignedIntegerValue;
        MPSGraphTensorData *in = [[MPSGraphTensorData alloc] initWithDevice:[MPSGraphDevice deviceWithMTLDevice:dev] data:rnd(n, 7, 1) shape:shape dataType:MPSDataTypeFloat32];
        id<MTLCommandQueue> q = [dev newCommandQueue];
        MPSGraphTensorData *out = [g runWithMTLCommandQueue:q feeds:@{x: in} targetTensors:@[y] targetOperations:nil][y];
        MPSNDArray *a = out.mpsndarray; NSUInteger m = 1; for (NSNumber *v in out.shape) m *= v.unsignedIntegerValue;
        NSMutableData *r = [NSMutableData dataWithLength:m * 4]; [a readBytes:r.mutableBytes strideBytes:nil];
        *why = [out.shape componentsJoinedByString:@"x"]; return r;
    }
}
int main(int argc, char **argv) { @autoreleasepool {
    setvbuf(stdout, NULL, _IOLBF, 0);
    id<MTLDevice> nv = nil, ig = nil;
    for (id<MTLDevice> d in MTLCopyAllDevices()) if ([d.name containsString:@"NVIDIA"]) nv = d; else ig = d;
    if (!nv || !ig) { puts("needs both GPUs"); return 2; }
    NSArray *tests = @[
        @[@"conv3x3s2", @[@1, @144, @256, @3], ^(MPSGraph *g, MPSGraphTensor *x) { return conv(g, x, 3, 32, 3, 2, 1, 1); }],
        @[@"conv3x3s2_relu6", @[@1, @144, @256, @3], ^(MPSGraph *g, MPSGraphTensor *x) { return relu6(g, bias(g, conv(g, x, 3, 32, 3, 2, 1, 1), 32, 2)); }],
        @[@"conv3x3s1", @[@1, @64, @64, @16], ^(MPSGraph *g, MPSGraphTensor *x) { return conv(g, x, 16, 24, 3, 1, 1, 3); }],
        @[@"conv5x5", @[@1, @40, @48, @12], ^(MPSGraph *g, MPSGraphTensor *x) { return conv(g, x, 12, 20, 5, 1, 1, 3); }],
        @[@"conv3x3_dil2", @[@1, @40, @48, @12], ^(MPSGraph *g, MPSGraphTensor *x) { return conv(g, x, 12, 20, 3, 1, 2, 3); }],
        @[@"conv1x1", @[@1, @72, @128, @32], ^(MPSGraph *g, MPSGraphTensor *x) { return conv(g, x, 32, 16, 1, 1, 1, 4); }],
        @[@"conv1x1_relu6", @[@1, @36, @64, @96], ^(MPSGraph *g, MPSGraphTensor *x) { return relu6(g, bias(g, conv(g, x, 96, 144, 1, 1, 1, 4), 144, 5)); }],
        @[@"depthwise3x3", @[@1, @72, @128, @32], ^(MPSGraph *g, MPSGraphTensor *x) { return dw(g, x, 32, 3, 1, 5); }],
        @[@"depthwise3x3s2_relu6", @[@1, @72, @128, @96], ^(MPSGraph *g, MPSGraphTensor *x) { return relu6(g, dw(g, x, 96, 3, 2, 5)); }],
        @[@"mobilenet_block", @[@1, @144, @256, @3], ^(MPSGraph *g, MPSGraphTensor *x) {
            x = relu6(g, bias(g, conv(g, x, 3, 32, 3, 2, 1, 1), 32, 2)); x = relu6(g, bias(g, dw(g, x, 32, 3, 1, 2), 32, 3));
            x = bias(g, conv(g, x, 32, 16, 1, 1, 1, 4), 16, 5); x = relu6(g, bias(g, conv(g, x, 16, 96, 1, 1, 1, 6), 96, 7));
            x = relu6(g, bias(g, dw(g, x, 96, 3, 2, 8), 96, 9)); x = bias(g, conv(g, x, 96, 24, 1, 1, 1, 10), 24, 11);
            MPSGraphTensor *r = x; x = relu6(g, bias(g, conv(g, x, 24, 144, 1, 1, 1, 12), 144, 13)); x = relu6(g, bias(g, dw(g, x, 144, 3, 1, 14), 144, 15));
            x = bias(g, conv(g, x, 144, 24, 1, 1, 1, 16), 24, 17); return [g additionWithPrimaryTensor:x secondaryTensor:r name:nil]; }],
        @[@"matmul", @[@64, @96], ^(MPSGraph *g, MPSGraphTensor *x) { return [g matrixMultiplicationWithPrimaryTensor:x secondaryTensor:konst(g, @[@96, @80], 9, 0.1) name:nil]; }],
        @[@"softmax", @[@8, @1000], ^(MPSGraph *g, MPSGraphTensor *x) { return [g softMaxWithTensor:x axis:1 name:nil]; }],
        @[@"resize_bilinear", @[@1, @36, @64, @8], ^(MPSGraph *g, MPSGraphTensor *x) {
            return [g resizeTensor:x size:@[@72, @128] mode:MPSGraphResizeBilinear centerResult:YES alignCorners:NO layout:MPSGraphTensorNamedDataLayoutNHWC name:nil]; }],
        @[@"mean", @[@1, @36, @64, @8], ^(MPSGraph *g, MPSGraphTensor *x) { return [g meanOfTensor:x axes:@[@1, @2] name:nil]; }],
        @[@"maxpool", @[@1, @36, @64, @8], ^(MPSGraph *g, MPSGraphTensor *x) {
            return [g maxPooling2DWithSourceTensor:x descriptor:[MPSGraphPooling2DOpDescriptor descriptorWithKernelWidth:2 kernelHeight:2 strideInX:2 strideInY:2 paddingStyle:MPSGraphPaddingStyleTF_VALID dataLayout:MPSGraphTensorNamedDataLayoutNHWC] name:nil]; }],
        @[@"avgpool", @[@1, @36, @64, @8], ^(MPSGraph *g, MPSGraphTensor *x) {
            return [g avgPooling2DWithSourceTensor:x descriptor:[MPSGraphPooling2DOpDescriptor descriptorWithKernelWidth:3 kernelHeight:3 strideInX:2 strideInY:2 paddingStyle:MPSGraphPaddingStyleTF_SAME dataLayout:MPSGraphTensorNamedDataLayoutNHWC] name:nil]; }],
        @[@"sum_axis", @[@16, @64, @32], ^(MPSGraph *g, MPSGraphTensor *x) { return [g reductionSumWithTensor:x axis:1 name:nil]; }],
        @[@"max_axis", @[@16, @64, @32], ^(MPSGraph *g, MPSGraphTensor *x) { return [g reductionMaximumWithTensor:x axis:2 name:nil]; }],
        @[@"argmax", @[@16, @64, @32], ^(MPSGraph *g, MPSGraphTensor *x) { return [g castTensor:[g reductionArgMaximumWithTensor:x axis:2 name:nil] toType:MPSDataTypeFloat32 name:nil]; }],
        @[@"instnorm", @[@1, @36, @64, @8], ^(MPSGraph *g, MPSGraphTensor *x) {
            MPSGraphTensor *m = [g meanOfTensor:x axes:@[@1, @2] name:nil], *v = [g varianceOfTensor:x meanTensor:m axes:@[@1, @2] name:nil];
            return [g normalizationWithTensor:x meanTensor:m varianceTensor:v gammaTensor:nil betaTensor:nil epsilon:1e-5 name:nil]; }],
        @[@"half_conv", @[@1, @40, @48, @16], ^(MPSGraph *g, MPSGraphTensor *x) {
            MPSGraphConvolution2DOpDescriptor *d = [MPSGraphConvolution2DOpDescriptor descriptorWithStrideInX:1 strideInY:1 dilationRateInX:1 dilationRateInY:1 groups:1
                paddingStyle:MPSGraphPaddingStyleTF_SAME dataLayout:MPSGraphTensorNamedDataLayoutNHWC weightsLayout:MPSGraphTensorNamedDataLayoutHWIO];
            MPSGraphTensor *w = [g castTensor:konst(g, @[@3, @3, @16, @16], 3, 0.1f) toType:MPSDataTypeFloat16 name:nil];
            return [g castTensor:[g convolution2DWithSourceTensor:[g castTensor:x toType:MPSDataTypeFloat16 name:nil] weightsTensor:w descriptor:d name:nil] toType:MPSDataTypeFloat32 name:nil]; }],
        @[@"conv_transpose", @[@1, @20, @24, @16], ^(MPSGraph *g, MPSGraphTensor *x) {
            MPSGraphConvolution2DOpDescriptor *d = [MPSGraphConvolution2DOpDescriptor descriptorWithStrideInX:2 strideInY:2 dilationRateInX:1 dilationRateInY:1 groups:1
                paddingStyle:MPSGraphPaddingStyleTF_SAME dataLayout:MPSGraphTensorNamedDataLayoutNHWC weightsLayout:MPSGraphTensorNamedDataLayoutHWIO];
            return [g convolutionTranspose2DWithSourceTensor:x weightsTensor:konst(g, @[@3, @3, @8, @16], 3, 0.1f) outputShape:@[@1, @40, @48, @8] descriptor:d name:nil]; }],
        @[@"gather", @[@64, @32], ^(MPSGraph *g, MPSGraphTensor *x) {
            int32_t ix[5] = {3, 60, 7, 0, 31};
            return [g gatherWithUpdatesTensor:x indicesTensor:[g constantWithData:[NSData dataWithBytes:ix length:20] shape:@[@5] dataType:MPSDataTypeInt32] axis:0 batchDimensions:0 name:nil]; }],
        @[@"pad_slice", @[@1, @36, @64, @8], ^(MPSGraph *g, MPSGraphTensor *x) {
            return [g sliceTensor:[g padTensor:x withPaddingMode:MPSGraphPaddingModeReflect leftPadding:@[@0, @2, @3, @0] rightPadding:@[@0, @1, @4, @0] constantValue:0 name:nil] dimension:2 start:1 length:50 name:nil]; }],
        @[@"gelu_div_exp", @[@64, @32], ^(MPSGraph *g, MPSGraphTensor *x) { return [g divisionWithPrimaryTensor:[g erfWithTensor:x name:nil] secondaryTensor:[g exponentWithTensor:x name:nil] name:nil]; }],
        @[@"batch_matmul", @[@4, @50, @64], ^(MPSGraph *g, MPSGraphTensor *x) { return [g matrixMultiplicationWithPrimaryTensor:x secondaryTensor:[g transposeTensor:x dimension:1 withDimension:2 name:nil] name:nil]; }],
        @[@"transpose", @[@1, @36, @64, @8], ^(MPSGraph *g, MPSGraphTensor *x) { return [g transposeTensor:x dimension:1 withDimension:3 name:nil]; }],
        @[@"sigmoid_concat", @[@1, @36, @64, @8], ^(MPSGraph *g, MPSGraphTensor *x) { return [g concatTensors:@[[g sigmoidWithTensor:x name:nil], [g tanhWithTensor:x name:nil]] dimension:3 name:nil]; }],
    ];
    int bad = 0;
    for (NSArray *t in tests) {
        if (argc > 1 && strcmp(argv[1], [t[0] UTF8String])) continue;
        NSString *w = @"", *w2 = @""; NSDate *t0 = [NSDate date];
        printf("%-22s ", [t[0] UTF8String]); fflush(stdout);
        NSData *a = run(nv, t[2], t[1], &w); double ms = -t0.timeIntervalSinceNow * 1e3;
        NSData *b = run(ig, t[2], t[1], &w2);
        const float *p = a.bytes, *q = b.bytes; NSUInteger n = b.length / 4, wrong = 0, first = NSNotFound; float worst = 0, peak = 0;
        for (NSUInteger i = 0; i < n; i++) peak = fmaxf(peak, fabsf(q[i]));
        for (NSUInteger i = 0; i < n && a.length == b.length; i++) { float e = fabsf(p[i] - q[i]); if (!(e <= 1e-4f * fmaxf(peak, 1e-3f))) { if (first == NSNotFound) first = i; wrong++; } worst = fmaxf(worst, e); }
        BOOL ok = a.length == b.length && !wrong; bad += !ok;
        printf("%s %s wrong %lu/%lu worst %g peak %g (%.0f ms)", ok ? "PASS" : "FAIL", w.UTF8String, (unsigned long)wrong, (unsigned long)n, worst, peak, ms);
        if (wrong) printf(" first %lu: %g want %g", (unsigned long)first, p[first], q[first]);
        puts("");
    }
    printf("RESULT %s\n", bad ? "FAIL" : "PASS"); return bad != 0;
} }
