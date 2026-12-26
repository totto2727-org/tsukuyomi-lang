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
export ZIG_GLOBAL_CACHE_DIR="$D/zig-global-cache"
export ZIG_LOCAL_CACHE_DIR="$D/zig-local-cache"
mkdir -p "$ZIG_GLOBAL_CACHE_DIR" "$ZIG_LOCAL_CACHE_DIR"
agent="-javaagent:$JACOCO_AGENT=destfile=$D/jacoco.exec,includes=dev.tsukuyomi.bridge.*"
zig build-lib -j1 -O Debug -fPIC -lc -target aarch64-macos.14.0 --name tky_rt -femit-bin=$D/libtky_rt.a crates/tky-runtime/zig/root.zig
for l in swift kotlin go; do zig build-obj -j1 -O Debug -fPIC -lc -target aarch64-macos.14.0 bridges/$l/csrc/*.zig -femit-bin=$D/$l.o; done
zig build-exe -j1 -lc -target aarch64-macos.14.0 bridges/swift/tests/replay.zig $D/{swift,kotlin,go}.o $D/libtky_rt.a -femit-bin=$D/replay
TKY_REPLAY_BIN=$D/replay tky test --no-sync --e2e tests/bridge_replay
zig build-obj -j1 -O Debug -fPIC -lc -target aarch64-macos.14.0 $K/tky_kotlin_e2e_ops.zig -femit-bin=$D/kotlin_ops.o
zig build-obj -j1 -O Debug -fPIC -lc -target aarch64-macos.14.0 bridges/kotlin/tests/dispatch.zig -femit-bin=$D/dispatch.o
clang $flags $cov -dynamiclib $D/kotlin_ops.o $D/dispatch.o $D/kotlin.o $D/libtky_rt.a -o $D/libtky_kotlin_e2e.dylib
kotlinc bridges/kotlin/src/*.kt $K/*.kt -include-runtime -d $D/kt.jar
java "$agent" -Djava.library.path=$D -jar $D/kt.jar
zig build-obj -j1 -O Debug -fPIC -lc -target aarch64-macos.14.0 $S/tky_swift_e2e_harness.zig -femit-bin=$D/h.o
swiftc -swift-version 6 -profile-generate -profile-coverage-mapping -import-objc-header $S/tky_swift_e2e_harness.h -I$R -Ibridges/swift/include -I$S bridges/swift/src/*.swift $S/SwiftE2E.swift $D/{swift,h}.o $D/libtky_rt.a -framework AppKit -o $D/sw
$D/sw $PWD/bridges/ownership/plan.json
swiftc -swift-version 6 -profile-generate -profile-coverage-mapping -import-objc-header bridges/swift/include/tky_swift_bridge.h -I$R -Ibridges/swift/include bridges/swift/src/*.swift bridges/swift/tests/HostReplay.swift $D/swift.o $D/libtky_rt.a -framework AppKit -o $D/host-sw
TKY_HOST_REPLAY_BIN=$D/host-sw tky test --no-sync --e2e tests/bridge_replay
kotlinc -Xfriend-paths=$D/kt.jar -cp $D/kt.jar bridges/kotlin/tests/HostReplay.kt -d $D/host.jar
TKY_HOST_REPLAY_BIN=java TKY_HOST_REPLAY_ARGS="$agent\n-cp\n$D/host.jar:$D/kt.jar\nHostReplayKt\n$D/libtky_kotlin_e2e.dylib" tky test --no-sync --e2e tests/bridge_replay
(cd $D; unzip -qo kt.jar 'dev/tsukuyomi/bridge/*'; java -jar "$JACOCO_CLI" report jacoco.exec --classfiles dev --csv jacoco.csv --xml jacoco.xml)
for l in swift kotlin go; do
    zig test -j1 -lc bridges/$l/tests/bounds.zig $D/$l.o $D/libtky_rt.a
done
zig test -j1 -lc --dep bridge -Mroot=bridges/kotlin/tests/jni_failures.zig -Mbridge=bridges/kotlin/csrc/tky_jni_bridge.zig $D/libtky_rt.a
zig test -j1 -lc --dep bridge -Mroot=bridges/kotlin/tests/bridge.zig -Mbridge=bridges/kotlin/csrc/tky_jni_bridge.zig $D/libtky_rt.a -L$J/../lib/server -rpath $J/../lib/server -ljvm
javac -cp $D/kt.jar -d $D bridges/kotlin/tests/CallbackProbe.java
zig build-exe -j1 -lc -target aarch64-macos.14.0 --dep bridge -Mroot=bridges/kotlin/tests/callbacks.zig -Mbridge=bridges/kotlin/csrc/tky_jni_bridge.zig $D/libtky_rt.a -L$J/../lib/server -rpath $J/../lib/server -ljvm -femit-bin=$D/callbacks
$D/callbacks -Djava.class.path=$D:$D/kt.jar
zig test -j1 -lc bridges/swift/tests/deferred.zig $D/swift.o $D/libtky_rt.a
zig test -j1 -lc --dep bridge -Mroot=bridges/swift/tests/completion_failures.zig -Mbridge=bridges/swift/csrc/tky_swift_bridge.zig $D/libtky_rt.a
zig test -j1 -lc --dep bridge -Mroot=bridges/go/tests/failures.zig -Mbridge=bridges/go/csrc/tky_go_bridge.zig
zig test -j1 -lc bridges/swift/tests/awaiter.zig $D/swift.o $D/libtky_rt.a
zig test -j1 -lc -fsanitize-thread crates/tky-runtime/zig/tests_tsan.zig
(cd bridges/go/tkygo; go test -count=1 -race -coverprofile=$D/go.cover ./...)
cp $D/go.o $D/tky_go_bridge.o
printf '%s\n' '#!/bin/sh' 'exec /usr/bin/clang -fprofile-instr-generate "$@"' > $D/cc
chmod +x $D/cc
mkdir -m 700 $D/cache
TKYX_CACHE_DIR=$D/cache TKY_NATIVE_LIB_DIR=$D TKY_GO_BIN=$(which go) CC=$D/cc CGO_LDFLAGS=-fprofile-instr-generate tky test --no-sync --e2e tests/foreign_go_demo
xcrun llvm-profdata merge -sparse $D/*.profraw -o $D/all.profdata
xcrun llvm-cov report $D/replay -object $D/jvm -object $D/jni-fail -object $D/go-fail -object $D/swift-fail -object $D/sw -object $D/host-sw -object $D/libtky_kotlin_e2e.dylib -instr-profile=$D/all.profdata
