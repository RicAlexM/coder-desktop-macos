package main

import (
	"bufio"
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"net/url"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/coder/coder/v2/codersdk"
	"github.com/coder/coder/v2/codersdk/workspacesdk"
	"github.com/google/uuid"
)

func TestPrivateSocket(t *testing.T) {
	directory := t.TempDir()
	if err := os.Chmod(directory, 0700); err != nil {
		t.Fatal(err)
	}
	if err := privateDirectory(directory); err != nil {
		t.Fatal(err)
	}
	if err := os.Chmod(directory, 0755); err != nil {
		t.Fatal(err)
	}
	if err := privateDirectory(directory); err == nil {
		t.Fatal("shared directory accepted")
	}
	if err := os.Chmod(directory, 0700); err != nil {
		t.Fatal(err)
	}
	socket := filepath.Join(directory, "s")
	listener, err := net.ListenUnix("unix", &net.UnixAddr{Name: socket, Net: "unix"})
	if err != nil {
		t.Fatal(err)
	}
	defer listener.Close()
	client, err := net.DialUnix("unix", nil, &net.UnixAddr{Name: socket, Net: "unix"})
	if err != nil {
		t.Fatal(err)
	}
	defer client.Close()
	server, err := listener.AcceptUnix()
	if err != nil {
		t.Fatal(err)
	}
	defer server.Close()
	if !peerIsOwner(client) || !peerIsOwner(server) {
		t.Fatal("same-account peer rejected")
	}
}

func TestForeignMacOSUserRejected(t *testing.T) {
	if os.Getenv("CODER_TEST_FOREIGN_PEER") != "1" {
		t.Skip("requires a disposable macOS CI runner")
	}
	if output, err := exec.Command("sudo", "-n", "-u", "nobody", "/usr/bin/true").CombinedOutput(); err != nil {
		t.Fatalf("runner lacks noninteractive foreign-account access: %s", output)
	}
	// Deliberately expose an empty test socket so the kernel peer identity check
	// is exercised independently of the production directory permissions.
	directory, err := os.MkdirTemp("/tmp", "ct-peer-")
	if err != nil {
		t.Fatal(err)
	}
	defer os.RemoveAll(directory)
	if err := os.Chmod(directory, 0755); err != nil {
		t.Fatal(err)
	}
	path := filepath.Join(directory, "s")
	listener, err := net.ListenUnix("unix", &net.UnixAddr{Name: path, Net: "unix"})
	if err != nil {
		t.Fatal(err)
	}
	defer listener.Close()
	if err := os.Chmod(path, 0666); err != nil {
		t.Fatal(err)
	}
	_ = listener.SetDeadline(time.Now().Add(5 * time.Second))
	command := exec.Command("sudo", "-n", "-u", "nobody", "/usr/bin/nc", "-U", path)
	if err := command.Start(); err != nil {
		t.Fatal(err)
	}
	defer func() { _ = command.Process.Kill(); _ = command.Wait() }()
	conn, err := listener.AcceptUnix()
	if err != nil {
		t.Fatal(err)
	}
	defer conn.Close()
	if peerIsOwner(conn) {
		t.Fatal("another macOS user was accepted")
	}
}

type identity struct {
	user, workspace, agent uuid.UUID
	name                   string
}

func fixtureDeployment(t *testing.T) (*httptest.Server, map[string]identity) {
	t.Helper()
	identities := map[string]identity{
		"first":  {uuid.New(), uuid.New(), uuid.New(), "alice"},
		"second": {uuid.New(), uuid.New(), uuid.New(), "bob"},
	}
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		id, ok := identities[r.Header.Get(codersdk.SessionTokenHeader)]
		if !ok {
			w.WriteHeader(http.StatusUnauthorized)
			return
		}
		w.Header().Set("Content-Type", "application/json")
		switch r.URL.Path {
		case "/api/v2/users/me":
			_ = json.NewEncoder(w).Encode(map[string]any{"id": id.user, "username": id.name})
		case "/api/v2/workspaceagents/connection":
			_ = json.NewEncoder(w).Encode(map[string]any{"hostname_suffix": "coder"})
		case "/api/v2/workspaces":
			if r.URL.Query().Get("q") != "owner:\"me\"" {
				t.Errorf("wrong workspace filter: %s", r.URL.RawQuery)
			}
			_ = json.NewEncoder(w).Encode(map[string]any{"count": 1, "workspaces": []any{map[string]any{
				"id": id.workspace, "name": "project", "owner_name": id.name,
				"latest_build": map[string]any{"status": "running", "resources": []any{map[string]any{
					"agents": []any{map[string]any{"id": id.agent, "name": "dev", "status": "connected"}},
				}}},
			}}})
		default:
			w.WriteHeader(http.StatusNotFound)
		}
	}))
	t.Cleanup(server.Close)
	return server, identities
}

