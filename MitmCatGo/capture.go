package main

import (
	"bytes"
	"compress/flate"
	"compress/gzip"
	"compress/zlib"
	"encoding/base64"
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"time"
	"unicode/utf8"
)

const (
	currentSchemaVersion = 2

	maxTextCaptureBytes     = 512 * 1024 // 512 KiB for text / API / compressible bodies
	maxStaticCaptureBytes   = 256 * 1024 // 256 KiB for static front-end assets (JS / CSS)
	maxProtobufCaptureBytes = 128 * 1024 // 128 KiB for protobuf / gRPC payloads
	maxMediaCaptureBytes    = 64 * 1024  // 64 KiB for images / audio / video / fonts / binary
	maxDefaultCaptureBytes  = 128 * 1024 // 128 KiB fallback
	maxDecompressedBytes    = 1 << 20    // 1 MiB decompression bomb cap

	storeMaxItems       = 2000
	storeMaxMemoryBytes = 4 << 20  // 4 MiB hot body budget inside PacketTunnel
	storeMaxSpoolBytes  = 96 << 20 // 96 MiB bounded on-disk spill budget
	inFlightMaxBytes    = 4 << 20  // 4 MiB global concurrent in-flight body buffer budget
	defaultPageMaxBytes = 768 * 1024
	minPageMaxBytes     = 64 * 1024
	maxPageMaxBytes     = 2 << 20

	// Threshold slack: compact the append-only spool file once its physical
	// size exceeds maxSpoolBytes + this slack while live bytes stay small.
	spoolCompactSlackBytes = 32 << 20 // 32 MiB

	// largeBodyThreshold marks the boundary protecting small API/login bodies.
	largeBodyThreshold = 32 * 1024 // 32 KiB
)

const (
	bodyStateEmpty            = "empty"
	bodyStateComplete         = "complete"
	bodyStateTruncated        = "truncated"
	bodyStateEvicted          = "evicted"
	bodyStateDecompressFailed = "decompress_failed"
	bodyStateDecompressLimit  = "decompress_limit"
)

const (
	bodyEncodingText     = "text"
	bodyEncodingBase64   = "base64"
	bodyEncodingBrBase64 = "br-base64"
)

type Capture struct {
	ID               int64               `json:"id"`
	SchemaVersion    int                 `json:"schemaVersion,omitempty"`
	Time             string              `json:"time"`
	Method           string              `json:"method"`
	Scheme           string              `json:"scheme"`
	Host             string              `json:"host"`
	Path             string              `json:"path"`
	HTTPVersion      string              `json:"httpVersion,omitempty"`
	Status           int                 `json:"status"`
	StatusText       string              `json:"statusText,omitempty"`
	DurationMS       int64               `json:"durationMs"`
	WaitMS           *int64              `json:"waitMs,omitempty"`
	ReqSize          int64               `json:"reqSize"`
	RespSize         int64               `json:"respSize"`
	RespDecodedSize  *int64              `json:"respDecodedSize,omitempty"`
	ReqHeaders       map[string][]string `json:"reqHeaders"`
	RespHeaders      map[string][]string `json:"respHeaders"`
	ReqPreview       string              `json:"reqPreview"`
	RespPreview      string              `json:"respPreview"`
	ReqBodyBase64    string              `json:"reqBodyBase64,omitempty"`
	RespBodyBase64   string              `json:"respBodyBase64,omitempty"`
	ReqBodyEncoding  string              `json:"reqBodyEncoding,omitempty"`
	RespBodyEncoding string              `json:"respBodyEncoding,omitempty"`
	ReqBodyState     string              `json:"reqBodyState,omitempty"`
	RespBodyState    string              `json:"respBodyState,omitempty"`
	Error            string              `json:"error,omitempty"`
}

type CapturePageResponse struct {
	Epoch     int64     `json:"epoch"`
	Items     []Capture `json:"items"`
	NextAfter int64     `json:"nextAfter"`
	HasMore   bool      `json:"hasMore"`
	Dropped   int64     `json:"dropped"`
}

type capturedBody struct {
	data        []byte
	isText      bool
	encoding    string
	state       string
	decodedSize *int64
	isMedia     bool
	isStatic    bool   // static front-end asset (JS / CSS)
	mime        string // normalized MIME type, used for classification
}

// bodyLoc points at a body that has been spilled to the on-disk spool file.
type bodyLoc struct {
	offset int64
	length int
}

type storedCapture struct {
	meta         Capture
	reqData      []byte
	reqIsText    bool
	respData     []byte
	respIsText   bool
	respIsMedia  bool
	respIsStatic bool
	reqLoc       *bodyLoc // non-nil when the request body lives in the spool file
	respLoc      *bodyLoc // non-nil when the response body lives in the spool file
	synced       bool     // already delivered to the app (ID <= afterID cursor)
	metaBytes    int
	bodyBytes    int // live in-memory body bytes only (excludes spilled bodies)
}

func (e *storedCapture) totalBytes() int {
	return e.metaBytes + e.bodyBytes
}

func (e *storedCapture) reqBodyLen() int {
	if e.reqLoc != nil {
		return e.reqLoc.length
	}
	return len(e.reqData)
}

func (e *storedCapture) respBodyLen() int {
	if e.respLoc != nil {
		return e.respLoc.length
	}
	return len(e.respData)
}

