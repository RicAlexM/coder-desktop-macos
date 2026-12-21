package main

import (
	"bufio"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/url"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"time"

	"github.com/coder/coder/v2/codersdk"
	"github.com/coder/coder/v2/codersdk/workspacesdk"
	"github.com/google/uuid"
	"golang.org/x/sys/unix"
)

const (
	operationList      = "list"
	operationSSH       = "ssh"
	operationDirectory = "directory"
	replyOK            = "OK\n"
	replyError         = "ERROR\n"
)

type configuration struct {
	URL     string   `json:"url"`
	Token   string   `json:"token"`
	Headers []header `json:"headers"`
}
type header struct {
	Name  string `json:"name"`
	Value string `json:"value"`
}
type request struct {
	Operation string          `json:"operation"`
	Host      string          `json:"host,omitempty"`
	Body      json.RawMessage `json:"body,omitempty"`
}
type agent struct {
	ID     uuid.UUID `json:"id"`
	Name   string    `json:"name"`
	Status string    `json:"status"`
	Hosts  []string  `json:"hosts"`
}
type workspace struct {
	ID     uuid.UUID `json:"id"`
	Name   string    `json:"name"`
	Status string    `json:"status"`
	Agents []agent   `json:"agents"`
}
type snapshot struct {
	UserID     uuid.UUID   `json:"userID"`
	Suffix     string      `json:"suffix"`
	Workspaces []workspace `json:"workspaces"`
}

func main() {
	if err := run(os.Args[1:], os.Stdin, os.Stdout); err != nil {
		// Avoid logging deployment headers and credentials in process diagnostics.
		fmt.Fprintln(os.Stderr, "Coder account connection failed")
		os.Exit(1)
	}
}

func run(args []string, input io.Reader, output io.Writer) error {
	if len(args) < 2 {
		return errors.New("missing operation or socket")
	}
	if args[0] == "serve" && len(args) == 2 {
		return serve(args[1], input, output)
	}
	var req request
	switch {
	case args[0] == operationList && len(args) == 2:
		req.Operation = operationList
	case args[0] == operationSSH && len(args) == 3:
		req = request{Operation: operationSSH, Host: args[2]}
	case args[0] == operationDirectory && len(args) == 3:
		body, err := io.ReadAll(io.LimitReader(input, 1024*1024))
		if err != nil || !json.Valid(body) {
			return errors.New("invalid folder request")
		}
		req = request{Operation: operationDirectory, Host: args[2], Body: body}
	default:
		return errors.New("invalid operation")
	}
	return proxy(args[1], req, input, output)
}

func accountClient(input *bufio.Reader) (*codersdk.Client, error) {
	line, err := input.ReadBytes('\n')
	if err != nil {
		return nil, err
	}
	var cfg configuration
	if err := json.Unmarshal(line, &cfg); err != nil {
		return nil, err
	}
	deployment, err := url.Parse(cfg.URL)
	if err != nil || deployment.Host == "" || deployment.User != nil || (deployment.Scheme != "https" && deployment.Scheme != "http") || cfg.Token == "" {
		return nil, errors.New("invalid account configuration")
	}
	client := codersdk.New(deployment)
	client.SetSessionToken(cfg.Token)
	if len(cfg.Headers) != 0 {
		headers := make(http.Header)
		for _, entry := range cfg.Headers {
			headers.Add(entry.Name, entry.Value)
		}
		client.HTTPClient.Transport = &codersdk.HeaderTransport{Provider: codersdk.StaticHeaderProvider{Header: headers}, Transport: http.DefaultTransport}
	}
	return client, nil
}

func serve(path string, credentials io.Reader, readiness io.Writer) error {
	// Credentials arrive on an anonymous pipe. Its closure ends the account session.
	input := bufio.NewReader(credentials)
	client, err := accountClient(input)
	if err != nil {
		return err
	}
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	if err := privateDirectory(filepath.Dir(path)); err != nil {
		return err
	}
	listener, err := net.ListenUnix("unix", &net.UnixAddr{Name: path, Net: "unix"})
	if err != nil {
		return err
	}
	defer listener.Close()
	if err := os.Chmod(path, 0600); err != nil {
		return err
	}
	go func() { _, _ = io.Copy(io.Discard, input); cancel(); _ = listener.Close() }()
	check, stop := context.WithTimeout(ctx, 30*time.Second)
	_, err = list(check, client)
	stop()
	if err != nil {
		return err
	}
	if _, err := fmt.Fprintln(readiness, "READY"); err != nil {
		return err
	}
	for {
		conn, err := listener.AcceptUnix()
		if err != nil {
			return ctx.Err()
		}
		go handle(ctx, client, conn, dialAgent)
	}
}

