package main

import (
	cryptorand "crypto/rand"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"math/rand"
	"net/http"
	"slices"
	"strings"
	"sync"
	"time"
	"unicode/utf8"
)

// ---------------------------------------------------------------- hub ---

type Hub struct {
	mu        sync.Mutex
	rooms     map[string]*Room
	questions []Question
	board     Board
	cfg       Config
}

func NewHub(questions []Question, board Board, cfg Config) *Hub {
	h := &Hub{rooms: map[string]*Room{}, questions: questions, board: board, cfg: cfg}
	go h.reapIdleRooms()
	return h
}

func (h *Hub) reapIdleRooms() {
	for range time.Tick(10 * time.Minute) {
		h.mu.Lock()
		for code, r := range h.rooms {
			r.mu.Lock()
			idle := time.Since(r.lastActivity) > roomIdleTimeout
			r.mu.Unlock()
			if idle {
				r.close()
				delete(h.rooms, code)
			}
		}
		h.mu.Unlock()
	}
}

func (h *Hub) getRoom(code string) (*Room, error) {
	h.mu.Lock()
	defer h.mu.Unlock()
	r, ok := h.rooms[code]
	if !ok {
		return nil, fmt.Errorf("no room %q — ask the host for the code", code)
	}
	return r, nil
}

const codeAlphabet = "ABCDEFGHJKLMNPQRSTUVWXYZ23456789" // no I, O, 0, 1

func (h *Hub) CreateRoom(r *http.Request) (any, error) {
	var body struct {
		Host string `json:"host"`
	}
	if r.Body != nil {
		json.NewDecoder(r.Body).Decode(&body) // optional
	}
	h.mu.Lock()
	defer h.mu.Unlock()
	room := newRoom(h.newCodeLocked(), h.questions, h.board, h.cfg)
	h.rooms[room.Code] = room
	return map[string]string{"code": room.Code, "hostId": room.hostID}, nil
}

// CreateSolo creates a room for one player with no host console. The
// browser joins as usual and starts the run itself; the launcher keeps the
// host key solely to run the game master. Grading stays host-only, so the
// player's browser still never sees answers or rubrics early.
func (h *Hub) CreateSolo(r *http.Request) (any, error) {
	h.mu.Lock()
	defer h.mu.Unlock()
	room := newRoom(h.newCodeLocked(), h.questions, h.board, h.cfg)
	room.solo = true
	h.rooms[room.Code] = room
	return map[string]string{"code": room.Code, "hostId": room.hostID}, nil
}

// newCodeLocked returns an unused room code. Callers hold h.mu.
func (h *Hub) newCodeLocked() string {
	for {
		code := ""
		for i := 0; i < 4; i++ {
			code += string(codeAlphabet[rand.Intn(len(codeAlphabet))])
		}
		if _, taken := h.rooms[code]; !taken {
			return code
		}
	}
}

func (h *Hub) Join(r *http.Request) (any, error) {
	room, err := h.getRoom(r.PathValue("code"))
	if err != nil {
		return nil, err
	}
	var body struct {
		Name string `json:"name"`
	}
	if err := json.NewDecoder(r.Body).Decode(&body); err != nil {
		return nil, fmt.Errorf("invalid join request: %v", err)
	}
	name := strings.TrimSpace(body.Name)
	if name == "" {
		return nil, fmt.Errorf("a name is required")
	}
	// Trim again after the byte cap: truncation can end the name in a
	// space, and remove() matches trimmed names.
	return room.join(strings.TrimSpace(truncateUTF8(name, 24)))
}

// Identify reports whether a player credential is still known to the room,
// and the name it belongs to. The browser calls it on every SSE
// (re)connect: a removed player must not keep its stored identity just
// because a newcomer has taken the same name.
func (h *Hub) Identify(r *http.Request) (any, error) {
	room, err := h.getRoom(r.PathValue("code"))
	if err != nil {
		return nil, err
	}
	var body struct {
		PlayerID string `json:"playerId"`
	}
	if err := json.NewDecoder(r.Body).Decode(&body); err != nil {
		return nil, fmt.Errorf("bad request body")
	}
	return room.identify(body.PlayerID)
}

func (h *Hub) State(r *http.Request) (any, error) {
	room, err := h.getRoom(r.PathValue("code"))
	if err != nil {
		return nil, err
	}
	return room.publicState(), nil
}

func (h *Hub) Events(w http.ResponseWriter, r *http.Request) {
	room, err := h.getRoom(r.PathValue("code"))
	if err != nil {
		http.Error(w, err.Error(), http.StatusNotFound)
		return
	}
	room.serveEvents(w, r)
}

func (h *Hub) Answer(r *http.Request) (any, error) {
	room, err := h.getRoom(r.PathValue("code"))
	if err != nil {
		return nil, err
	}
	var body struct {
		PlayerID  string `json:"playerId"`
		OptionID  int    `json:"optionId"`
		OptionIDs []int  `json:"optionIds"`
		Text      string `json:"text"`
	}
	if err := json.NewDecoder(r.Body).Decode(&body); err != nil {
		return nil, fmt.Errorf("bad request body")
	}
	// Single-answer clients send optionId; multi-select clients send
	// optionIds. Both end up in the same set-shaped answer.
	optionIDs := body.OptionIDs
	if len(optionIDs) == 0 && body.OptionID >= 0 {
		optionIDs = []int{body.OptionID}
	}
	return nil, room.answer(body.PlayerID, optionIDs, body.Text)
}