func (e *storedCapture) hasReqBody() bool  { return len(e.reqData) > 0 || e.reqLoc != nil }
func (e *storedCapture) hasRespBody() bool { return len(e.respData) > 0 || e.respLoc != nil }

func (e *storedCapture) estimatedSerializedBytes() int {
	reqBytes := e.reqBodyLen()
	if !e.reqIsText {
		reqBytes = base64.StdEncoding.EncodedLen(reqBytes)
	}
	respBytes := e.respBodyLen()
	if !e.respIsText {
		respBytes = base64.StdEncoding.EncodedLen(respBytes)
	}
	return e.metaBytes + reqBytes + respBytes + 256
}

type captureStore struct {
	mu         sync.Mutex
	items      []storedCapture
	next       int64
	epoch      int64
	dropped    int64
	maxItems   int
	maxBytes   int
	totalBytes int

	// Bounded on-disk spill (spool). Guarded by mu.
	spoolDir          string
	spoolFile         *os.File
	spoolPath         string
	spoolOffset       int64 // current append position == physical file size
	spoolBytes        int   // live logical bytes referenced on disk (budget counter)
	maxSpoolBytes     int
	spoolCompactSlack int64
}

func nextEpoch(prev int64) int64 {
	now := time.Now().UTC().UnixMicro()
	if now <= prev {
		return prev + 1
	}
	return now
}

func newCaptureStore(maxItems, maxBytes int) *captureStore {
	return &captureStore{
		epoch:             nextEpoch(0),
		maxItems:          maxItems,
		maxBytes:          maxBytes,
		maxSpoolBytes:     storeMaxSpoolBytes,
		spoolCompactSlack: spoolCompactSlackBytes,
	}
}

// materialize rebuilds a Capture, reading spilled bodies back from disk on demand.
// Temporary slices are released with the returned value and never cached in RAM.
func (s *captureStore) materialize(e *storedCapture) Capture {
	c := e.meta

	reqData := e.reqData
	if e.reqLoc != nil {
		if buf, ok := s.readSpoolLocked(e.reqLoc); ok {
			reqData = buf
		} else {
			c.ReqBodyEncoding = ""
			c.ReqBodyState = bodyStateEvicted
			reqData = nil
		}
	}
	if len(reqData) > 0 {
		if e.reqIsText {
			c.ReqPreview = string(reqData)
		} else {
			c.ReqBodyBase64 = base64.StdEncoding.EncodeToString(reqData)
		}
	}

	respData := e.respData
	if e.respLoc != nil {
		if buf, ok := s.readSpoolLocked(e.respLoc); ok {
			respData = buf
		} else {
			c.RespBodyEncoding = ""
			c.RespBodyState = bodyStateEvicted
			respData = nil
		}
	}
	if len(respData) > 0 {
		if e.respIsText {
			c.RespPreview = string(respData)
		} else {
			c.RespBodyBase64 = base64.StdEncoding.EncodeToString(respData)
		}
	}
	return c
}

func estimateMetaBytes(c *Capture) int {
	n := 256 + len(c.Time) + len(c.Method) + len(c.Scheme) + len(c.Host) + len(c.Path) +
		len(c.HTTPVersion) + len(c.StatusText) + len(c.Error)
	for k, vv := range c.ReqHeaders {
		n += len(k) + 16
		for _, v := range vv {
			n += len(v) + 8
		}
	}
	for k, vv := range c.RespHeaders {
		n += len(k) + 16
		for _, v := range vv {
			n += len(v) + 8
		}
	}
	return n
}

func (s *captureStore) add(c Capture) {
	var reqBody, respBody capturedBody
	if c.ReqPreview != "" {
		raw := []byte(c.ReqPreview)
		reqBody = capturedBody{
			data:     raw,
			isText:   true,
			encoding: bodyEncodingText,
			state:    defaultBodyState(c.ReqBodyState, c.ReqSize, len(raw)),
		}
		c.ReqPreview = ""
	}
	if c.RespPreview != "" {
		raw := []byte(c.RespPreview)
		respBody = capturedBody{
			data:     raw,
			isText:   true,
			encoding: bodyEncodingText,
			state:    defaultBodyState(c.RespBodyState, c.RespSize, len(raw)),
		}
		c.RespPreview = ""
	}
	s.addWithBodies(c, reqBody, respBody)
}

func defaultBodyState(explicit string, total int64, captured int) string {
	if explicit != "" {
		return explicit
	}
	if total == 0 && captured == 0 {
		return bodyStateEmpty
	}
	if int64(captured) < total {
		return bodyStateTruncated
	}
	return bodyStateComplete
}

func (s *captureStore) addWithBodies(c Capture, reqBody, respBody capturedBody) {
	s.mu.Lock()
	defer s.mu.Unlock()

	s.next++
	c.ID = s.next
	if c.SchemaVersion == 0 {
		c.SchemaVersion = currentSchemaVersion
	}
	if c.Time == "" {
		c.Time = formatCaptureTime(time.Now())
	}
	if c.ReqHeaders == nil {
		c.ReqHeaders = map[string][]string{}
	}
	if c.RespHeaders == nil {
		c.RespHeaders = map[string][]string{}
	}

	c.ReqPreview = ""
	c.RespPreview = ""
	c.ReqBodyBase64 = ""
	c.RespBodyBase64 = ""
	c.ReqBodyEncoding = reqBody.encoding
	c.RespBodyEncoding = respBody.encoding
	c.ReqBodyState = reqBody.state
	c.RespBodyState = respBody.state
	if respBody.decodedSize != nil {
		c.RespDecodedSize = respBody.decodedSize
	}

	entry := storedCapture{
		meta:         c,
		reqData:      reqBody.data,
		reqIsText:    reqBody.isText,
		respData:     respBody.data,
		respIsText:   respBody.isText,
		respIsMedia:  respBody.isMedia,
		respIsStatic: classifyRespStatic(c.Method, respBody),
		metaBytes:    estimateMetaBytes(&c),
		bodyBytes:    cap(reqBody.data) + cap(respBody.data),
	}

	s.items = append(s.items, entry)
	s.totalBytes += entry.totalBytes()
	s.enforceBudgetLocked()
}

