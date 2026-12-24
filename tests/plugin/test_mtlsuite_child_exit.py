"""Run the actual Objective-C child supervisor against fake test children."""
from pathlib import Path
import os
import signal
import subprocess
import sys

repo = Path(__file__).resolve().parents[2]
out = Path(sys.argv[1]).resolve()
out.mkdir(parents=True, exist_ok=False)
source_path = Path(sys.argv[2]) if len(sys.argv) > 2 else repo / 'tests/metal/mtlsuite.m'
source = source_path.read_text()
function = source.split('static int runChildren(', 1)[1].split('\nint main(', 1)[0]
preamble = r'''
#import <Foundation/Foundation.h>
#include <errno.h>
#include <fcntl.h>
#include <math.h>
#include <poll.h>
#include <signal.h>
#include <spawn.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>
extern char **environ;
enum { R_PASS, R_FAIL, R_TIMEOUT, R_SKIP };
static const char *const kVerdict[] = { "PASS", "FAIL", "TIMEOUT", "SKIP" };
static double gTimeout=10;
static double now(void) { struct timespec t; clock_gettime(CLOCK_MONOTONIC,&t); return t.tv_sec+t.tv_nsec*1e-9; }
'''
main = r'''
int main(int argc, const char **argv) {
    @autoreleasepool {
        setvbuf(stdout,NULL,_IOLBF,0);
        if (argc>2) {
            const char *name=argv[argc-1];
            if (!strcmp(name,"missing")) return 0;
            printf("TEST %s %s fixture\n",name,!strcmp(name,"skip_bad")?"SKIP":!strcmp(name,"failure")?"FAIL":"PASS");
            if (!strcmp(name,"signal")) raise(SIGTERM);
            if (!strcmp(name,"eof_hang")) { close(1); close(2); sleep(30); return 0; }
            if (!strcmp(name,"eof_delay")) { close(1); close(2); usleep(100000); return 0; }
            if (!strcmp(name,"hang")) { sleep(30); return 0; }
            return !strcmp(name,"bad")||!strcmp(name,"skip_bad")?7:!strcmp(name,"failure")?1:0;
        }
        return runChildren(@[@(argv[1])]);
    }
}
'''
unit = out / 'supervisor.m'
unit.write_text(preamble + 'static int runChildren(' + function + main)
compile_command = ['clang', '-fobjc-arc', '-O2', '-Werror', '-Wno-incompatible-pointer-types', str(unit), '-framework', 'Foundation', '-o', str(out / 'supervisor')]
with (out / 'build.txt').open('w') as log:
    subprocess.run(compile_command, stdout=log, stderr=subprocess.STDOUT, check=True)
checks = [('good',0,'PASS'),('bad',1,'FAIL'),('skip_bad',1,'FAIL'),('signal',1,'FAIL'),('missing',1,'FAIL'),('failure',1,'FAIL'),('hang',1,'TIMEOUT'),('eof_hang',1,'TIMEOUT'),('eof_delay',0,'PASS')]
for name, status, verdict in checks:
    p = subprocess.Popen([str(out / 'supervisor'),name],env=dict(os.environ,MTLSUITE_CHILD_TIMEOUT='1'),stdout=subprocess.PIPE,stderr=subprocess.PIPE,text=True,start_new_session=True)
    try:
        stdout, stderr = p.communicate(timeout=5)
    finally:
        try: os.killpg(p.pid, signal.SIGKILL)
        except ProcessLookupError: pass
    (out / (name + '.txt')).write_text(stdout+stderr)
    assert p.returncode == status,(name,stdout,stderr)
    assert f'TEST {name} {verdict} ' in stdout,(name,stdout)
    assert f'INFO CHILD {name} ' in stdout,(name,stdout)
    if verdict == 'TIMEOUT':
        assert 'child exceeded 1 s; SIGKILL requested' in stdout,(name,stdout)
        assert 'status=9 wait_error=0' in stdout,(name,stdout)
        assert 'GPU hang?' not in stdout and 'child killed' not in stdout
print('PASS nine actual supervisor cases: success, PASS/nonzero, SKIP/nonzero, PASS/signal, missing verdict, FAIL/nonzero, PASS/timeout, closed-pipe timeout, closed-pipe delayed exit')