// Draft autosaves a player's in-progress open-format answer. It is not a
// submission; see Room.draft.
func (h *Hub) Draft(r *http.Request) (any, error) {
	room, err := h.getRoom(r.PathValue("code"))
	if err != nil {
		return nil, err
	}
	var body struct {
		PlayerID string `json:"playerId"`
		Text     string `json:"text"`
	}
	if err := json.NewDecoder(r.Body).Decode(&body); err != nil {
		return nil, fmt.Errorf("bad request body")
	}
	return nil, room.draft(body.PlayerID, body.Text)
}

func (h *Hub) HostAction(r *http.Request) (any, error) {
	room, err := h.getRoom(r.PathValue("code"))
	if err != nil {
		return nil, err
	}
	var body struct {
		HostID string `json:"hostId"`
		Name   string `json:"name"`
	}
	json.NewDecoder(r.Body).Decode(&body)
	if body.HostID != room.hostID {
		return nil, fmt.Errorf("not the host")
	}
	switch r.PathValue("action") {
	case "start":
		return nil, room.start()
	case "next":
		return nil, room.next()
	case "end":
		return nil, room.end()
	case "remove":
		return nil, room.remove(body.Name)
	default:
		return nil, fmt.Errorf("unknown host action %q", r.PathValue("action"))
	}
}

// SoloAction runs the host controls a solo player needs: start, next and
// end. There is no host console in solo mode, so the room's one player
// authorises these with its own id. The launcher's host key is only used
// for grading and is never sent to the browser.
func (h *Hub) SoloAction(r *http.Request) (any, error) {
	room, err := h.getRoom(r.PathValue("code"))
	if err != nil {
		return nil, err
	}
	var body struct {
		PlayerID string `json:"playerId"`
	}
	json.NewDecoder(r.Body).Decode(&body)
	return nil, room.soloAction(body.PlayerID, r.PathValue("action"))
}

// GradingQueue returns the open-format round awaiting grades: the
// question with its rubric plus every player's submitted text. Host-only.
func (h *Hub) GradingQueue(r *http.Request) (any, error) {
	room, err := h.getRoom(r.PathValue("code"))
	if err != nil {
		return nil, err
	}
	return room.gradingQueue(r.URL.Query().Get("hostId"))
}

// Grade records one player's grade for the current open-format round.
// Host-only; typically called by the host's Claude session acting as
// game master (see skills/quest-gamemaster).
func (h *Hub) Grade(r *http.Request) (any, error) {
	room, err := h.getRoom(r.PathValue("code"))
	if err != nil {
		return nil, err
	}
	var body struct {
		HostID   string `json:"hostId"`
		PlayerID string `json:"playerId"`
		Gained   int    `json:"gained"`
		Feedback string `json:"feedback"`
	}
	if err := json.NewDecoder(r.Body).Decode(&body); err != nil {
		return nil, fmt.Errorf("bad request body")
	}
	return nil, room.grade(body.HostID, body.PlayerID, body.Gained, body.Feedback)
}

func (h *Hub) CompleteGrading(r *http.Request) (any, error) {
	room, err := h.getRoom(r.PathValue("code"))
	if err != nil {
		return nil, err
	}
	var body struct {
		HostID string `json:"hostId"`
	}
	json.NewDecoder(r.Body).Decode(&body)
	return nil, room.completeGrading(body.HostID)
}

func (h *Hub) HostView(r *http.Request) (any, error) {
	room, err := h.getRoom(r.PathValue("code"))
	if err != nil {
		return nil, err
	}
	return room.hostView(r.URL.Query().Get("hostId"))
}

// --------------------------------------------------------------- room ---

type Player struct {
	ID             string    `json:"id"`
	Name           string    `json:"name"`
	Score          int       `json:"score"`
	Tile           int       `json:"tile"`
	Streak         int       `json:"streak"`
	Answered       bool      `json:"answered"`
	LastCorrect    bool      `json:"lastCorrect"`
	LastGained     int       `json:"lastGained"`
	LastFeedback   string    `json:"lastFeedback,omitempty"`
	choice         []int     // internal: option indices chosen this round (mcq, sorted set)
	answerText     string    // internal: submitted text (open formats)
	answeredAt     time.Time // internal: when the answer was accepted this round
	graded         bool      // internal: grade recorded for this round
	gradeGained    int       // internal: points awarded by the grader
	gradeFeedback  string    // internal: grader feedback shown at reveal
	idleRounds     int       // internal: consecutive rounds missed; auto-skipped at idleSkipRounds
	joinedMidRound bool      // internal: joined while a round was live, so that round does not count as missed
	autoSubmitted  bool      // internal: the round expired and an autosaved draft became the answer
}

// idleSkipRounds is how many consecutive rounds a player may miss before
// the room stops waiting for them when deciding whether everyone answered.
// The count resets as soon as they answer again. This keeps one closed
// laptop from running every round to its full timer.
const idleSkipRounds = 2