// classifyRespStatic decides whether a response body should be treated as a
// low-value static front-end asset for eviction. Business write methods
// (POST/PUT/PATCH/DELETE) are never classified as static.
func classifyRespStatic(method string, respBody capturedBody) bool {
	switch strings.ToUpper(strings.TrimSpace(method)) {
	case http.MethodPost, http.MethodPut, http.MethodPatch, http.MethodDelete:
		return false
	}
	if respBody.isStatic {
		return true
	}
	// A large (> 64 KiB) GET text payload that is not a JSON API response is
	// treated as a bulky page/static resource rather than business data.
	if strings.EqualFold(strings.TrimSpace(method), http.MethodGet) &&
		respBody.isText && len(respBody.data) > 64*1024 &&
		!strings.Contains(respBody.mime, "json") {
		return true
	}
	return false
}

func (s *captureStore) enforceBudgetLocked() {
	if s.maxItems > 0 && len(s.items) > s.maxItems {
		excess := len(s.items) - s.maxItems
		for i := 0; i < excess; i++ {
			s.accountDropLocked(&s.items[i])
		}
		s.dropped += int64(excess)
		trimmed := make([]storedCapture, s.maxItems)
		copy(trimmed, s.items[excess:])
		s.items = trimmed
	}

	// First relieve RAM pressure losslessly by spilling oldest/synced bodies to
	// the bounded spool file. Only fall back to true eviction when spilling is
	// unavailable/exhausted, or the spool budget itself is exceeded.
	if s.overMemoryLocked() && s.spoolFile != nil {
		s.spillToSpoolLocked()
	}

	if s.needsEvictionLocked() {
		s.evictWithPriorityLocked()
	}

	// If metadata alone still exceeds the RAM budget, drop oldest whole entries.
	dropCount := 0
	for dropCount < len(s.items)-1 && s.overMemoryLocked() {
		s.accountDropLocked(&s.items[dropCount])
		dropCount++
	}
	if dropCount > 0 {
		s.dropped += int64(dropCount)
		remaining := make([]storedCapture, len(s.items)-dropCount)
		copy(remaining, s.items[dropCount:])
		s.items = remaining
	}

	if s.totalBytes < 0 {
		s.totalBytes = 0
	}
	if s.spoolBytes < 0 {
		s.spoolBytes = 0
	}

	s.maybeCompactSpoolLocked()
}

func (s *captureStore) overMemoryLocked() bool {
	return s.maxBytes > 0 && s.totalBytes > s.maxBytes
}

func (s *captureStore) overSpoolLocked() bool {
	return s.maxSpoolBytes > 0 && s.spoolBytes > s.maxSpoolBytes
}

func (s *captureStore) needsEvictionLocked() bool {
	return s.overMemoryLocked() || s.overSpoolLocked()
}

// accountDropLocked decrements all budget counters for an entry about to be
// removed entirely (does not touch the physical spool file; the append-only
// file is reclaimed by compaction / reopen).
func (s *captureStore) accountDropLocked(e *storedCapture) {
	s.totalBytes -= e.totalBytes()
	if e.reqLoc != nil {
		s.spoolBytes -= e.reqLoc.length
	}
	if e.respLoc != nil {
		s.spoolBytes -= e.respLoc.length
	}
}

// spillToSpoolLocked moves in-memory bodies to the spool file, synced bodies
// first (to immediately free RAM for unsynced new traffic), then oldest-first.
func (s *captureStore) spillToSpoolLocked() {
	for _, syncedOnly := range []bool{true, false} {
		for i := 0; i < len(s.items) && s.overMemoryLocked(); i++ {
			e := &s.items[i]
			if syncedOnly && !e.synced {
				continue
			}
			if len(e.respData) > 0 {
				if !s.spillBodyLocked(i, false) {
					return // spool full or write failed: degrade to eviction
				}
			}
			if s.overMemoryLocked() && len(e.reqData) > 0 {
				if !s.spillBodyLocked(i, true) {
					return
				}
			}
		}
	}
}

// spillBodyLocked appends one in-memory body to the spool file and frees its
// RAM. When the spool is near maxSpoolBytes, it first reclaims space from
// lowest-priority spooled bodies (media -> static JS/CSS -> large -> small)
// so fresh in-RAM API bodies are never evicted while ancient media stays on disk.
func (s *captureStore) spillBodyLocked(idx int, isReq bool) bool {
	e := &s.items[idx]
	var data []byte
	if isReq {
		data = e.reqData
	} else {
		data = e.respData
	}
	length := len(data)
	if length == 0 {
		return true
	}
	if s.maxSpoolBytes > 0 && s.spoolBytes+length > s.maxSpoolBytes {
		s.evictSpoolForSpaceLocked(length, idx)
		if s.spoolBytes+length > s.maxSpoolBytes {
			return false
		}
	}
	off, err := s.appendSpoolLocked(data)
	if err != nil {
		return false
	}
	freed := cap(data)
	loc := &bodyLoc{offset: off, length: length}
	if isReq {
		e.reqData = nil
		e.reqLoc = loc
	} else {
		e.respData = nil
		e.respLoc = loc
	}
	e.bodyBytes -= freed
	s.totalBytes -= freed
	s.spoolBytes += length
	return true
}