func privateDirectory(path string) error {
	info, err := os.Lstat(path)
	if err != nil || !info.IsDir() || info.Mode().Perm() != 0700 {
		return errors.New("socket directory is not private")
	}
	var st unix.Stat_t
	if err := unix.Lstat(path, &st); err != nil || st.Uid != uint32(os.Getuid()) {
		return errors.New("socket directory belongs to another account")
	}
	return nil
}

func peerIsOwner(conn *net.UnixConn) bool {
	raw, err := conn.SyscallConn()
	if err != nil {
		return false
	}
	owner := false
	if err := raw.Control(func(fd uintptr) {
		uid, err := peerUID(int(fd))
		owner = err == nil && uid == uint32(os.Getuid())
	}); err != nil {
		return false
	}
	return owner
}

func list(ctx context.Context, client *codersdk.Client) (snapshot, error) {
	user, err := client.User(ctx, codersdk.Me)
	if err != nil {
		return snapshot{}, err
	}
	info, err := workspacesdk.New(client).AgentConnectionInfoGeneric(ctx)
	if err != nil {
		return snapshot{}, err
	}
	suffix := strings.Trim(strings.ToLower(info.HostnameSuffix), ".")
	if suffix == "" {
		suffix = "coder"
	}
	result := snapshot{UserID: user.ID, Suffix: suffix, Workspaces: []workspace{}}
	for offset := 0; ; {
		page, err := client.Workspaces(ctx, codersdk.WorkspaceFilter{Owner: codersdk.Me, Offset: offset, Limit: 100})
		if err != nil {
			return snapshot{}, err
		}
		for _, ws := range page.Workspaces {
			result.Workspaces = append(result.Workspaces, catalogWorkspace(ws, suffix))
		}
		offset += len(page.Workspaces)
		if len(page.Workspaces) == 0 || offset >= page.Count {
			return result, nil
		}
	}
}

func catalogWorkspace(ws codersdk.Workspace, suffix string) workspace {
	entry := workspace{ID: ws.ID, Name: ws.Name, Status: string(ws.LatestBuild.Status), Agents: []agent{}}
	for _, resource := range ws.LatestBuild.Resources {
		for _, remote := range resource.Agents {
			entry.Agents = append(entry.Agents, agent{ID: remote.ID, Name: remote.Name, Status: string(remote.Status)})
		}
	}
	for i := range entry.Agents {
		remote := &entry.Agents[i]
		base := strings.ToLower(remote.Name + "." + ws.Name + ".")
		remote.Hosts = []string{base + "me." + suffix, base + strings.ToLower(ws.OwnerName) + "." + suffix}
		if len(entry.Agents) == 1 {
			remote.Hosts = append([]string{strings.ToLower(ws.Name) + "." + suffix}, remote.Hosts...)
		}
	}
	return entry
}

func resolve(s snapshot, host string) (uuid.UUID, error) {
	host = strings.ToLower(strings.TrimSuffix(host, "."))
	var match uuid.UUID
	for _, ws := range s.Workspaces {
		for _, remote := range ws.Agents {
			if !slices.Contains(remote.Hosts, host) {
				continue
			}
			if match != uuid.Nil && match != remote.ID {
				return uuid.Nil, errors.New("ambiguous workspace hostname")
			}
			match = remote.ID
		}
	}
	if match == uuid.Nil {
		return match, errors.New("workspace unavailable for this account")
	}
	return match, nil
}

type agentConnection interface {
	Close() error
	SSH(context.Context) (sshStream, error)
	Directory(context.Context, json.RawMessage) (io.ReadCloser, error)
}