type Room struct {
	Code   string
	hostID string

	mu           sync.Mutex
	players      map[string]*Player
	order        []string // join order
	phase        string   // lobby | question | grading | reveal | finished
	deck         []Question
	round        int // index into deck
	introUntil   time.Time
	deadline     time.Time
	optionOrder  []int // display order -> original option index
	reveal       *revealInfo
	subs         map[chan []byte]struct{}
	board        Board
	cfg          Config
	lastActivity time.Time
	winners      []string // finishers at tile 24, score tie-break applied
	solo         bool     // hostless one-player run; the player drives advancement
}

type revealInfo struct {
	Format     string         `json:"format"`
	CorrectIDs []int          `json:"correctIds"` // empty for open formats
	MustCover  []string       `json:"mustCover,omitempty"`
	Mistakes   []Mistake      `json:"mistakes,omitempty"`
	Why        string         `json:"why"`
	Source     string         `json:"source"`
	Results    []playerResult `json:"results"`
}

type playerResult struct {
	Name     string `json:"name"`
	Correct  bool   `json:"correct"`
	Gained   int    `json:"gained"`
	Advanced int    `json:"advanced"` // tiles moved this round (0 = held)
	Feedback string `json:"feedback,omitempty"`
}

func newRoom(code string, questions []Question, board Board, cfg Config) *Room {
	deck := make([]Question, 0, len(questions))
	for _, q := range questions {
		if !q.playable() {
			continue
		}
		if len(cfg.Game.Formats) > 0 && !contains(cfg.Game.Formats, q.Format) {
			continue
		}
		deck = append(deck, q)
	}
	rand.Shuffle(len(deck), func(i, j int) { deck[i], deck[j] = deck[j], deck[i] })
	n := cfg.Game.Rounds
	if n <= 0 || n > len(deck) {
		n = len(deck)
	}
	return &Room{
		Code:         code,
		hostID:       randomID("host"),
		players:      map[string]*Player{},
		phase:        "lobby",
		deck:         deck[:n],
		board:        board,
		cfg:          cfg,
		subs:         map[chan []byte]struct{}{},
		lastActivity: time.Now(),
	}
}

// playable means the question can run in the multiplayer engine:
// mcq auto-grades; the rubric formats go through the grading phase.
func (q Question) playable() bool {
	if q.Format == "mcq" {
		return len(q.Options) >= 2
	}
	return q.Rubric != nil && len(q.Rubric.MustCover) > 0
}

func contains(list []string, s string) bool {
	for _, v := range list {
		if v == s {
			return true
		}
	}
	return false
}

func (r *Room) close() {
	r.mu.Lock()
	defer r.mu.Unlock()
	for ch := range r.subs {
		close(ch)
	}
}

func (r *Room) touch() { r.lastActivity = time.Now() }

func (r *Room) join(name string) (any, error) {
	r.mu.Lock()
	defer r.mu.Unlock()
	r.touch()
	if r.phase == "finished" {
		return nil, fmt.Errorf("the game is over")
	}
	// Normal rooms accept latecomers while a round is live: real game
	// nights are messy, and a player who arrives after the lobby should
	// still be able to play. Solo runs keep their single player and stay
	// lobby-only, because there is no roller rotation to join yet.
	if r.solo && (r.phase != "lobby" || len(r.players) > 0) {
		return nil, fmt.Errorf("this solo run already has its player")
	}
	// The UI highlights "you" by name, so names must identify one player.
	for _, id := range r.order {
		if strings.EqualFold(r.players[id].Name, name) {
			return nil, fmt.Errorf("the name %q is already taken in this room", name)
		}
	}
	id := randomID("p")
	p := &Player{ID: id, Name: name, Tile: 1}
	// A round is already under way: do not charge the newcomer a missed
	// round for the partial one they walked into.
	if r.phase == "question" || r.phase == "grading" {
		p.joinedMidRound = true
	}
	r.players[id] = p
	r.order = append(r.order, id)
	r.broadcast()
	// The name is truncated at the byte cap; return what the server kept
	// so the browser can match itself against the public player list.
	return map[string]string{"playerId": id, "code": r.Code, "name": name}, nil
}

// remove drops a player by name, for the host console. Names are unique
// case-insensitively, so a trimmed, case-insensitive match identifies one
// player. Removing the last player a live round is waiting for closes the
// round as an answer would; removal is refused once the game is over, so
// a stray click cannot rewrite the recorded result.
func (r *Room) remove(name string) error {
	r.mu.Lock()
	defer r.mu.Unlock()
	r.touch()
	name = strings.TrimSpace(name)
	if name == "" {
		return fmt.Errorf("a name is required")
	}
	if r.solo {
		return fmt.Errorf("cannot remove players from a solo run")
	}
	if r.phase == "finished" {
		return fmt.Errorf("the game is over")
	}
	idx := -1
	for i, id := range r.order {
		if strings.EqualFold(r.players[id].Name, name) {
			idx = i
			break
		}
	}
	if idx < 0 {
		return fmt.Errorf("no player named %q in this room", name)
	}
	id := r.order[idx]
	p := r.players[id]
	// Only a player the room is actually waiting for can unblock the
	// round. Removing an already-skipped player must not make an
	// all-idle round look complete.
	wasAwaited := !p.Answered && p.idleRounds < idleSkipRounds
	delete(r.players, id)
	r.order = append(r.order[:idx], r.order[idx+1:]...)
	// A removed player must not linger in the standings, in a reveal that
	// is already up, or as a recorded winner. Recorded winners are a
	// display list, not a credential, so dropping the name is enough; if
	// no finisher is left, promote the next one (settleWinnerLocked is a
	// no-op when nobody remains on tile 24).
	r.winners = slices.DeleteFunc(r.winners, func(w string) bool { return w == p.Name })
	if r.phase == "reveal" {
		// If no finisher is left, promote the next one instead of
		// leaving the room with a winner who is no longer here.
		r.settleWinnerLocked()
	}
	if r.reveal != nil {
		r.reveal.Results = slices.DeleteFunc(r.reveal.Results,
			func(res playerResult) bool { return res.Name == p.Name })
	}
	// An answer can only close a live question: never during the format
	// intro and never after the deadline (the round timer handles that).
	if wasAwaited && r.phase == "question" && r.answeringOpenLocked() &&
		r.allAnsweredLocked() {
		r.finishQuestionLocked()
		return nil
	}
	r.broadcast()
	return nil
}