// evictSpoolForSpaceLocked frees at least `needed` logical bytes from on-disk
// spooled bodies in strict 4-tier priority order, never touching `protectedIdx`
// or the newest entry.
func (s *captureStore) evictSpoolForSpaceLocked(needed int, protectedIdx int) {
	if s.maxSpoolBytes <= 0 || needed <= 0 || needed > s.maxSpoolBytes {
		return
	}
	lastIdx := len(s.items) - 1
	tiers := []func(e *storedCapture) bool{
		func(e *storedCapture) bool { return e.respIsMedia || !e.respIsText },       // 1: media / binary
		func(e *storedCapture) bool { return e.respIsStatic },                       // 2: static JS / CSS
		func(e *storedCapture) bool { return e.respBodyLen() > largeBodyThreshold }, // 3: large bodies
		func(e *storedCapture) bool { return true },                                 // 4: remaining small bodies
	}
	for _, match := range tiers {
		for _, syncedOnly := range []bool{true, false} {
			for i := 0; i < len(s.items) && s.spoolBytes+needed > s.maxSpoolBytes; i++ {
				if i == lastIdx || i == protectedIdx {
					continue
				}
				e := &s.items[i]
				if syncedOnly && !e.synced {
					continue
				}
				if e.respLoc != nil && match(e) {
					s.evictRespBodyLocked(i)
				}
			}
		}
	}
	for _, syncedOnly := range []bool{true, false} {
		for i := 0; i < len(s.items) && s.spoolBytes+needed > s.maxSpoolBytes; i++ {
			if i == lastIdx || i == protectedIdx {
				continue
			}
			e := &s.items[i]
			if syncedOnly && !e.synced {
				continue
			}
			if e.reqLoc != nil {
				s.evictReqBodyLocked(i)
			}
		}
	}
}

// evictWithPriorityLocked permanently drops bodies in a strict 4-tier order,
// oldest/synced first within each tier, never touching the newest entry.
// Request bodies (business payloads) are only released as a last resort.
func (s *captureStore) evictWithPriorityLocked() {
	lastIdx := len(s.items) - 1
	tiers := []func(e *storedCapture) bool{
		func(e *storedCapture) bool { return e.respIsMedia || !e.respIsText },       // 1: media / binary
		func(e *storedCapture) bool { return e.respIsStatic },                       // 2: static JS / CSS
		func(e *storedCapture) bool { return e.respBodyLen() > largeBodyThreshold }, // 3: large bodies
		func(e *storedCapture) bool { return true },                                 // 4: remaining small bodies
	}
	for _, match := range tiers {
		for _, syncedOnly := range []bool{true, false} {
			for i := 0; i < len(s.items) && s.needsEvictionLocked(); i++ {
				if i == lastIdx {
					continue
				}
				e := &s.items[i]
				if syncedOnly && !e.synced {
					continue
				}
				if !match(e) {
					continue
				}
				if e.hasRespBody() && s.bodyHelpsBudgetLocked(e.respLoc != nil) {
					s.evictRespBodyLocked(i)
				}
			}
		}
	}

	// Last resort: release request bodies (oldest first, never the newest).
	for _, syncedOnly := range []bool{true, false} {
		for i := 0; i < len(s.items) && s.needsEvictionLocked(); i++ {
			if i == lastIdx {
				continue
			}
			e := &s.items[i]
			if syncedOnly && !e.synced {
				continue
			}
			if e.hasReqBody() && s.bodyHelpsBudgetLocked(e.reqLoc != nil) {
				s.evictReqBodyLocked(i)
			}
		}
	}
}

// bodyHelpsBudgetLocked reports whether evicting a body stored at the given
// location would relieve a currently-exceeded budget, avoiding needless loss.
func (s *captureStore) bodyHelpsBudgetLocked(spooled bool) bool {
	if spooled {
		return s.overSpoolLocked()
	}
	return s.overMemoryLocked()
}

func (s *captureStore) evictRespBodyLocked(idx int) {
	e := &s.items[idx]
	if e.respLoc != nil {
		s.spoolBytes -= e.respLoc.length
		e.respLoc = nil
	} else {
		freed := cap(e.respData)
		e.bodyBytes -= freed
		s.totalBytes -= freed
		e.respData = nil
	}
	e.respIsText = false
	e.meta.RespBodyEncoding = ""
	e.meta.RespBodyState = bodyStateEvicted
}

func (s *captureStore) evictReqBodyLocked(idx int) {
	e := &s.items[idx]
	if e.reqLoc != nil {
		s.spoolBytes -= e.reqLoc.length
		e.reqLoc = nil
	} else {
		freed := cap(e.reqData)
		e.bodyBytes -= freed
		s.totalBytes -= freed
		e.reqData = nil
	}
	e.reqIsText = false
	e.meta.ReqBodyEncoding = ""
	e.meta.ReqBodyState = bodyStateEvicted
}

