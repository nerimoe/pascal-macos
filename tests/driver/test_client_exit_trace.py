"""Check actual opt-in client-exit logs and partial traces at blocked locks.

CPU/ASan/UBSan only; the production driver is not loaded.
Usage: python3 tests/driver/test_client_exit_trace.py REPO OUTPUT
"""
from pathlib import Path
import subprocess
import sys

root, out = map(Path, sys.argv[1:])
out.mkdir(parents=True, exist_ok=True)
subprocess.run([sys.executable, str(root / 'tests/driver/test_client_start_cleanup.py'),
                str(root), str(out / 'lifecycle')], check=True)
source = (root / 'kext/PascalGPU/PascalGPU.cpp').read_text()
assert 'gTraceClientExit = bootArg("-pgpu_clienttrace");' in source
start = source.index('static bool gTraceClientExit = false;')
end = source.index('\nstatic const uint32_t kRomChunk', start)
helper = source[start:end]
harness = (out / 'lifecycle/client.cpp').read_text()
harness = harness.replace('int main() {', 'int lifecycle_main() {')
logger = r'''
#include <chrono>
#include <condition_variable>
#include <future>
#include <string>
#include <vector>
std::mutex logMutex;
std::condition_variable logChanged;
std::vector<std::string> logs;
void capture(const void *client, const char *stage) {
    assert(client);
    std::lock_guard<std::mutex> guard(logMutex);
    logs.emplace_back(stage);
    logChanged.notify_all();
}
#define GLOG(fmt, client, stage) capture(client, stage)
'''
stub = 'void traceClientExit(const void *, const char *) {}'
assert harness.count(stub) == 1
harness = harness.replace(stub, logger + helper)
# The reused main originally relied on C++'s implicit return for main().
harness += r'''
int main() {
    using namespace std::chrono_literals;
    assert(!gTraceClientExit);
    lifecycle_main();
    assert(logs.empty());
    gTraceClientExit = true;
    lifecycle_main();
    assert(!logs.empty());
    const std::vector<std::string> expected = {
        "client-close-enter", "teardown-enter", "client-lock-wait", "gpu-lock-wait",
        "space-free-begin", "space-free-end", "memory-cleanup-begin", "memory-cleanup-end",
        "teardown-return", "terminate-begin", "terminate-end", "client-close-return",
        "free-enter", "super-free-begin"
    };
    for (bool gpuLock : {false, true}) {
        PascalGPU gpu; IOService provider; PascalGPUUserClient client;
        failLock = failMem = failSpaceFree = fatalSpace = false;
        superOK = true; newSpace = 3; providerGPU = &gpu;
        locks = arrays = baseFrees = spacesFreed = runtimeFailures = 0;
        assert(client.start(&provider));
        logs.clear();
        IOLock *held = gpuLock ? &gpu.mutex : client.fLock;
        held->lock();
        auto pending = std::async(std::launch::async, [&] { return client.clientClose(); });
        {
            std::unique_lock<std::mutex> guard(logMutex);
            const size_t count = gpuLock ? 4 : 3;
            assert(logChanged.wait_for(guard, 2s, [&] { return logs.size() >= count; }));
            assert(logs == std::vector<std::string>(expected.begin(), expected.begin() + count));
            assert(pending.wait_for(0ms) == std::future_status::timeout);
        }
        held->unlock();
        assert(pending.wait_for(2s) == std::future_status::ready);
        assert(pending.get() == kIOReturnSuccess);
        client.free();
        assert(logs == expected);
        assert(!arrays && !locks && baseFrees == 1 && spacesFreed == 1 && gpu.references == 1);
    }
    puts("PASS exit trace: default silent, 14 lifecycle paths with trace enabled, two blocked-lock prefixes and completed cleanup order");
}
'''
marker = 'backing table");\n}'
assert harness.count(marker) == 1
harness = harness.replace(marker, 'backing table");\n    return 0;\n}')
variants = {
    'actual': harness,
    'unconditional-log': harness.replace('    if (gTraceClientExit)\n', '    if (true)\n'),
    'missing-close-return': harness.replace('    traceClientExit(this, "client-close-return");\n', ''),
}
for name, cpp in variants.items():
    if name != 'actual':
        assert cpp != harness
    path = out / (name + '.cpp')
    binary = out / name
    path.write_text(cpp)
    subprocess.run(['xcrun', 'clang++', '-std=c++20', '-O1', '-g', '-Wall', '-Wextra', '-Werror', '-Wno-unused-function',
                    '-fsanitize=address,undefined', '-pthread', '-I' + str(root / 'include'),
                    '-I' + str(root / 'rust/pascal-gpu-ffi/include'), str(path), '-o', str(binary)], check=True)
    result = subprocess.run([str(binary)], capture_output=True, text=True, timeout=15)
    (out / (name + '.txt')).write_text(result.stdout + result.stderr)
    if name == 'actual':
        result.check_returncode()
        print(result.stdout, end='')
    else:
        assert result.returncode != 0 and 'Assertion failed' in result.stderr, (name, result)
        print('PASS compiling exit-trace negative control rejected:', name)