// identify returns the name for a player credential, or an error when the
// server no longer knows it (the host removed the player, or the room was
// recreated). The browser uses this on every SSE (re)connect; matching the
// public player list by name is not enough, because a newcomer may have
// taken the removed player's name.
func (r *Room) identify(playerID string) (any, error) {
	r.mu.Lock()
	defer r.mu.Unlock()
	p, ok := r.players[playerID]
	if !ok {
		return nil, fmt.Errorf("unknown player")
	}
	return map[string]string{"name": p.Name}, nil
}

// answeringOpenLocked reports whether answer() would accept a submission
// right now: the intro is over and the deadline has not passed.
func (r *Room) answeringOpenLocked() bool {
	now := time.Now()
	if !r.introUntil.IsZero() && now.Before(r.introUntil) {
		return false
	}
	return !now.After(r.deadline)
}

func (r *Room) start() error {
	r.mu.Lock()
	defer r.mu.Unlock()
	r.touch()
	return r.startLocked()
}

func (r *Room) startLocked() error {
	if r.phase != "lobby" {
		return fmt.Errorf("game already started")
	}
	if len(r.players) == 0 {
		return fmt.Errorf("no players have joined yet")
	}
	r.round = 0
	r.beginRoundLocked()
	return nil
}

// defaultSecondsPerFormat are the answering windows when the config does
// not override them. Typing an explain/code/scenario answer needs far
// more time than picking an mcq option.
var defaultSecondsPerFormat = map[string]int{
	"mcq":      30,
	"explain":  120,
	"code":     180,
	"scenario": 150,
}

// questionSeconds returns the answering window for a question format. A
// per-format override wins; otherwise mcq uses seconds_per_question (the
// legacy single-timer knob), the open formats use their defaults, and
// unknown formats fall back to seconds_per_question.
func (c Config) questionSeconds(format string) int {
	if n := c.Game.SecondsPerFormat[format]; n > 0 {
		return n
	}
	if n := defaultSecondsPerFormat[format]; n > 0 && format != "mcq" {
		return n
	}
	if c.Game.SecondsPerQuestion > 0 {
		return c.Game.SecondsPerQuestion
	}
	return defaultSecondsPerFormat["mcq"]
}

func (r *Room) beginRoundLocked() {
	q := r.deck[r.round]
	if q.Format == "mcq" {
		// Shuffle the option order so correct answers are not
		// positionally predictable across rooms.
		r.optionOrder = rand.Perm(len(q.Options))
	} else {
		r.optionOrder = nil
	}
	for _, p := range r.players {
		p.Answered, p.LastCorrect, p.LastGained, p.LastFeedback = false, false, 0, ""
		p.choice, p.answerText = nil, ""
		p.answeredAt = time.Time{}
		p.graded, p.gradeGained, p.gradeFeedback = false, 0, ""
		p.autoSubmitted = false
	}
	r.reveal = nil
	r.phase = "question"
	seconds := r.cfg.questionSeconds(q.Format)
	start := time.Now()
	r.introUntil = time.Time{}
	if r.cfg.Game.IntroSeconds > 0 {
		r.introUntil = start.Add(time.Duration(r.cfg.Game.IntroSeconds) * time.Second)
		start = r.introUntil
	}
	r.deadline = start.Add(time.Duration(seconds) * time.Second)
	r.broadcast()
	// A question that closes early (everyone answered) leaves this timer
	// pending. Bind it to its round and deadline so a stale timer cannot
	// end a later round before that round's own timeout.
	round := r.round
	deadline := r.deadline
	time.AfterFunc(time.Until(deadline), func() {
		r.mu.Lock()
		defer r.mu.Unlock()
		if r.phase == "question" && r.round == round &&
			!time.Now().Before(r.deadline) {
			r.finishQuestionLocked()
		}
	})
}