// --- Disk spool file management (all helpers require s.mu held) ---

func (s *captureStore) appendSpoolLocked(data []byte) (int64, error) {
	if s.spoolFile == nil {
		return 0, errors.New("spool file not open")
	}
	off := s.spoolOffset
	n, err := s.spoolFile.Write(data)
	if err != nil {
		// Rewind the write position so the partial/garbage tail is overwritten
		// by the next append and our offset bookkeeping stays consistent.
		_, _ = s.spoolFile.Seek(s.spoolOffset, io.SeekStart)
		return 0, err
	}
	s.spoolOffset += int64(n)
	return off, nil
}

func (s *captureStore) readSpoolLocked(loc *bodyLoc) ([]byte, bool) {
	if s.spoolFile == nil || loc == nil || loc.length <= 0 {
		return nil, false
	}
	buf := make([]byte, loc.length)
	n, err := s.spoolFile.ReadAt(buf, loc.offset)
	if err != nil || n != loc.length {
		return nil, false
	}
	return buf, true
}

func (s *captureStore) openSpoolLocked() {
	if s.spoolDir == "" {
		return
	}
	f, err := os.CreateTemp(s.spoolDir, "mitmcat-spool-*.bin")
	if err != nil {
		s.spoolFile = nil
		s.spoolPath = ""
		return
	}
	s.spoolFile = f
	s.spoolPath = f.Name()
	s.spoolOffset = 0
	s.spoolBytes = 0
}

func (s *captureStore) closeSpoolLocked() {
	if s.spoolFile != nil {
		name := s.spoolPath
		_ = s.spoolFile.Close()
		if name != "" {
			_ = os.Remove(name)
		}
	}
	s.spoolFile = nil
	s.spoolPath = ""
	s.spoolOffset = 0
	s.spoolBytes = 0
}

// maybeCompactSpoolLocked rebuilds the append-only spool file once it has grown
// well beyond the budget while only a small fraction of it is still live.
func (s *captureStore) maybeCompactSpoolLocked() {
	if s.spoolFile == nil || s.spoolDir == "" {
		return
	}
	if s.spoolOffset <= int64(s.maxSpoolBytes)+s.spoolCompactSlack {
		return
	}
	if int64(s.spoolBytes)*2 >= s.spoolOffset {
		return
	}
	s.compactSpoolLocked()
}

func (s *captureStore) compactSpoolLocked() {
	newF, err := os.CreateTemp(s.spoolDir, "mitmcat-spool-*.bin")
	if err != nil {
		return
	}
	type relocation struct {
		loc    *bodyLoc
		newOff int64
	}
	var relocs []relocation
	var off int64
	ok := true
	for i := range s.items {
		for _, isReq := range []bool{true, false} {
			var loc *bodyLoc
			if isReq {
				loc = s.items[i].reqLoc
			} else {
				loc = s.items[i].respLoc
			}
			if loc == nil {
				continue
			}
			buf, read := s.readSpoolLocked(loc)
			if !read {
				ok = false
				break
			}
			n, werr := newF.Write(buf)
			if werr != nil {
				ok = false
				break
			}
			relocs = append(relocs, relocation{loc: loc, newOff: off})
			off += int64(n)
		}
		if !ok {
			break
		}
	}
	if !ok {
		_ = newF.Close()
		_ = os.Remove(newF.Name())
		return
	}
	for _, r := range relocs {
		r.loc.offset = r.newOff
	}
	oldName := s.spoolPath
	_ = s.spoolFile.Close()
	if oldName != "" {
		_ = os.Remove(oldName)
	}
	s.spoolFile = newF
	s.spoolPath = newF.Name()
	s.spoolOffset = off
}

// setSpoolDir enables the bounded disk spill in dir, clearing any stale spool
// files left behind by a previous run and opening a fresh epoch file.
func (s *captureStore) setSpoolDir(dir string) {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.closeSpoolLocked()
	s.spoolDir = dir
	cleanupSpoolDir(dir)
	s.openSpoolLocked()
}

// closeSpool closes and removes the active spool file without reopening it
// (used on proxy stop).
func (s *captureStore) closeSpool() {
	s.mu.Lock()
	s.closeSpoolLocked()
	s.mu.Unlock()
}

func cleanupSpoolDir(dir string) {
	if dir == "" {
		return
	}
	matches, err := filepath.Glob(filepath.Join(dir, "mitmcat-spool-*.bin"))
	if err != nil {
		return
	}
	for _, m := range matches {
		_ = os.Remove(m)
	}
}

func (s *captureStore) snapshot() []Capture {
	return s.snapshotSince(0)
}

func (s *captureStore) snapshotSince(afterID int64) []Capture {
	s.mu.Lock()
	defer s.mu.Unlock()
	if len(s.items) == 0 || s.next <= afterID {
		return []Capture{}
	}
	out := make([]Capture, 0, len(s.items))
	for i := len(s.items) - 1; i >= 0; i-- {
		if s.items[i].meta.ID <= afterID {
			break
		}
		out = append(out, s.materialize(&s.items[i]))
	}
	return out
}

