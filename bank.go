package main

import (
	"fmt"
	"io/fs"
	"log"
	"os"
	"sort"
	"strings"

	"gopkg.in/yaml.v3"
)

// Question mirrors the HyperShift Quest bank schema (see AGENTS.md).
// The Correct flags and rubrics are server-side only — they are never
// serialized to clients in the public game state.
type Question struct {
	ID       string   `yaml:"id" json:"id"`
	Topic    string   `yaml:"topic" json:"topic"`
	Depth    int      `yaml:"depth" json:"depth"`
	Format   string   `yaml:"format" json:"format"`
	Question string   `yaml:"question" json:"question"`
	Options  []Option `yaml:"options" json:"options"`
	Rubric   *Rubric  `yaml:"rubric" json:"rubric,omitempty"`
	Source   string   `yaml:"source" json:"source"`
	Why      string   `yaml:"why" json:"why"`
}

type Option struct {
	Text    string `yaml:"text" json:"text"`
	Correct bool   `yaml:"correct" json:"-"`
}

type Rubric struct {
	MustCover      []string  `yaml:"must_cover" json:"must_cover"`
	CommonMistakes []Mistake `yaml:"common_mistakes" json:"common_mistakes"`
}

type Mistake struct {
	Mistake    string `yaml:"mistake" json:"mistake"`
	Correction string `yaml:"correction" json:"correction"`
}

// Board is the 24-tile quest board layout.
type Board struct {
	Name  string `yaml:"name" json:"name"`
	Tiles []Tile `yaml:"tiles" json:"tiles"`
}

type Tile struct {
	N        int    `yaml:"n" json:"n"`
	Type     string `yaml:"type" json:"type,omitempty"`
	Category string `yaml:"category" json:"category,omitempty"`
	Format   string `yaml:"format" json:"format,omitempty"`
	Special  string `yaml:"special" json:"special,omitempty"`
}

// LoadBank loads the question bank and board. An empty dir uses the bank
// embedded in the binary; otherwise dir must contain the question YAML
// files (and optionally board.yaml) — this repository's bank/ directory
// is the canonical source, and the -bank flag points here for live edits.
func LoadBank(dir string) ([]Question, Board, string, error) {
	if dir == "" {
		qs, b, err := readBankFS(embeddedFS())
		if err == nil && len(qs) == 0 {
			err = fmt.Errorf("embedded bank has no questions")
		}
		return qs, b, "the embedded bank", err
	}

	st, err := os.Stat(dir)
	if err != nil {
		return nil, Board{}, "", fmt.Errorf("bank dir %s: %w", dir, err)
	}
	if !st.IsDir() {
		return nil, Board{}, "", fmt.Errorf("bank dir %s is not a directory", dir)
	}
	if _, statErr := fs.Stat(os.DirFS(dir), "board.yaml"); statErr != nil {
		log.Printf("bank dir %s has no board.yaml; using the default 24-tile board", dir)
	}
	qs, b, err := readBankFS(os.DirFS(dir))
	if err != nil {
		return nil, Board{}, "", err
	}
	// Refuse an empty bank: the server would start and then panic on the
	// first round when it indexes the deck.
	if len(qs) == 0 {
		return nil, Board{}, "", fmt.Errorf("bank dir %s contains no question YAML files", dir)
	}
	return qs, b, dir, nil
}

func embeddedFS() fs.FS {
	sub, err := fs.Sub(embeddedBank, "bank")
	if err != nil {
		panic(err)
	}
	return sub
}

func readBankFS(fsys fs.FS) ([]Question, Board, error) {
	entries, err := fs.ReadDir(fsys, ".")
	if err != nil {
		return nil, Board{}, err
	}
	var qs []Question
	var board Board
	for _, e := range entries {
		if e.IsDir() || !strings.HasSuffix(e.Name(), ".yaml") {
			continue
		}
		data, err := fs.ReadFile(fsys, e.Name())
		if err != nil {
			return nil, Board{}, err
		}
		if e.Name() == "board.yaml" {
			if err := yaml.Unmarshal(data, &board); err != nil {
				return nil, Board{}, fmt.Errorf("%s: %w", e.Name(), err)
			}
			continue
		}
		var file []Question
		if err := yaml.Unmarshal(data, &file); err != nil {
			return nil, Board{}, fmt.Errorf("%s: %w", e.Name(), err)
		}
		qs = append(qs, file...)
	}
	if len(board.Tiles) == 0 {
		board = defaultBoard()
	}
	sort.Slice(qs, func(i, j int) bool { return qs[i].ID < qs[j].ID })
	return qs, board, nil
}

// defaultBoard is the canonical quest board, used when no board.yaml is
// present. It matches bank/board.yaml.
func defaultBoard() Board {
	tiles := []Tile{{N: 1, Type: "start"}, {N: 24, Type: "finish"}, {N: 7, Type: "wild"}}
	specs := []struct {
		n                int
		category, format string
		special          string
	}{
		{2, "architecture", "mcq", ""}, {3, "networking", "mcq", ""},
		{4, "control-plane", "explain", ""}, {5, "data-plane", "mcq", ""},
		{6, "lifecycle", "mcq", ""}, {8, "architecture", "code", ""},
		{9, "networking", "explain", ""}, {10, "kubevirt", "mcq", ""},
		{11, "control-plane", "mcq", ""}, {12, "lifecycle", "explain", ""},
		{13, "architecture", "mcq", "challenge"}, {14, "kubevirt", "code", ""},
		{15, "control-plane", "mcq", ""}, {16, "data-plane", "explain", ""},
		{17, "lifecycle", "code", ""}, {18, "kubevirt", "explain", ""},
		{19, "networking", "scenario", ""}, {20, "data-plane", "scenario", ""},
		{21, "control-plane", "explain", "challenge"}, {22, "lifecycle", "mcq", ""},
		{23, "kubevirt", "scenario", ""},
	}
	for _, s := range specs {
		tiles = append(tiles, Tile{N: s.n, Category: s.category, Format: s.format, Special: s.special})
	}
	sort.Slice(tiles, func(i, j int) bool { return tiles[i].N < tiles[j].N })
	return Board{Name: "HyperShift Quest", Tiles: tiles}
}