func (r *Room) answer(playerID string, optionIDs []int, text string) error {
	r.mu.Lock()
	defer r.mu.Unlock()
	r.touch()
	if r.phase != "question" {
		return fmt.Errorf("no question is live")
	}
	if !r.introUntil.IsZero() && time.Now().Before(r.introUntil) {
		return fmt.Errorf("question is not live yet")
	}
	p, ok := r.players[playerID]
	if !ok {
		return fmt.Errorf("unknown player")
	}
	if p.Answered {
		return fmt.Errorf("answer already locked in")
	}
	if time.Now().After(r.deadline) {
		return fmt.Errorf("time is up")
	}
	q := r.deck[r.round]
	if q.Format == "mcq" {
		if len(optionIDs) == 0 {
			return fmt.Errorf("an answer is required")
		}
		picked := make([]int, 0, len(optionIDs))
		seen := make(map[int]bool, len(optionIDs))
		for _, id := range optionIDs {
			if id < 0 || id >= len(q.Options) {
				return fmt.Errorf("no such option")
			}
			if seen[id] {
				continue
			}
			seen[id] = true
			picked = append(picked, id)
		}
		p.choice = picked
	} else {
		if len(text) == 0 {
			return fmt.Errorf("an answer is required")
		}
		p.answerText = truncateUTF8(text, 8000)
	}
	p.Answered = true
	p.answeredAt = time.Now()
	if r.allAnsweredLocked() {
		r.finishQuestionLocked()
	} else {
		r.broadcast()
	}
	return nil
}

// draft stores a player's in-progress open-format answer without
// submitting it. The browser autosaves while the player types, so
// finishQuestionLocked can promote the text when the window closes even
// though the player never clicked "lock in". A draft is not a submission:
// it does not mark the player answered, so it never closes the round on
// "everyone answered" while others are still typing. An empty or
// whitespace-only draft clears the saved text.
func (r *Room) draft(playerID, text string) error {
	r.mu.Lock()
	defer r.mu.Unlock()
	r.touch()
	if r.phase != "question" {
		return fmt.Errorf("no question is live")
	}
	if !r.introUntil.IsZero() && time.Now().Before(r.introUntil) {
		return fmt.Errorf("question is not live yet")
	}
	p, ok := r.players[playerID]
	if !ok {
		return fmt.Errorf("unknown player")
	}
	if p.Answered {
		return fmt.Errorf("answer already locked in")
	}
	if r.deck[r.round].Format == "mcq" {
		return fmt.Errorf("this round has no text answer")
	}
	if strings.TrimSpace(text) == "" {
		p.answerText = ""
		return nil
	}
	p.answerText = truncateUTF8(text, 8000)
	return nil
}

// allAnsweredLocked reports whether the room can stop waiting for answers.
// Players auto-skipped after idleSkipRounds consecutive misses no longer
// count until they answer again, so one closed laptop cannot hold a round
// to its full timer.
func (r *Room) allAnsweredLocked() bool {
	for _, id := range r.order {
		p := r.players[id]
		if p.Answered {
			continue
		}
		if p.idleRounds >= idleSkipRounds {
			continue
		}
		return false
	}
	return true
}

// countMissedLocked updates the consecutive-miss counters when a round
// closes. An answer (or a mid-round join, which is not the player's
// fault) resets the count; a missed round increments it.
func (r *Room) countMissedLocked() {
	for _, id := range r.order {
		p := r.players[id]
		switch {
		case p.joinedMidRound:
			p.joinedMidRound = false
			p.idleRounds = 0
		case p.Answered:
			p.idleRounds = 0
		default:
			p.idleRounds++
		}
	}
}

// correctOptionIDs returns the original indices of the correct options,
// ascending. A question may have more than one (multi-select).
func correctOptionIDs(q Question) []int {
	ids := make([]int, 0, len(q.Options))
	for i, o := range q.Options {
		if o.Correct {
			ids = append(ids, i)
		}
	}
	return ids
}

// sameChoices reports whether two option-index sets are equal.
func sameChoices(a, b []int) bool {
	if len(a) != len(b) {
		return false
	}
	in := make(map[int]bool, len(a))
	for _, id := range a {
		in[id] = true
	}
	if len(in) != len(a) {
		return false // duplicates
	}
	for _, id := range b {
		if !in[id] {
			return false
		}
	}
	return true
}

// finishQuestionLocked ends the answering window: mcq rounds are graded
// immediately; rubric rounds wait in the grading phase for the game
// master (the host's Claude session, see skills/quest-gamemaster).
func (r *Room) finishQuestionLocked() {
	if r.deck[r.round].Format == "mcq" {
		r.evaluateLocked()
		return
	}
	// An autosaved draft is an answer if the window closed before the
	// player clicked "lock in". Promote it so they are graded on what
	// they wrote instead of scoring zero for missing the button. This
	// also covers a host skipping the round while players are typing.
	for _, id := range r.order {
		p := r.players[id]
		if !p.Answered && strings.TrimSpace(p.answerText) != "" {
			p.Answered = true
			p.autoSubmitted = true
		}
	}
	r.phase = "grading"
	r.broadcast()
}

// evaluateLocked grades an mcq round, awards points, advances tiles, and
// moves to the reveal phase.
func (r *Room) evaluateLocked() {
	q := r.deck[r.round]
	correctIDs := correctOptionIDs(q)
	total := float64(r.cfg.questionSeconds(q.Format))

	rev := &revealInfo{Format: "mcq", CorrectIDs: correctIDs, Why: q.Why, Source: q.Source,
		Results: make([]playerResult, 0, len(r.order))}
	for _, id := range r.order {
		p := r.players[id]
		res := playerResult{Name: p.Name}
		if p.Answered && sameChoices(p.choice, correctIDs) {
			p.Streak++
			base := q.Depth * 10
			speed := int(float64(base) * 0.5 * r.speedFractionLocked(p, total))
			streakBonus := 2 * p.Streak
			if streakBonus > 10 {
				streakBonus = 10
			}
			res.Correct = true
			res.Gained = base + speed + streakBonus
			p.Score += res.Gained
			advance := 2
			if p.Streak >= 3 {
				advance = 3 // hot streak
			}
			res.Advanced = advance
			p.Tile += advance
			if p.Tile > 24 {
				p.Tile = 24
			}
		} else {
			p.Streak = 0
		}
		p.LastCorrect, p.LastGained = res.Correct, res.Gained
		rev.Results = append(rev.Results, res)
	}
	r.countMissedLocked()
	r.settleWinnerLocked()
	r.reveal = rev
	r.phase = "reveal"
	r.broadcast()
}