func (s *captureStore) snapshotPage(reqEpoch, afterID int64, maxBytes int) CapturePageResponse {
	if maxBytes <= 0 {
		maxBytes = defaultPageMaxBytes
	} else if maxBytes < minPageMaxBytes {
		maxBytes = minPageMaxBytes
	} else if maxBytes > maxPageMaxBytes {
		maxBytes = maxPageMaxBytes
	}

	s.mu.Lock()
	defer s.mu.Unlock()

	if reqEpoch != 0 && reqEpoch != s.epoch {
		afterID = 0
	}

	// Entries at or below the delivered cursor are already synced to the app;
	// flag them so RAM pressure spills them to disk ahead of unsynced traffic.
	if reqEpoch == s.epoch && afterID > 0 {
		for i := range s.items {
			if s.items[i].meta.ID > afterID {
				break
			}
			s.items[i].synced = true
		}
	}

	resp := CapturePageResponse{
		Epoch:     s.epoch,
		Items:     []Capture{},
		NextAfter: afterID,
		HasMore:   false,
		Dropped:   s.dropped,
	}

	if len(s.items) == 0 || s.next <= afterID {
		return resp
	}

	// Find first item with ID > afterID (items are stored in ascending ID order).
	start := len(s.items)
	for i := range s.items {
		if s.items[i].meta.ID > afterID {
			start = i
			break
		}
	}
	if start >= len(s.items) {
		return resp
	}

	used := 128
	lastID := afterID
	idx := start
	for idx < len(s.items) {
		est := s.items[idx].estimatedSerializedBytes()
		if len(resp.Items) > 0 && used+est > maxBytes {
			break
		}
		resp.Items = append(resp.Items, s.materialize(&s.items[idx]))
		used += est
		lastID = s.items[idx].meta.ID
		idx++
	}

	resp.NextAfter = lastID
	resp.HasMore = idx < len(s.items)
	return resp
}

func (s *captureStore) clear() {
	s.mu.Lock()
	s.resetStateLocked()
	s.mu.Unlock()
}

func (s *captureStore) resetEpoch() {
	s.mu.Lock()
	s.resetStateLocked()
	s.mu.Unlock()
}

func (s *captureStore) resetStateLocked() {
	s.items = nil
	s.next = 0
	s.dropped = 0
	s.totalBytes = 0
	s.epoch = nextEpoch(s.epoch)
	// Discard the current spool file and start a fresh one so stale on-disk
	// bodies never leak into the new epoch nor occupy phone temp space.
	s.closeSpoolLocked()
	s.openSpoolLocked()
}

var captures = newCaptureStore(storeMaxItems, storeMaxMemoryBytes)

func marshalJSONNoEscape(v any) ([]byte, error) {
	var buf bytes.Buffer
	enc := json.NewEncoder(&buf)
	enc.SetEscapeHTML(false)
	if err := enc.Encode(v); err != nil {
		return nil, err
	}
	b := buf.Bytes()
	if len(b) > 0 && b[len(b)-1] == '\n' {
		b = b[:len(b)-1]
	}
	return b, nil
}

func capturesJSON() string {
	return capturesSinceJSON(0)
}

func capturesSinceJSON(afterID int64) string {
	items := captures.snapshotSince(afterID)
	if len(items) == 0 {
		return "[]"
	}
	data, err := marshalJSONNoEscape(items)
	if err != nil {
		return "[]"
	}
	return string(data)
}

func capturesPageJSONBytes(epoch, afterID int64, maxBytes int) []byte {
	page := captures.snapshotPage(epoch, afterID, maxBytes)
	data, err := marshalJSONNoEscape(page)
	if err != nil {
		return []byte(`{"epoch":0,"items":[],"nextAfter":0,"hasMore":false,"dropped":0}`)
	}
	return data
}

func formatCaptureTime(t time.Time) string {
	return t.UTC().Format("2006-01-02T15:04:05.000Z")
}

// Global concurrent in-flight byte budget to prevent burst requests from blowing
// PacketTunnel's ~50 MiB Jetsam limit before bodies are committed to captureStore.
type byteBudget struct {
	mu    sync.Mutex
	used  int64
	limit int64
}

func newByteBudget(limit int64) *byteBudget {
	return &byteBudget{limit: limit}
}

func (b *byteBudget) reserve(want int64) int64 {
	if b == nil || want <= 0 {
		return want
	}
	b.mu.Lock()
	defer b.mu.Unlock()
	avail := b.limit - b.used
	if avail <= 0 {
		return 0
	}
	if want > avail {
		want = avail
	}
	b.used += want
	return want
}

func (b *byteBudget) release(n int64) {
	if b == nil || n <= 0 {
		return
	}
	b.mu.Lock()
	b.used -= n
	if b.used < 0 {
		b.used = 0
	}
	b.mu.Unlock()
}

var inFlightBudget = newByteBudget(inFlightMaxBytes)

type limitedBuffer struct {
	mu        sync.Mutex
	buf       []byte
	limit     int
	total     int64
	truncated bool
	budget    *byteBudget
	reserved  int64
}

func newLimitedBuffer(limit int, budget *byteBudget) *limitedBuffer {
	return &limitedBuffer{
		limit:  limit,
		budget: budget,
	}
}

func (b *limitedBuffer) Write(p []byte) (int, error) {
	b.mu.Lock()
	defer b.mu.Unlock()
	b.total += int64(len(p))
	if len(p) == 0 {
		return 0, nil
	}
	if len(b.buf) >= b.limit {
		b.truncated = true
		return len(p), nil
	}
	remain := b.limit - len(b.buf)
	toCopy := len(p)
	if toCopy > remain {
		toCopy = remain
		b.truncated = true
	}
	if b.budget != nil {
		granted := int(b.budget.reserve(int64(toCopy)))
		if granted < toCopy {
			b.truncated = true
		}
		toCopy = granted
		b.reserved += int64(granted)
	}
	if toCopy > 0 {
		b.buf = append(b.buf, p[:toCopy]...)
	}
	return len(p), nil
}