func TestIndependentAccountsAndAliases(t *testing.T) {
	server, identities := fixtureDeployment(t)
	endpoint, err := url.Parse(server.URL)
	if err != nil {
		t.Fatal(err)
	}
	for token, who := range identities {
		client := codersdk.New(endpoint)
		client.SetSessionToken(token)
		catalog, err := list(context.Background(), client)
		if err != nil {
			t.Fatal(err)
		}
		if catalog.UserID != who.user {
			t.Fatal("wrong login identity")
		}
		checkAccountAliases(t, catalog, who, identities)
	}
}

func checkAccountAliases(t *testing.T, catalog snapshot, who identity, identities map[string]identity) {
	t.Helper()
	for _, hostname := range []string{"project.coder", "DEV.PROJECT.ME.CODER.", "dev.project." + who.name + ".coder"} {
		agent, err := resolve(catalog, hostname)
		if err != nil || agent != who.agent {
			t.Fatalf("incorrect target for %q: %s %v", hostname, agent, err)
		}
	}
	for _, other := range identities {
		if other.name == who.name {
			continue
		}
		if _, err := resolve(catalog, "dev.project."+other.name+".coder"); err == nil {
			t.Fatal("cross-account alias accepted")
		}
	}
	if _, err := resolve(catalog, "arbitrary.example.com"); err == nil {
		t.Fatal("unknown destination accepted")
	}
}

func socketPath(t *testing.T) string {
	t.Helper()
	directory, err := os.MkdirTemp("", "ct-")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = os.RemoveAll(directory) })
	if err := os.Chmod(directory, 0700); err != nil {
		t.Fatal(err)
	}
	return filepath.Join(directory, "s")
}

func TestBrokerLifetimeAndAuthorization(t *testing.T) {
	server, identities := fixtureDeployment(t)
	path := socketPath(t)
	credentials, control := io.Pipe()
	ready, output := io.Pipe()
	done := make(chan error, 1)
	go func() { done <- run([]string{"serve", path}, credentials, output); _ = output.Close() }()
	t.Cleanup(func() { _ = control.Close(); _ = ready.Close() })
	if err := json.NewEncoder(control).Encode(configuration{URL: server.URL, Token: "first", Headers: []header{{Name: "X-Example", Value: "test"}}}); err != nil {
		t.Fatal(err)
	}
	line, err := bufio.NewReader(ready).ReadString('\n')
	if err != nil || line != "READY\n" {
		t.Fatalf("broker failed to start: %q %v", line, err)
	}
	var result bytes.Buffer
	if err := run([]string{"list", path}, strings.NewReader(""), &result); err != nil {
		t.Fatal(err)
	}
	var catalog snapshot
	if err := json.Unmarshal(result.Bytes(), &catalog); err != nil || catalog.UserID != identities["first"].user {
		t.Fatal("incorrect account catalog", err)
	}
	for _, args := range [][]string{{"ssh", path, "dev.project.bob.coder"}, {"directory", path, "unknown.coder"}, {"other", path}, {"directory", path, "project.coder"}} {
		body := "{}"
		if args[0] == "directory" && args[2] == "project.coder" {
			body = "invalid"
		}
		if err := run(args, strings.NewReader(body), io.Discard); err == nil {
			t.Fatalf("invalid route accepted: %v", args)
		}
	}
	_ = control.Close()
	select {
	case <-done:
	case <-time.After(5 * time.Second):
		t.Fatal("broker outlived its account session")
	}
	if err := run([]string{"list", path}, strings.NewReader(""), io.Discard); err == nil {
		t.Fatal("connection survived logout")
	}
}

type fakeAgent struct {
	stream    *net.UnixConn
	directory string
	fail      bool
}

func (a fakeAgent) Close() error { return nil }
func (a fakeAgent) SSH(context.Context) (sshStream, error) {
	if a.fail {
		return nil, errors.New("unavailable")
	}
	return a.stream, nil
}
func (a fakeAgent) Directory(context.Context, json.RawMessage) (io.ReadCloser, error) {
	if a.fail {
		return nil, errors.New("unavailable")
	}
	return io.NopCloser(strings.NewReader(a.directory)), nil
}