// speedFractionLocked is the fraction of the answering window still open
// when the player answered, so the mcq speed bonus rewards each player's
// own response time. The window runs from the end of the intro to the
// deadline (total is its length), so the intro never counts. Unanswered or
// out-of-range players get zero.
func (r *Room) speedFractionLocked(p *Player, total float64) float64 {
	if total <= 0 || p.answeredAt.IsZero() {
		return 0
	}
	remaining := r.deadline.Sub(p.answeredAt).Seconds()
	if remaining <= 0 {
		return 0
	}
	frac := remaining / total
	if frac > 1 {
		frac = 1
	}
	return frac
}

// settleWinnerLocked records the players who finished on tile 24 this
// round. Ties are broken on score: the highest scorer wins, and players
// still equal share the win (co-winners). Call it after all scores for
// the round have been applied. Once a win is recorded it never changes,
// because the room finishes on the next advance.
func (r *Room) settleWinnerLocked() {
	if len(r.winners) > 0 {
		return
	}
	best := -1
	finished := false
	for _, id := range r.order {
		if p := r.players[id]; p.Tile >= 24 {
			finished = true
			if p.Score > best {
				best = p.Score
			}
		}
	}
	if !finished {
		return
	}
	for _, id := range r.order {
		if p := r.players[id]; p.Tile >= 24 && p.Score == best {
			r.winners = append(r.winners, p.Name)
		}
	}
}

// gradingQueue exposes the submitted open-format answers with the
// rubric, for the game master. Answer texts are host-only.
func (r *Room) gradingQueue(hostID string) (any, error) {
	r.mu.Lock()
	defer r.mu.Unlock()
	if hostID != r.hostID {
		return nil, fmt.Errorf("not the host")
	}
	if r.phase != "grading" {
		return nil, fmt.Errorf("no round is awaiting grading (phase %q)", r.phase)
	}
	q := r.deck[r.round]
	type submission struct {
		PlayerID      string `json:"playerId"`
		Name          string `json:"name"`
		Answered      bool   `json:"answered"`
		AutoSubmitted bool   `json:"autoSubmitted"` // an autosaved draft promoted at time-up
		Text          string `json:"text"`
		Graded        bool   `json:"graded"`
		Gained        int    `json:"gained"`
	}
	base := q.Depth * 10
	out := map[string]any{
		"round":      r.round,
		"totalRound": len(r.deck),
		"question": map[string]any{
			"id": q.ID, "topic": q.Topic, "depth": q.Depth, "format": q.Format,
			"text": q.Question, "base": base, "half": base / 2,
		},
		"rubric": q.Rubric,
		"why":    q.Why,
		"source": q.Source,
	}
	var subs = make([]submission, 0, len(r.order))
	for _, id := range r.order {
		p := r.players[id]
		subs = append(subs, submission{
			PlayerID: p.ID, Name: p.Name, Answered: p.Answered,
			AutoSubmitted: p.autoSubmitted,
			Text:          p.answerText, Graded: p.graded, Gained: p.gradeGained,
		})
	}
	out["submissions"] = subs
	return out, nil
}

// grade records the game master's verdict for one player. gained is the
// points award (base for full credit, base/2 for half, 0 for a miss) and
// must not exceed the round's base; full credit advances the token and
// feeds the streak.
func (r *Room) grade(hostID, playerID string, gained int, feedback string) error {
	r.mu.Lock()
	defer r.mu.Unlock()
	r.touch()
	if hostID != r.hostID {
		return fmt.Errorf("not the host")
	}
	if r.phase != "grading" {
		return fmt.Errorf("no round is awaiting grading (phase %q)", r.phase)
	}
	p, ok := r.players[playerID]
	if !ok {
		return fmt.Errorf("unknown player")
	}
	base := r.deck[r.round].Depth * 10
	if gained < 0 || gained > base {
		return fmt.Errorf("gained must be between 0 and the round base %d", base)
	}
	p.graded = true
	p.gradeGained = gained
	p.gradeFeedback = truncateUTF8(feedback, 1000)
	return nil
}

// completeGrading finalizes the open round: applies recorded grades
// (ungraded players score zero), advances tiles for full credit, and
// reveals.
func (r *Room) completeGrading(hostID string) error {
	r.mu.Lock()
	defer r.mu.Unlock()
	if hostID != r.hostID {
		return fmt.Errorf("not the host")
	}
	if r.phase != "grading" {
		return fmt.Errorf("no round is awaiting grading (phase %q)", r.phase)
	}
	r.completeGradingLocked()
	return nil
}