func (b *limitedBuffer) snapshot() (data []byte, total int64, truncated bool) {
	b.mu.Lock()
	defer b.mu.Unlock()
	if len(b.buf) > 0 {
		data = make([]byte, len(b.buf))
		copy(data, b.buf)
	}
	return data, b.total, b.truncated || b.total > int64(len(b.buf))
}

func (b *limitedBuffer) release() {
	b.mu.Lock()
	n := b.reserved
	b.reserved = 0
	b.buf = nil
	b.mu.Unlock()
	if b.budget != nil && n > 0 {
		b.budget.release(n)
	}
}

// Content classification and body preparation.

func mimeTypeFromHeaders(h http.Header) string {
	ct := strings.ToLower(strings.TrimSpace(h.Get("Content-Type")))
	if idx := strings.IndexByte(ct, ';'); idx >= 0 {
		ct = strings.TrimSpace(ct[:idx])
	}
	return ct
}

func isMediaMIME(mime string) bool {
	if mime == "" {
		return false
	}
	if strings.HasPrefix(mime, "image/") {
		return mime != "image/svg+xml"
	}
	return strings.HasPrefix(mime, "video/") ||
		strings.HasPrefix(mime, "audio/") ||
		strings.HasPrefix(mime, "font/") ||
		strings.HasPrefix(mime, "application/font-") ||
		strings.HasPrefix(mime, "application/x-font-") ||
		mime == "application/vnd.ms-fontobject" ||
		mime == "application/octet-stream" ||
		mime == "application/pdf" ||
		mime == "application/zip" ||
		mime == "application/wasm"
}

func isTextLikeMIME(mime string) bool {
	if mime == "" {
		return true
	}
	if mime == "image/svg+xml" {
		return true
	}
	if strings.HasPrefix(mime, "text/") {
		return true
	}
	return strings.Contains(mime, "json") ||
		strings.Contains(mime, "xml") ||
		strings.Contains(mime, "javascript") ||
		strings.Contains(mime, "ecmascript") ||
		strings.Contains(mime, "x-www-form-urlencoded") ||
		strings.Contains(mime, "graphql") ||
		strings.Contains(mime, "csv") ||
		strings.Contains(mime, "yaml")
}

func isStaticAssetMIME(mime string) bool {
	if mime == "" {
		return false
	}
	return mime == "text/css" ||
		strings.Contains(mime, "javascript") ||
		strings.Contains(mime, "ecmascript")
}

func captureLimitForHeaders(h http.Header) int {
	mime := mimeTypeFromHeaders(h)
	if isStaticAssetMIME(mime) {
		return maxStaticCaptureBytes
	}
	if isTextLikeMIME(mime) {
		return maxTextCaptureBytes
	}
	if strings.Contains(mime, "protobuf") || strings.Contains(mime, "grpc") {
		return maxProtobufCaptureBytes
	}
	if isMediaMIME(mime) {
		return maxMediaCaptureBytes
	}
	return maxDefaultCaptureBytes
}

func parseContentEncodings(h http.Header) []string {
	var out []string
	for _, raw := range h.Values("Content-Encoding") {
		for _, part := range strings.Split(raw, ",") {
			enc := strings.ToLower(strings.TrimSpace(part))
			if enc == "" || enc == "identity" {
				continue
			}
			out = append(out, enc)
		}
	}
	return out
}

func buildCapturedBody(raw []byte, totalWire int64, wireTruncated bool, headers http.Header) capturedBody {
	res := buildCapturedBodyRaw(raw, totalWire, wireTruncated, headers)
	mime := mimeTypeFromHeaders(headers)
	res.mime = mime
	res.isStatic = isStaticAssetMIME(mime)
	return res
}

func buildCapturedBodyRaw(raw []byte, totalWire int64, wireTruncated bool, headers http.Header) capturedBody {
	mime := mimeTypeFromHeaders(headers)
	media := isMediaMIME(mime)

	if totalWire == 0 && len(raw) == 0 {
		return capturedBody{
			state:   bodyStateEmpty,
			isMedia: media,
		}
	}
	if len(raw) == 0 {
		return capturedBody{
			state:   bodyStateTruncated,
			isMedia: media,
		}
	}

	encodings := parseContentEncodings(headers)
	if len(encodings) > 0 {
		decoded, remainingEnc, decState := decompressLayers(raw, encodings, wireTruncated)
		if decState == bodyStateDecompressFailed {
			return capturedBody{
				data:     shrinkCopy(raw),
				isText:   false,
				encoding: bodyEncodingBase64,
				state:    bodyStateDecompressFailed,
				isMedia:  media,
			}
		}

		// If the remaining inner encoding is Brotli, pass raw Brotli bytes to Swift
		// so Apple's native Compression framework (COMPRESSION_BROTLI) decodes it.
		if len(remainingEnc) == 1 && remainingEnc[0] == "br" {
			st := bodyStateComplete
			if wireTruncated || decState == bodyStateTruncated {
				st = bodyStateTruncated
			} else if decState == bodyStateDecompressLimit {
				st = bodyStateDecompressLimit
			}
			return capturedBody{
				data:     shrinkCopy(decoded),
				isText:   false,
				encoding: bodyEncodingBrBase64,
				state:    st,
				isMedia:  media,
			}
		}

		if len(remainingEnc) > 0 {
			st := bodyStateComplete
			if wireTruncated || decState == bodyStateTruncated {
				st = bodyStateTruncated
			} else if decState == bodyStateDecompressLimit {
				st = bodyStateDecompressLimit
			}
			return capturedBody{
				data:     shrinkCopy(decoded),
				isText:   false,
				encoding: bodyEncodingBase64,
				state:    st,
				isMedia:  media,
			}
		}

		// Fully decompressed in Go.
		decLen := int64(len(decoded))
		st := decState
		if st == "" {
			if wireTruncated {
				st = bodyStateTruncated
			} else {
				st = bodyStateComplete
			}
		}
		res := encodeBodyBytes(decoded, st != bodyStateComplete, media, mime)
		res.state = st
		res.decodedSize = &decLen
		return res
	}

	st := bodyStateComplete
	if wireTruncated {
		st = bodyStateTruncated
	}
	res := encodeBodyBytes(raw, wireTruncated, media, mime)
	res.state = st
	return res
}

