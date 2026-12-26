#!/bin/zsh
# Run from toolchain on macOS with a matching CLI, Go, Kotlin, JDK and JaCoCo.
# Supply JACOCO_AGENT, JACOCO_CLI and JAVA_HOME. A fresh directory keeps old
# profiles out of the aggregate. The Go E2E driver expects _build/bin/tky.
set -eu
: ${JAVA_HOME:?} ${JACOCO_AGENT:?} ${JACOCO_CLI:?}
D=$(mktemp -d "$PWD/_build/foreign-coverage.XXXXXX")
echo "Coverage output: $D"
R=crates/tky-runtime/csrc
S=tests/foreign_swift_kotlin_rt_check/swift_e2e
K=tests/foreign_swift_kotlin_rt_check/kotlin_e2e
J=$JAVA_HOME/include
flags=(-O0 -g -I$R -Ibridges/swift/include -Ibridges/kotlin/csrc -Ibridges/go/include -I$J -I$J/darwin -I$S)
cov=(-fprofile-instr-generate -fcoverage-mapping)
export LLVM_PROFILE_FILE="$D/%m-%p.profraw"
agent="-javaagent:$JACOCO_AGENT=destfile=$D/jacoco.exec,includes=dev.tsukuyomi.bridge.*"
clang -c $R/tky_rt.c -o $D/rt.o
clang -c $R/tky_ctx_switch.S -o $D/ctx.o
ar rcs $D/libtky_rt.a $D/{rt,ctx}.o
for l in swift kotlin go; do clang $flags $cov -c bridges/$l/csrc/*.c -o $D/$l.o; done
clang $flags $cov bridges/swift/tests/replay.c $D/{swift,kotlin,go}.o $D/libtky_rt.a -o $D/replay
TKY_REPLAY_BIN=$D/replay tky test --no-sync --e2e tests/bridge_replay
clang $flags $cov -dynamiclib $K/*.c bridges/kotlin/tests/dispatch.c $D/kotlin.o $D/libtky_rt.a -o $D/libtky_kotlin_e2e.dylib
kotlinc bridges/kotlin/src/*.kt $K/*.kt -include-runtime -d $D/kt.jar
java "$agent" -Djava.library.path=$D -jar $D/kt.jar
clang $flags -c $S/*.c -o $D/h.o
swiftc -swift-version 6 -profile-generate -profile-coverage-mapping -import-objc-header $S/tky_swift_e2e_harness.h -I$R -Ibridges/swift/include -I$S bridges/swift/src/*.swift $S/SwiftE2E.swift $D/{swift,h}.o $D/libtky_rt.a -framework AppKit -o $D/sw
$D/sw $PWD/bridges/ownership/plan.json
swiftc -swift-version 6 -profile-generate -profile-coverage-mapping -import-objc-header bridges/swift/include/tky_swift_bridge.h -I$R -Ibridges/swift/include bridges/swift/src/*.swift bridges/swift/tests/HostReplay.swift $D/swift.o $D/libtky_rt.a -framework AppKit -o $D/host-sw
TKY_HOST_REPLAY_BIN=$D/host-sw tky test --no-sync --e2e tests/bridge_replay
kotlinc -Xfriend-paths=$D/kt.jar -cp $D/kt.jar bridges/kotlin/tests/HostReplay.kt -d $D/host.jar
TKY_HOST_REPLAY_BIN=java TKY_HOST_REPLAY_ARGS="$agent\n-cp\n$D/host.jar:$D/kt.jar\nHostReplayKt\n$D/libtky_kotlin_e2e.dylib" tky test --no-sync --e2e tests/bridge_replay
(cd $D; unzip -qo kt.jar 'dev/tsukuyomi/bridge/*'; java -jar "$JACOCO_CLI" report jacoco.exec --classfiles dev --csv jacoco.csv --xml jacoco.xml)
for l in swift kotlin go; do
    clang $flags $cov bridges/$l/tests/bounds.c $D/$l.o $D/libtky_rt.a -o $D/$l-test
    $D/$l-test
done
clang $flags $cov bridges/kotlin/tests/jni_failures.c $D/libtky_rt.a -o $D/jni-fail
$D/jni-fail
clang $flags $cov bridges/kotlin/tests/bridge.c $D/libtky_rt.a -L$J/../lib/server -Wl,-rpath,$J/../lib/server -ljvm -o $D/jvm
$D/jvm
javac -cp $D/kt.jar -d $D bridges/kotlin/tests/CallbackProbe.java
clang $flags $cov bridges/kotlin/tests/callbacks.c $D/kotlin.o $D/libtky_rt.a -L$J/../lib/server -Wl,-rpath,$J/../lib/server -ljvm -o $D/callbacks
$D/callbacks -Djava.class.path=$D:$D/kt.jar
clang $flags $cov bridges/swift/tests/deferred.c $D/swift.o $D/libtky_rt.a -o $D/defer
$D/defer
clang $flags $cov bridges/swift/tests/completion_failures.c $D/libtky_rt.a -o $D/swift-fail
$D/swift-fail
clang $flags $cov bridges/go/tests/failures.c -o $D/go-fail
$D/go-fail
clang $flags -fsanitize=thread bridges/swift/tests/deferred.c bridges/swift/csrc/*.c $R/{tky_rt.c,tky_ctx_switch.S} -o $D/ts
$D/ts
(cd bridges/go/tkygo; go test -count=1 -race -coverprofile=$D/go.cover ./...)
cp $D/go.o $D/tky_go_bridge.o
printf '%s\n' '#!/bin/sh' 'exec /usr/bin/clang -fprofile-instr-generate "$@"' > $D/cc
chmod +x $D/cc
mkdir -m 700 $D/cache
TKYX_CACHE_DIR=$D/cache TKY_NATIVE_LIB_DIR=$D TKY_GO_BIN=$(which go) CC=$D/cc CGO_LDFLAGS=-fprofile-instr-generate tky test --no-sync --e2e tests/foreign_go_demo
xcrun llvm-profdata merge -sparse $D/*.profraw -o $D/all.profdata
xcrun llvm-cov report $D/replay -object $D/jvm -object $D/jni-fail -object $D/go-fail -object $D/swift-fail -object $D/sw -object $D/host-sw -object $D/libtky_kotlin_e2e.dylib -instr-profile=$D/all.profdata
