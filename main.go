// HyperShift Quest — a Kahoot-style multiplayer quiz server for the
// HyperShift question bank. One host runs it on the company network;
// players join from a browser and race tokens across the quest board.
//
// Usage:
//
//	go run .                       # embedded bank, defaults
//	go run . -config quest.toml    # configuration file
//	go run . -bank bank/           # load the YAML files live instead
//	go run . -addr :8080           # flag overrides config
//
// See quest.toml.example for all configuration options.
package main

import (
	"embed"
	"encoding/json"
	"flag"
	"fmt"
	"log"
	"net/http"
	"os"
	"sync"
	"time"

	"github.com/BurntSushi/toml"
)

//go:embed bank
var embeddedBank embed.FS

//go:embed web/app.html
var appHTML []byte

// Config is the quest.toml configuration. Every field has a working
// default; the file itself is optional.
type Config struct {
	Addr string `toml:"addr"`
	Game struct {
		Rounds             int            `toml:"rounds"`               // questions per game; 0 = all
		SecondsPerQuestion int            `toml:"seconds_per_question"` // mcq timer (legacy fallback)
		SecondsPerFormat   map[string]int `toml:"seconds_per_format"`   // per-format timer overrides
		IntroSeconds       int            `toml:"intro_seconds"`        // format intro before the timer; 0 = off
		Formats            []string       `toml:"formats"`              // deck filter, e.g. ["mcq"]; empty = all
	} `toml:"game"`
	// Grader configures the game-master launchers (scripts/graders.py),
	// not the server. It is declared so that its keys are not reported as
	// unknown when the launchers and the server share one quest.toml.
	Grader struct {
		Backend string   `toml:"backend"` // claude (default), pi or command
		Model   string   `toml:"model"`
		Effort  string   `toml:"effort"`
		Command []string `toml:"command"` // argv for the command backend
	} `toml:"grader"`
}

func defaultConfig() Config {
	var c Config
	c.Addr = ":8080"
	c.Game.Rounds = 15
	c.Game.SecondsPerQuestion = 30
	c.Game.IntroSeconds = 2
	return c
}

func loadConfig(path string) (Config, error) {
	c := defaultConfig()
	if path == "" {
		if _, err := os.Stat("quest.toml"); err == nil {
			path = "quest.toml"
		} else {
			return c, nil
		}
	}
	md, err := toml.DecodeFile(path, &c)
	if err != nil {
		return c, fmt.Errorf("config %s: %w", path, err)
	}
	// Surface keys this binary no longer understands, notably a stale
	// [bank] path left over from when the bank could load from a
	// HyperShift checkout. Silently ignoring it would hide the switch to
	// the embedded bank.
	for _, key := range md.Undecoded() {
		log.Printf("config %s: ignoring unknown key %s", path, key)
	}
	if c.Game.SecondsPerQuestion <= 0 {
		c.Game.SecondsPerQuestion = 30
	}
	if c.Game.IntroSeconds < 0 {
		c.Game.IntroSeconds = 0
	}
	return c, nil
}

func main() {
	configPath := flag.String("config", "", "path to quest.toml (default: ./quest.toml if present)")
	addr := flag.String("addr", "", "listen address, overrides config")
	bankDir := flag.String("bank", "", "load question YAML files from this directory instead of the embedded bank (e.g. bank/)")
	flag.Parse()

	cfg, err := loadConfig(*configPath)
	if err != nil {
		log.Fatal(err)
	}
	if *addr != "" {
		cfg.Addr = *addr
	}

	questions, board, source, err := LoadBank(*bankDir)
	if err != nil {
		log.Fatal(err)
	}
	mcq := 0
	for _, q := range questions {
		if q.Format == "mcq" {
			mcq++
		}
	}
	log.Printf("HyperShift Quest: %d questions (%d mcq) loaded from %s", len(questions), mcq, source)

	hub := NewHub(questions, board, cfg)

	mux := http.NewServeMux()
	mux.HandleFunc("GET /{$}", serveApp)
	mux.HandleFunc("GET /host", serveApp)
	mux.HandleFunc("GET /board", serveApp)
	mux.HandleFunc("GET /solo", serveApp)

	mux.HandleFunc("POST /api/rooms", jsonHandler(hub.CreateRoom))
	mux.HandleFunc("POST /api/solo", jsonHandler(hub.CreateSolo))
	mux.HandleFunc("POST /api/rooms/{code}/join", jsonHandler(hub.Join))
	mux.HandleFunc("POST /api/rooms/{code}/identify", jsonHandler(hub.Identify))
	mux.HandleFunc("GET /api/rooms/{code}/state", jsonHandler(hub.State))
	mux.HandleFunc("GET /api/rooms/{code}/events", hub.Events)
	mux.HandleFunc("POST /api/rooms/{code}/answer", jsonHandler(hub.Answer))
	mux.HandleFunc("POST /api/rooms/{code}/host/{action}", jsonHandler(hub.HostAction))
	mux.HandleFunc("POST /api/rooms/{code}/solo/{action}", jsonHandler(hub.SoloAction))
	mux.HandleFunc("GET /api/rooms/{code}/hostview", jsonHandler(hub.HostView))
	mux.HandleFunc("GET /api/rooms/{code}/grading", jsonHandler(hub.GradingQueue))
	mux.HandleFunc("POST /api/rooms/{code}/grade", jsonHandler(hub.Grade))
	mux.HandleFunc("POST /api/rooms/{code}/complete-grading", jsonHandler(hub.CompleteGrading))

	log.Printf("listening on %s — players: http://<this-host>%s/  host: /host  board: /board", hostLabel(cfg.Addr), portLabel(cfg.Addr))
	srv := &http.Server{
		Addr:              cfg.Addr,
		Handler:           mux,
		ReadHeaderTimeout: 5 * time.Second,
	}
	log.Fatal(srv.ListenAndServe())
}

func serveApp(w http.ResponseWriter, r *http.Request) {
	w.Header().Set("Content-Type", "text/html; charset=utf-8")
	w.Write(appHTML)
}

// jsonHandler adapts hub methods returning (any, error) to HTTP.
func jsonHandler(fn func(*http.Request) (any, error)) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		payload, err := fn(r)
		if err != nil {
			w.Header().Set("Content-Type", "application/json")
			w.WriteHeader(http.StatusBadRequest)
			json.NewEncoder(w).Encode(map[string]string{"error": err.Error()})
			return
		}
		w.Header().Set("Content-Type", "application/json")
		json.NewEncoder(w).Encode(payload)
	}
}

func hostLabel(addr string) string {
	if len(addr) > 0 && addr[0] == ':' {
		host, _ := os.Hostname()
		return host
	}
	return addr
}

func portLabel(addr string) string {
	if len(addr) > 0 && addr[0] == ':' {
		return addr
	}
	return ""
}

// The hub keeps idle rooms from accumulating forever during long-lived
// deployments. Game nights on a laptop can just restart the binary.
const roomIdleTimeout = 2 * time.Hour

var cleanupOnce sync.Once