func TestWorkspaceTrafficRelayedThroughPrivateSocket(t *testing.T) {
	server, identities := fixtureDeployment(t)
	endpoint, _ := url.Parse(server.URL)
	client := codersdk.New(endpoint)
	client.SetSessionToken("first")
	for _, operation := range []string{"directory", "ssh", "rejected", "dial-error"} {
		t.Run(operation, func(t *testing.T) {
			checkWorkspaceTraffic(t, client, identities["first"].agent, operation)
		})
	}
}

func sshFixture(t *testing.T) *net.UnixConn {
	t.Helper()
	path := socketPath(t)
	listener, err := net.ListenUnix("unix", &net.UnixAddr{Name: path, Net: "unix"})
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = listener.Close() })
	stream, err := net.DialUnix("unix", nil, &net.UnixAddr{Name: path, Net: "unix"})
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = stream.Close() })
	remote, err := listener.AcceptUnix()
	if err != nil {
		t.Fatal(err)
	}
	go func() { defer remote.Close(); data, _ := io.ReadAll(remote); _, _ = remote.Write(data) }()
	return stream
}

func checkWorkspaceTraffic(t *testing.T, client *codersdk.Client, expectedAgent uuid.UUID, operation string) {
	t.Helper()
	path := socketPath(t)
	listener, err := net.ListenUnix("unix", &net.UnixAddr{Name: path, Net: "unix"})
	if err != nil {
		t.Fatal(err)
	}
	defer listener.Close()
	var stream *net.UnixConn
	kind, input, expected := "directory", "{}", `{"contents":[]}`
	if operation == "ssh" {
		stream = sshFixture(t)
		kind, input, expected = "ssh", "ssh-wire-data", "ssh-wire-data"
	}
	done := serveFixtureTraffic(t, listener, client, expectedAgent, operation, stream)
	var response bytes.Buffer
	err = run([]string{kind, path, "project.coder"}, strings.NewReader(input), &response)
	if operation == "rejected" || operation == "dial-error" {
		if err == nil {
			t.Fatal("rejected connection succeeded")
		}
	} else {
		if err != nil {
			t.Fatal(err)
		}
		if response.String() != expected {
			t.Fatalf("%s relay changed bytes: got %q", kind, response.String())
		}
	}
	<-done
}

func serveFixtureTraffic(t *testing.T, listener *net.UnixListener, client *codersdk.Client, expectedAgent uuid.UUID, operation string, stream *net.UnixConn) <-chan struct{} {
	t.Helper()
	done := make(chan struct{})
	go func() {
		defer close(done)
		conn, err := listener.AcceptUnix()
		if err != nil {
			return
		}
		handle(context.Background(), client, conn, func(_ context.Context, _ *codersdk.Client, id uuid.UUID) (agentConnection, error) {
			if id != expectedAgent {
				t.Errorf("dialed another account's workspace")
			}
			if operation == "dial-error" {
				return nil, errors.New("unavailable")
			}
			return fakeAgent{stream: stream, directory: `{"contents":[]}`, fail: operation == "rejected"}, nil
		})
	}()
	return done
}

type agentHTTP struct {
	workspacesdk.AgentConn
	client *http.Client
}

func (a agentHTTP) AppHTTPClient() *http.Client { return a.client }

type roundTrip func(*http.Request) (*http.Response, error)

func (f roundTrip) RoundTrip(req *http.Request) (*http.Response, error) { return f(req) }

func TestAgentDirectoryUsesOnlyAuthenticatedAgentHTTP(t *testing.T) {
	for _, status := range []int{http.StatusOK, http.StatusForbidden} {
		client := &http.Client{Transport: roundTrip(func(r *http.Request) (*http.Response, error) {
			if r.URL.Host != "agent:4" || r.URL.Path != "/api/v0/list-directory" || r.Method != http.MethodPost {
				t.Errorf("wrong agent endpoint: %v", r.URL)
			}
			return &http.Response{StatusCode: status, Body: io.NopCloser(strings.NewReader("{}"))}, nil
		})}
		connected := coderAgent{agentHTTP{client: client}}
		body, err := connected.Directory(context.Background(), json.RawMessage("{}"))
		if status == http.StatusOK {
			if err != nil {
				t.Fatal(err)
			}
			_ = body.Close()
		} else if err == nil {
			t.Fatal("denied agent request accepted")
		}
	}
}
