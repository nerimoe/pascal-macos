// many N: N processes hold a queue of the NVIDIA device each and use it once; how many get it?
#import <Metal/Metal.h>
#include <stdio.h>
#include <sys/wait.h>
#include <spawn.h>
extern char **environ;
int main(int c, char **v) { @autoreleasepool {
    if (c == 3) {   // child
        id<MTLDevice> n = nil; for (id<MTLDevice> d in MTLCopyAllDevices()) if ([d.name containsString:@"NVIDIA"]) n = d;
        id<MTLCommandBuffer> b = nil; id<MTLBuffer> x = nil;
        if (n) { id<MTLCommandQueue> q = [n newCommandQueue]; x = [n newBufferWithLength:65536 options:MTLResourceStorageModeShared]; b = [q commandBuffer];
            if (b && x) { id<MTLBlitCommandEncoder> e = [b blitCommandEncoder]; [e fillBuffer:x range:NSMakeRange(0, 65536) value:0x5a]; [e endEncoding]; [b commit]; [b waitUntilCompleted]; } }
        const uint8_t *p = x.contents; const int ok = b && p && p[0] == 0x5a && p[65535] == 0x5a && b.status == MTLCommandBufferStatusCompleted;
        char r = ok ? 'y' : n ? 'e' : 'n'; write(3, &r, 1); char w; read(4, &w, 1); _exit(0); }
    int n = atoi(v[1]), a[2], h[2]; pipe(a); pipe(h); pid_t *p = calloc(n, sizeof *p); int y = 0, e = 0, m = 0;
    for (int i = 0; i < n; i++) { posix_spawn_file_actions_t f; posix_spawn_file_actions_init(&f);
        posix_spawn_file_actions_adddup2(&f, a[1], 13); posix_spawn_file_actions_adddup2(&f, h[0], 14); posix_spawn_file_actions_addclose(&f, h[1]);
        posix_spawn_file_actions_adddup2(&f, 13, 3); posix_spawn_file_actions_adddup2(&f, 14, 4);
        char *av[] = { v[0], "1", "child", NULL }; posix_spawn(&p[i], v[0], &f, NULL, av, environ);
        char r = 0; read(a[0], &r, 1); y += r == 'y'; e += r == 'e'; m += r == 'n'; }
    printf("%d processes at once: %d work, %d with errors, %d without the device\n", n, y, e, m);
    close(h[1]); close(h[0]); for (int i = 0; i < n; i++) { kill(p[i], SIGTERM); waitpid(p[i], NULL, 0); }
    return e || m; } }
