#!/bin/bash
# Testcontainers for Go scenarios: one per test in testcontainers-go/.
# The test binary is cross-built with `go test -c`; set CT_GO_BUILD to a
# command prefix (e.g. "acola acola-builder --") to build elsewhere.

TC_DIR="$CT_HERE/testcontainers-go"
TC_BIN="$TC_DIR/tc-darwin-$(go env GOARCH 2>/dev/null || uname -m).test"

tc_build() {
    local arch=${TC_BIN##*-darwin-}
    arch=${arch%.test}
    [[ -x "$TC_BIN" && "$TC_BIN" -nt "$TC_DIR/smoke_test.go" && "$TC_BIN" -nt "$TC_DIR/go.sum" ]] && return 0
    (cd "$TC_DIR" && ${CT_GO_BUILD:-} env GOOS=darwin GOARCH="$arch" CGO_ENABLED=0 go test -c -o "$(basename "$TC_BIN")" .)
}

tc_run() {
    tc_build || return 1
    (cd "$TC_DIR" && "$TC_BIN" -test.run "^$1\$" -test.v -test.timeout 10m)
}

scenario_generic_port() { tc_run TestGenericContainerPort; }
scenario_exec_logs_copy() { tc_run TestExecAndLogs; }
scenario_network_alias() { tc_run TestNetworkAlias; }
scenario_postgres_module() { tc_run TestPostgresModule; }