func (r *Room) completeGradingLocked() {
	q := r.deck[r.round]
	base := q.Depth * 10
	rev := &revealInfo{Format: q.Format, CorrectIDs: []int{}, Why: q.Why, Source: q.Source,
		Results: make([]playerResult, 0, len(r.order))}
	// The round is closed: show the teaching rubric now. mcq reveals leave
	// these empty, and the rubric never reaches the public state earlier.
	// Copy the slices so the reveal can never mutate the card.
	if q.Rubric != nil {
		rev.MustCover = append([]string(nil), q.Rubric.MustCover...)
		for _, m := range q.Rubric.CommonMistakes {
			if m.Correction != "" {
				rev.Mistakes = append(rev.Mistakes, m)
			}
		}
	}
	for _, id := range r.order {
		p := r.players[id]
		res := playerResult{Name: p.Name, Feedback: p.gradeFeedback}
		if p.graded {
			res.Gained = p.gradeGained
			p.Score += res.Gained
			if res.Gained >= base && base > 0 {
				// Full credit: tile advance and streak, like a
				// correct mcq answer (no speed bonus for typed
				// answers — typing speed is not the game).
				p.Streak++
				streakBonus := 2 * p.Streak
				if streakBonus > 10 {
					streakBonus = 10
				}
				res.Gained += streakBonus
				p.Score += streakBonus
				res.Correct = true
				advance := 2
				if p.Streak >= 3 {
					advance = 3
				}
				res.Advanced = advance
				p.Tile += advance
				if p.Tile > 24 {
					p.Tile = 24
				}
			} else {
				p.Streak = 0
			}
		} else {
			p.Streak = 0
		}
		p.LastCorrect, p.LastGained, p.LastFeedback = res.Correct, res.Gained, res.Feedback
		rev.Results = append(rev.Results, res)
	}
	r.countMissedLocked()
	r.settleWinnerLocked()
	r.reveal = rev
	r.phase = "reveal"
	r.broadcast()
}

func (r *Room) next() error {
	r.mu.Lock()
	defer r.mu.Unlock()
	r.touch()
	return r.nextLocked()
}

func (r *Room) nextLocked() error {
	switch r.phase {
	case "reveal":
	case "question":
		r.finishQuestionLocked()
		return nil
	case "grading":
		// host skips grading: finalize with whatever grades exist
		r.completeGradingLocked()
		return nil
	case "finished":
		return nil
	default:
		return fmt.Errorf("nothing to advance")
	}
	if len(r.winners) > 0 || r.round+1 >= len(r.deck) {
		r.phase = "finished"
	} else {
		r.round++
		r.beginRoundLocked()
	}
	return nil
}

func (r *Room) end() error {
	r.mu.Lock()
	defer r.mu.Unlock()
	r.touch()
	r.endLocked()
	return nil
}

func (r *Room) endLocked() {
	r.phase = "finished"
	r.broadcast()
}

// soloAction lets the solo room's player run the host controls they need.
// It is refused on normal rooms, where only the host key may advance.
func (r *Room) soloAction(playerID, action string) error {
	r.mu.Lock()
	defer r.mu.Unlock()
	r.touch()
	if !r.solo {
		return fmt.Errorf("not a solo run")
	}
	if _, ok := r.players[playerID]; !ok {
		return fmt.Errorf("unknown player")
	}
	switch action {
	case "start":
		return r.startLocked()
	case "next":
		return r.nextLocked()
	case "end":
		r.endLocked()
		return nil
	default:
		return fmt.Errorf("unknown solo action %q", action)
	}
}

// ------------------------------------------------------------- wire ---

type wireQuestion struct {
	Topic   string `json:"topic"`
	Depth   int    `json:"depth"`
	Format  string `json:"format"`
	Text    string `json:"text"`
	Seconds int    `json:"seconds"`
	Multi   bool   `json:"multi,omitempty"` // more than one option is correct
	Options []struct {
		ID   int    `json:"id"`
		Text string `json:"text"`
	} `json:"options"`
}

type wirePlayer struct {
	Name         string `json:"name"`
	Score        int    `json:"score"`
	Tile         int    `json:"tile"`
	Streak       int    `json:"streak"`
	Answered     bool   `json:"answered"`
	LastCorrect  bool   `json:"lastCorrect"`
	LastGained   int    `json:"lastGained"`
	LastFeedback string `json:"lastFeedback,omitempty"`
}

type wireState struct {
	Code         string        `json:"code"`
	Phase        string        `json:"phase"`
	Solo         bool          `json:"solo,omitempty"`
	Round        int           `json:"round"`
	TotalRound   int           `json:"totalRounds"`
	DeadlineMS   int64         `json:"deadlineMs"`
	IntroUntilMS int64         `json:"introUntilMs,omitempty"`
	Winner       string        `json:"winner,omitempty"`
	Players      []wirePlayer  `json:"players"`
	Question     *wireQuestion `json:"question"`
	Reveal       *revealInfo   `json:"reveal,omitempty"`
	Board        Board         `json:"board"`
}

func (r *Room) publicState() map[string]any {
	r.mu.Lock()
	defer r.mu.Unlock()
	return r.stateLocked()
}

