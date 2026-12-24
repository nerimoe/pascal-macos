// metal-source-to-header IN.metal OUT.h NAME: compiles Metal source without Xcode's Metal toolchain and writes the
// library as a C array. clang -fobjc-arc -framework Foundation -framework Metal metal-source-to-header.m
#import <Metal/Metal.h>
int main(int c, char **v) { @autoreleasepool {
    if (c < 4) return 2;
    NSError *e = nil; NSString *s = [NSString stringWithContentsOfFile:@(v[1]) encoding:NSUTF8StringEncoding error:&e];
    MTLCompileOptions *o = [MTLCompileOptions new]; o.languageVersion = MTLLanguageVersion2_4;
    id lib = s ? [MTLCreateSystemDefaultDevice() newLibraryWithSource:s options:o error:&e] : nil;
    NSData *d = [lib respondsToSelector:sel_registerName("libraryDataContents")] ? [lib valueForKey:@"libraryDataContents"] : nil;
    if (!d) { fprintf(stderr, "%s\n", e.description.UTF8String ?: "no library data"); return 1; }
    FILE *f = fopen(v[2], "w"); const unsigned char *p = d.bytes;
    fprintf(f, "/* Generated from %s by metal-source-to-header.m. */\nunsigned char %s[] = {", [@(v[1]) lastPathComponent].UTF8String, v[3]);
    for (NSUInteger i = 0; i < d.length; i++) fprintf(f, "%s0x%02x,", i % 16 ? " " : "\n  ", p[i]);
    fprintf(f, "\n};\nunsigned int %s_len = %lu;\n", v[3], (unsigned long)d.length);
    return fclose(f) != 0;
} }
