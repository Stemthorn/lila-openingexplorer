package main

import (
	"bufio"
	"context"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"io"
	"log"
	"net"
	"net/http"
	"os/exec"
	"strings"
	"sync"
	"sync/atomic"
	"syscall"
	"time"

	"github.com/coder/websocket"
)

const maxClientFrameBytes = 4096

// One Stockfish process takes about 250 MiB of the service's 512 MiB, so a
// second one beside the opening explorer gets the container killed.
const maxSessions = 1

var (
	sessionSlots = make(chan struct{}, maxSessions)

	stockfishPath      string
	explorerMonitorURL string

	activeSessions atomic.Int64
	waitingClients atomic.Int64
	totalSessions  atomic.Int64
	killCount      atomic.Int64

	healthMu      sync.RWMutex
	healthVersion string
	healthOk      bool
)

// Engine searches share this container with the opening explorer. A lower
// priority keeps /masters and /monitor schedulable while a search is running.
func deprioritizeEngine(cmd *exec.Cmd) {
	if cmd.Process == nil {
		return
	}
	if err := syscall.Setpriority(syscall.PRIO_PROCESS, cmd.Process.Pid, 10); err != nil {
		log.Printf("engine nice failed: %v", err)
	}
}

func main() {
	port := flag.String("port", "8082", "port to listen on")
	flag.StringVar(&stockfishPath, "binary", "/usr/local/bin/stockfish", "path to stockfish binary")
	flag.StringVar(
		&explorerMonitorURL,
		"explorer-monitor-url",
		"http://127.0.0.1:9002/monitor",
		"when set, GET /stockfish/ready also requires this URL to return 2xx",
	)
	flag.Parse()

	probeStockfishVersion()

	mux := http.NewServeMux()
	mux.HandleFunc("/stockfish/health", handleHealth)
	mux.HandleFunc("/stockfish/ready", handleReady)
	mux.HandleFunc("/stockfish/metrics", handleMetrics)
	mux.HandleFunc("/stockfish/uci", handleUCIWebSocket)

	addr := ":" + *port
	log.Printf("stockfish-http-wrapper listening on %s (binary=%s)", addr, stockfishPath)
	log.Fatal(http.ListenAndServe(addr, mux))
}

func probeStockfishVersion() {
	ctx, cancel := context.WithTimeout(context.Background(), 8*time.Second)
	defer cancel()

	cmd := exec.CommandContext(ctx, stockfishPath)
	stdin, err := cmd.StdinPipe()
	if err != nil {
		setHealth(false, fmt.Sprintf("stdin: %v", err))
		return
	}
	stdout, err := cmd.StdoutPipe()
	if err != nil {
		setHealth(false, fmt.Sprintf("stdout: %v", err))
		return
	}
	if err := cmd.Start(); err != nil {
		setHealth(false, fmt.Sprintf("start: %v", err))
		return
	}

	_, _ = fmt.Fprintln(stdin, "uci")
	sc := bufio.NewScanner(stdout)
	sc.Buffer(make([]byte, 0, 4096), 1024*1024)
	found := ""
	for sc.Scan() {
		line := sc.Text()
		if strings.HasPrefix(line, "id name ") {
			found = strings.TrimPrefix(line, "id name ")
			break
		}
	}
	_, _ = fmt.Fprintln(stdin, "quit")
	_ = stdin.Close()
	_ = cmd.Wait()

	if found != "" {
		setHealth(true, found)
		return
	}
	setHealth(false, "uci handshake missing id name")
}

func setHealth(ok bool, version string) {
	healthMu.Lock()
	defer healthMu.Unlock()
	healthOk = ok
	healthVersion = version
}

func handleHealth(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodGet {
		http.Error(w, `{"error":"GET required"}`, http.StatusMethodNotAllowed)
		return
	}
	healthMu.RLock()
	ok := healthOk
	ver := healthVersion
	healthMu.RUnlock()
	w.Header().Set("Content-Type", "application/json")
	_ = json.NewEncoder(w).Encode(map[string]interface{}{
		"ok":      ok,
		"version": ver,
	})
}

func probeExplorerMonitor() (bool, string) {
	url := strings.TrimSpace(explorerMonitorURL)
	if url == "" {
		return true, ""
	}
	ctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
	defer cancel()
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, url, nil)
	if err != nil {
		return false, err.Error()
	}
	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		// A slow /monitor means the process is up but the CPU is busy (Stockfish
		// shares this machine). Failing readiness here makes Render recycle the
		// whole container and the explorer returns 502 while it restarts.
		var netErr net.Error
		if errors.Is(err, context.DeadlineExceeded) || (errors.As(err, &netErr) && netErr.Timeout()) {
			log.Printf("explorer monitor slow; not failing readiness: %v", err)
			return true, ""
		}
		return false, err.Error()
	}
	_, _ = io.Copy(io.Discard, resp.Body)
	_ = resp.Body.Close()
	if resp.StatusCode < 200 || resp.StatusCode >= 300 {
		return false, fmt.Sprintf("status %d", resp.StatusCode)
	}
	return true, ""
}

func handleReady(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodGet {
		http.Error(w, `{"error":"GET required"}`, http.StatusMethodNotAllowed)
		return
	}
	healthMu.RLock()
	ok := healthOk
	ver := healthVersion
	healthMu.RUnlock()
	explorerOK, explorerErr := probeExplorerMonitor()
	ready := ok && explorerOK
	w.Header().Set("Content-Type", "application/json")
	if !ready {
		w.WriteHeader(http.StatusServiceUnavailable)
	}
	_ = json.NewEncoder(w).Encode(map[string]interface{}{
		"ok":            ready,
		"stockfish":     ok,
		"version":       ver,
		"explorer":      explorerOK,
		"explorerError": explorerErr,
	})
}