func (r *Room) stateLocked() map[string]any {
	st := wireState{
		Code:       r.Code,
		Phase:      r.phase,
		Solo:       r.solo,
		Round:      r.round,
		TotalRound: len(r.deck),
		Winner:     strings.Join(r.winners, " & "),
		Players:    make([]wirePlayer, 0, len(r.order)),
		Board:      r.board,
	}
	for _, id := range r.order {
		p := r.players[id]
		st.Players = append(st.Players, wirePlayer{
			Name: p.Name, Score: p.Score, Tile: p.Tile, Streak: p.Streak,
			Answered: p.Answered, LastCorrect: p.LastCorrect, LastGained: p.LastGained,
			LastFeedback: p.LastFeedback,
		})
	}
	if r.phase == "question" || r.phase == "grading" || r.phase == "reveal" {
		q := r.deck[r.round]
		wq := &wireQuestion{Topic: q.Topic, Depth: q.Depth, Format: q.Format, Text: q.Question,
			Seconds: r.cfg.questionSeconds(q.Format), Multi: len(correctOptionIDs(q)) > 1}
		for _, orig := range r.optionOrder {
			wq.Options = append(wq.Options, struct {
				ID   int    `json:"id"`
				Text string `json:"text"`
			}{ID: orig, Text: q.Options[orig].Text})
		}
		st.Question = wq
		st.DeadlineMS = r.deadline.UnixMilli()
		if r.phase == "question" && !r.introUntil.IsZero() {
			st.IntroUntilMS = r.introUntil.UnixMilli()
		}
		if r.phase == "reveal" {
			st.Reveal = r.reveal
		}
	}
	b, _ := json.Marshal(st)
	var m map[string]any
	json.Unmarshal(b, &m)
	return m
}

// hostView adds the correct answer and rubric so the host console can
// preview and adjudicate. Requires the host ID.
func (r *Room) hostView(hostID string) (any, error) {
	r.mu.Lock()
	defer r.mu.Unlock()
	if hostID != r.hostID {
		return nil, fmt.Errorf("not the host")
	}
	out := r.stateLocked()
	if r.phase == "question" || r.phase == "grading" || r.phase == "reveal" {
		q := r.deck[r.round]
		correctIDs := correctOptionIDs(q)
		correctTexts := make([]string, len(correctIDs))
		for i, id := range correctIDs {
			correctTexts[i] = q.Options[id].Text
		}
		out["host"] = map[string]any{
			"id":         q.ID,
			"correct":    strings.Join(correctTexts, "; "),
			"correctIds": correctIDs,
			"why":        q.Why,
			"source":     q.Source,
			"rubric":     q.Rubric,
		}
	}
	return out, nil
}

// --------------------------------------------------------------- SSE ---

func (r *Room) serveEvents(w http.ResponseWriter, req *http.Request) {
	fl, ok := w.(http.Flusher)
	if !ok {
		http.Error(w, "streaming unsupported", http.StatusInternalServerError)
		return
	}
	ch := make(chan []byte, 32)
	r.mu.Lock()
	if r.subs == nil {
		r.mu.Unlock()
		return
	}
	r.subs[ch] = struct{}{}
	// Send the current state immediately so (re)connects are seamless.
	snapshot, _ := json.Marshal(r.stateLocked())
	r.mu.Unlock()

	w.Header().Set("Content-Type", "text/event-stream")
	w.Header().Set("Cache-Control", "no-cache")
	w.Write([]byte("data: " + string(snapshot) + "\n\n"))
	fl.Flush()

	ping := time.NewTicker(15 * time.Second)
	defer ping.Stop()
	for {
		select {
		case <-req.Context().Done():
			r.mu.Lock()
			delete(r.subs, ch)
			r.mu.Unlock()
			return
		case <-ping.C:
			if _, err := w.Write([]byte(": ping\n\n")); err != nil {
				r.mu.Lock()
				delete(r.subs, ch)
				r.mu.Unlock()
				return
			}
			fl.Flush()
		case msg, ok := <-ch:
			if !ok {
				return
			}
			if _, err := w.Write([]byte("data: " + string(msg) + "\n\n")); err != nil {
				r.mu.Lock()
				delete(r.subs, ch)
				r.mu.Unlock()
				return
			}
			fl.Flush()
		}
	}
}

func (r *Room) broadcast() {
	if r.subs == nil || len(r.subs) == 0 {
		return
	}
	snapshot, _ := json.Marshal(r.stateLocked())
	for ch := range r.subs {
		select {
		case ch <- snapshot:
		default:
			// The subscriber is hopelessly behind and its buffer is
			// full. Drop it from the room and close its stream: the
			// browser's EventSource reconnects, and the connect-time
			// snapshot in serveEvents catches it up with one full
			// state — also after the room's final broadcast, which a
			// silently dropped snapshot would leave it missing until a
			// manual reload. Safe under r.mu: every send happens here,
			// and this path removes the channel before closing it, so
			// broadcast never touches it again. (Room.close is the only
			// other closer; it runs as the hub discards the room.)
			delete(r.subs, ch)
			close(ch)
		}
	}
}

// randomID returns a credential-style id from crypto/rand. Host and
// player ids are bearer tokens, so they must not come from a seedable PRNG.
func randomID(prefix string) string {
	var b [6]byte
	_, _ = cryptorand.Read(b[:]) // never fails on supported platforms
	return prefix + "-" + hex.EncodeToString(b[:])
}

// truncateUTF8 returns the longest prefix of s that fits in max bytes
// without splitting a multi-byte rune.
func truncateUTF8(s string, max int) string {
	if len(s) <= max {
		return s
	}
	n := max
	for n > 0 && !utf8.RuneStart(s[n]) {
		n--
	}
	return s[:n]
}
