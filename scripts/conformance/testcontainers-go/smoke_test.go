// Testcontainers for Go against the socket in DOCKER_HOST.
package conformance

import (
	"context"
	"database/sql"
	"io"
	"net/http"
	"strings"
	"testing"
	"time"

	_ "github.com/lib/pq"
	"github.com/testcontainers/testcontainers-go"
	"github.com/testcontainers/testcontainers-go/modules/postgres"
	"github.com/testcontainers/testcontainers-go/network"
	"github.com/testcontainers/testcontainers-go/wait"
)

const (
	alpine  = "alpine:3.20"
	busybox = "busybox:1.37" // alpine's busybox has no httpd
)

func httpd(body string) testcontainers.ContainerRequest {
	return testcontainers.ContainerRequest{
		Image:        busybox,
		Cmd:          []string{"sh", "-c", "mkdir -p /w && echo " + body + " > /w/index.html && httpd -f -p 8080 -h /w"},
		ExposedPorts: []string{"8080/tcp"},
		WaitingFor:   wait.ForHTTP("/").WithPort("8080/tcp").WithStartupTimeout(2 * time.Minute),
	}
}

func TestGenericContainerPort(t *testing.T) {
	ctx := context.Background()
	c, err := testcontainers.GenericContainer(ctx, testcontainers.GenericContainerRequest{
		ContainerRequest: httpd("tc-ok"), Started: true,
	})
	testcontainers.CleanupContainer(t, c)
	if err != nil {
		t.Fatal(err)
	}
	ep, err := c.PortEndpoint(ctx, "8080/tcp", "http")
	if err != nil {
		t.Fatal(err)
	}
	resp, err := http.Get(ep)
	if err != nil {
		t.Fatal(err)
	}
	defer resp.Body.Close()
	b, _ := io.ReadAll(resp.Body)
	if got := strings.TrimSpace(string(b)); got != "tc-ok" {
		t.Fatalf("body %q", got)
	}
}

func TestExecAndLogs(t *testing.T) {
	ctx := context.Background()
	c, err := testcontainers.GenericContainer(ctx, testcontainers.GenericContainerRequest{
		ContainerRequest: testcontainers.ContainerRequest{
			Image:      alpine,
			Cmd:        []string{"sh", "-c", "echo booted; sleep 300"},
			WaitingFor: wait.ForLog("booted").WithStartupTimeout(2 * time.Minute),
		},
		Started: true,
	})
	testcontainers.CleanupContainer(t, c)
	if err != nil {
		t.Fatal(err)
	}
	code, out, err := c.Exec(ctx, []string{"sh", "-c", "echo hi; exit 3"})
	if err != nil {
		t.Fatal(err)
	}
	b, _ := io.ReadAll(out)
	if code != 3 || !strings.Contains(string(b), "hi") {
		t.Fatalf("exec code %d output %q", code, b)
	}
	if err := c.CopyToContainer(ctx, []byte("copied"), "/tmp/f", 0o644); err != nil {
		t.Fatal(err)
	}
	r, err := c.CopyFileFromContainer(ctx, "/tmp/f")
	if err != nil {
		t.Fatal(err)
	}
	b, _ = io.ReadAll(r)
	if string(b) != "copied" {
		t.Fatalf("copied back %q", b)
	}
}

func TestNetworkAlias(t *testing.T) {
	ctx := context.Background()
	nw, err := network.New(ctx)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = nw.Remove(ctx) })
	req := httpd("aliased")
	req.Networks = []string{nw.Name}
	req.NetworkAliases = map[string][]string{nw.Name: {"web"}}
	srv, err := testcontainers.GenericContainer(ctx, testcontainers.GenericContainerRequest{ContainerRequest: req, Started: true})
	testcontainers.CleanupContainer(t, srv)
	if err != nil {
		t.Fatal(err)
	}
	cli, err := testcontainers.GenericContainer(ctx, testcontainers.GenericContainerRequest{
		ContainerRequest: testcontainers.ContainerRequest{
			Image:      alpine,
			Cmd:        []string{"sh", "-c", "for i in $(seq 30); do wget -qO- http://web:8080/ && exit 0; sleep 1; done; exit 1"},
			Networks:   []string{nw.Name},
			WaitingFor: wait.ForExit().WithExitTimeout(2 * time.Minute),
		},
		Started: true,
	})
	testcontainers.CleanupContainer(t, cli)
	if err != nil {
		t.Fatal(err)
	}
	st, err := cli.State(ctx)
	if err != nil {
		t.Fatal(err)
	}
	if st.ExitCode != 0 {
		t.Fatalf("client exit %d", st.ExitCode)
	}
}

func TestPostgresModule(t *testing.T) {
	ctx := context.Background()
	pg, err := postgres.Run(ctx, "postgres:17-alpine",
		postgres.WithPassword("sct"),
		postgres.BasicWaitStrategies(),
	)
	testcontainers.CleanupContainer(t, pg)
	if err != nil {
		t.Fatal(err)
	}
	dsn, err := pg.ConnectionString(ctx, "sslmode=disable")
	if err != nil {
		t.Fatal(err)
	}
	db, err := sql.Open("postgres", dsn)
	if err != nil {
		t.Fatal(err)
	}
	defer db.Close()
	var n int
	if err := db.QueryRow("select 40+2").Scan(&n); err != nil || n != 42 {
		t.Fatalf("query: %v %d", err, n)
	}
}