func handleMetrics(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodGet {
		http.Error(w, "GET required", http.StatusMethodNotAllowed)
		return
	}
	w.Header().Set("Content-Type", "text/plain; charset=utf-8")
	_, _ = fmt.Fprintf(w, "stockfish_wrapper_active_sessions %d\n", activeSessions.Load())
	_, _ = fmt.Fprintf(w, "stockfish_wrapper_waiting_clients %d\n", waitingClients.Load())
	_, _ = fmt.Fprintf(w, "stockfish_wrapper_total_sessions %d\n", totalSessions.Load())
	_, _ = fmt.Fprintf(w, "stockfish_wrapper_kill_count %d\n", killCount.Load())
}

// waitForSessionSlot blocks until a session slot is free. It returns false, with
// no slot taken, when the client disconnects first.
func waitForSessionSlot(ctx context.Context) bool {
	select {
	case sessionSlots <- struct{}{}:
		return true
	default:
	}
	waitingClients.Add(1)
	defer waitingClients.Add(-1)
	started := time.Now()
	log.Printf("stockfish session limit reached (%d); client waiting", maxSessions)
	select {
	case sessionSlots <- struct{}{}:
		log.Printf("stockfish session slot free after %s", time.Since(started).Round(time.Millisecond))
		return true
	case <-ctx.Done():
		log.Printf("waiting client left after %s", time.Since(started).Round(time.Millisecond))
		return false
	}
}

func handleUCIWebSocket(w http.ResponseWriter, r *http.Request) {
	ctx := r.Context()
	// Wait before the WebSocket handshake: the API starts its engine start-up
	// timeout once the socket opens, so time in the queue does not count.
	if !waitForSessionSlot(ctx) {
		return
	}
	// Deferred first, so it runs last: the engine process has exited by then.
	defer func() { <-sessionSlots }()

	c, err := websocket.Accept(w, r, &websocket.AcceptOptions{
		OriginPatterns:  []string{"*"},
		CompressionMode: websocket.CompressionDisabled,
	})
	if err != nil {
		log.Printf("websocket accept failed: %v", err)
		return
	}
	defer func() {
		_ = c.Close(websocket.StatusNormalClosure, "done")
	}()

	totalSessions.Add(1)
	activeSessions.Add(1)
	defer activeSessions.Add(-1)

	cmd := exec.Command(stockfishPath)
	stdin, err := cmd.StdinPipe()
	if err != nil {
		_ = c.Close(websocket.StatusInternalError, "stdin pipe")
		return
	}
	stdout, err := cmd.StdoutPipe()
	if err != nil {
		_ = c.Close(websocket.StatusInternalError, "stdout pipe")
		return
	}
	stderr, err := cmd.StderrPipe()
	if err != nil {
		_ = c.Close(websocket.StatusInternalError, "stderr pipe")
		return
	}

	if err := cmd.Start(); err != nil {
		_ = c.Close(websocket.StatusInternalError, "engine start")
		return
	}
	deprioritizeEngine(cmd)

	var wg sync.WaitGroup
	wg.Add(2)

	go func() {
		defer wg.Done()
		sc := bufio.NewScanner(stdout)
		sc.Buffer(make([]byte, 0, 8192), 4*1024*1024)
		for sc.Scan() {
			line := sc.Text()
			ctxW, cancel := context.WithTimeout(context.Background(), 30*time.Second)
			werr := c.Write(ctxW, websocket.MessageText, []byte(line))
			cancel()
			if werr != nil {
				return
			}
		}
	}()

	go func() {
		defer wg.Done()
		sc := bufio.NewScanner(stderr)
		for sc.Scan() {
			line := "! " + sc.Text()
			ctxW, cancel := context.WithTimeout(context.Background(), 30*time.Second)
			werr := c.Write(ctxW, websocket.MessageText, []byte(line))
			cancel()
			if werr != nil {
				return
			}
		}
	}()

	go func() {
		<-ctx.Done()
		_, _ = stdin.Write([]byte("quit\n"))
	}()

readLoop:
	for {
		typ, data, rerr := c.Read(ctx)
		if rerr != nil {
			break readLoop
		}
		if typ != websocket.MessageText {
			continue
		}
		if len(data) > maxClientFrameBytes {
			killCount.Add(1)
			break readLoop
		}
		payload := string(data)
		lines := strings.Split(strings.ReplaceAll(payload, "\r\n", "\n"), "\n")
		for _, line := range lines {
			line = strings.TrimSpace(line)
			if line == "" {
				continue
			}
			if len(line) > maxClientFrameBytes {
				killCount.Add(1)
				break readLoop
			}
			if _, werr := stdin.Write([]byte(line + "\n")); werr != nil {
				break readLoop
			}
		}
	}

	_, _ = stdin.Write([]byte("quit\n"))
	_ = stdin.Close()

	waitDone := make(chan struct{})
	go func() {
		_ = cmd.Wait()
		close(waitDone)
	}()

	select {
	case <-waitDone:
	case <-time.After(2 * time.Second):
		if cmd.Process != nil {
			_ = cmd.Process.Kill()
			killCount.Add(1)
		}
		<-waitDone
	}

	wg.Wait()
}