func decompressLayers(raw []byte, encodings []string, wireTruncated bool) (data []byte, remaining []string, state string) {
	cur := raw
	state = bodyStateComplete
	if wireTruncated {
		state = bodyStateTruncated
	}

	// Per RFC 9110 §8.4, Content-Encoding is applied in listed order, so decode in reverse.
	for i := len(encodings) - 1; i >= 0; i-- {
		enc := encodings[i]
		switch enc {
		case "gzip", "x-gzip":
			out, st := decompressGzip(cur, wireTruncated)
			if st == bodyStateDecompressFailed {
				return raw, encodings, bodyStateDecompressFailed
			}
			cur = out
			if st == bodyStateDecompressLimit {
				state = bodyStateDecompressLimit
			} else if st == bodyStateTruncated && state == bodyStateComplete {
				state = bodyStateTruncated
			}
		case "deflate":
			out, st := decompressDeflate(cur, wireTruncated)
			if st == bodyStateDecompressFailed {
				return raw, encodings, bodyStateDecompressFailed
			}
			cur = out
			if st == bodyStateDecompressLimit {
				state = bodyStateDecompressLimit
			} else if st == bodyStateTruncated && state == bodyStateComplete {
				state = bodyStateTruncated
			}
		default:
			// Stop here and return remaining inner encodings (e.g. "br" or "zstd").
			return cur, encodings[:i+1], state
		}
	}
	return cur, nil, state
}

func readLimitedDecompressed(r io.Reader, wireTruncated bool) ([]byte, string) {
	out, err := io.ReadAll(io.LimitReader(r, maxDecompressedBytes+1))
	if len(out) > maxDecompressedBytes {
		return out[:maxDecompressedBytes], bodyStateDecompressLimit
	}
	if err != nil {
		if len(out) > 0 && (wireTruncated || errors.Is(err, io.ErrUnexpectedEOF)) {
			return out, bodyStateTruncated
		}
		return nil, bodyStateDecompressFailed
	}
	if wireTruncated {
		return out, bodyStateTruncated
	}
	return out, bodyStateComplete
}

func decompressGzip(raw []byte, wireTruncated bool) ([]byte, string) {
	gr, err := gzip.NewReader(bytes.NewReader(raw))
	if err != nil {
		return nil, bodyStateDecompressFailed
	}
	defer gr.Close()
	return readLimitedDecompressed(gr, wireTruncated)
}

func decompressDeflate(raw []byte, wireTruncated bool) ([]byte, string) {
	if zr, err := zlib.NewReader(bytes.NewReader(raw)); err == nil {
		defer zr.Close()
		out, st := readLimitedDecompressed(zr, wireTruncated)
		if st != bodyStateDecompressFailed {
			return out, st
		}
	}
	fr := flate.NewReader(bytes.NewReader(raw))
	defer fr.Close()
	return readLimitedDecompressed(fr, wireTruncated)
}

func encodeBodyBytes(data []byte, truncated bool, media bool, mime string) capturedBody {
	if !media && bytes.IndexByte(data, 0) < 0 {
		candidate := data
		if truncated {
			candidate = trimIncompleteTrailingUTF8(candidate)
		}
		if utf8.Valid(candidate) {
			return capturedBody{
				data:     shrinkCopy(candidate),
				isText:   true,
				encoding: bodyEncodingText,
				isMedia:  false,
			}
		}
	}
	return capturedBody{
		data:     shrinkCopy(data),
		isText:   false,
		encoding: bodyEncodingBase64,
		isMedia:  media || !isTextLikeMIME(mime),
	}
}

func trimIncompleteTrailingUTF8(b []byte) []byte {
	// At most 3 trailing bytes can form an incomplete multi-byte UTF-8 sequence.
	n := len(b)
	for cut := 0; cut < 4 && cut < n; cut++ {
		if utf8.Valid(b[:n-cut]) {
			return b[:n-cut]
		}
	}
	return b
}

func shrinkCopy(b []byte) []byte {
	if len(b) == 0 {
		return nil
	}
	cp := make([]byte, len(b))
	copy(cp, b)
	return cp
}