type sshStream interface {
	io.ReadWriteCloser
	CloseWrite() error
}

type coderAgent struct{ workspacesdk.AgentConn }

func (a coderAgent) SSH(ctx context.Context) (sshStream, error) {
	return a.SSHOnPort(ctx, workspacesdk.AgentStandardSSHPort)
}

func (a coderAgent) Directory(ctx context.Context, body json.RawMessage) (io.ReadCloser, error) {
	httpReq, err := http.NewRequestWithContext(ctx, http.MethodPost, "http://agent:4/api/v0/list-directory", strings.NewReader(string(body)))
	if err != nil {
		return nil, err
	}
	httpReq.Header.Set("Content-Type", "application/json")
	response, err := a.AppHTTPClient().Do(httpReq)
	if err != nil {
		return nil, err
	}
	if response.StatusCode != http.StatusOK {
		_ = response.Body.Close()
		return nil, errors.New("folder request was rejected")
	}
	return response.Body, nil
}

func dialAgent(ctx context.Context, client *codersdk.Client, id uuid.UUID) (agentConnection, error) {
	conn, err := workspacesdk.New(client).DialAgent(ctx, id, nil)
	if err != nil {
		return nil, err
	}
	return coderAgent{conn}, nil
}

func handle(parent context.Context, client *codersdk.Client, local *net.UnixConn,
	dial func(context.Context, *codersdk.Client, uuid.UUID) (agentConnection, error)) {
	defer local.Close()
	if !peerIsOwner(local) {
		return
	}
	reader := bufio.NewReader(local)
	_ = local.SetReadDeadline(time.Now().Add(5 * time.Second))
	line, err := reader.ReadBytes('\n')
	if err != nil || len(line) > 1024*1024 {
		return
	}
	_ = local.SetReadDeadline(time.Time{})
	var req request
	if json.Unmarshal(line, &req) != nil {
		return
	}
	ctx, cancel := context.WithTimeout(parent, 45*time.Second)
	defer cancel()
	data, err := list(ctx, client)
	if err != nil {
		_, _ = local.Write([]byte(replyError))
		return
	}
	if req.Operation == operationList {
		_, _ = local.Write([]byte(replyOK))
		_ = json.NewEncoder(local).Encode(data)
		return
	}
	id, err := resolve(data, req.Host)
	if err != nil || (req.Operation != operationSSH && req.Operation != operationDirectory) {
		_, _ = local.Write([]byte(replyError))
		return
	}
	remote, err := dial(ctx, client, id)
	if err != nil {
		_, _ = local.Write([]byte(replyError))
		return
	}
	defer remote.Close()
	if req.Operation == operationDirectory {
		response, err := remote.Directory(ctx, req.Body)
		if err != nil {
			_, _ = local.Write([]byte(replyError))
			return
		}
		defer response.Close()
		_, _ = local.Write([]byte(replyOK))
		_, _ = io.Copy(local, response)
		return
	}
	ssh, err := remote.SSH(ctx)
	if err != nil {
		_, _ = local.Write([]byte(replyError))
		return
	}
	defer ssh.Close()
	_, _ = local.Write([]byte(replyOK))
	go func() { _, _ = io.Copy(ssh, reader); _ = ssh.CloseWrite() }()
	_, _ = io.Copy(local, ssh)
}

func proxy(path string, req request, input io.Reader, output io.Writer) error {
	if err := privateDirectory(filepath.Dir(path)); err != nil {
		return err
	}
	local, err := net.DialUnix("unix", nil, &net.UnixAddr{Name: path, Net: "unix"})
	if err != nil {
		return err
	}
	defer local.Close()
	if !peerIsOwner(local) {
		return errors.New("connection belongs to another account")
	}
	if err := json.NewEncoder(local).Encode(req); err != nil {
		return err
	}
	reader := bufio.NewReader(local)
	line, err := reader.ReadString('\n')
	if err != nil || line != replyOK {
		return errors.New("connection unavailable")
	}
	if req.Operation == operationSSH {
		go func() { _, _ = io.Copy(local, input); _ = local.CloseWrite() }()
	}
	_, err = io.Copy(output, reader)
	return err
}
