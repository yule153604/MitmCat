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
	"strings"
	"sync"
	"time"
	"unicode/utf8"
)

const (
	currentSchemaVersion = 2

	maxTextCaptureBytes     = 512 * 1024 // 512 KiB for text / API / compressible bodies
	maxProtobufCaptureBytes = 128 * 1024 // 128 KiB for protobuf / gRPC payloads
	maxMediaCaptureBytes    = 64 * 1024  // 64 KiB for images / audio / video / fonts / binary
	maxDefaultCaptureBytes  = 128 * 1024 // 128 KiB fallback
	maxDecompressedBytes    = 1 << 20    // 1 MiB decompression bomb cap

	storeMaxItems        = 1000
	storeMaxMemoryBytes  = 8 << 20  // 8 MiB stored budget inside PacketTunnel
	inFlightMaxBytes     = 4 << 20  // 4 MiB global concurrent in-flight body buffer budget
	defaultPageMaxBytes  = 768 * 1024
	minPageMaxBytes      = 64 * 1024
	maxPageMaxBytes      = 2 << 20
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
}

type storedCapture struct {
	meta        Capture
	reqData     []byte
	reqIsText   bool
	respData    []byte
	respIsText  bool
	respIsMedia bool
	metaBytes   int
	bodyBytes   int
}

func (e *storedCapture) totalBytes() int {
	return e.metaBytes + e.bodyBytes
}

func (e *storedCapture) materialize() Capture {
	c := e.meta
	if len(e.reqData) > 0 {
		if e.reqIsText {
			c.ReqPreview = string(e.reqData)
		} else {
			c.ReqBodyBase64 = base64.StdEncoding.EncodeToString(e.reqData)
		}
	}
	if len(e.respData) > 0 {
		if e.respIsText {
			c.RespPreview = string(e.respData)
		} else {
			c.RespBodyBase64 = base64.StdEncoding.EncodeToString(e.respData)
		}
	}
	return c
}

func (e *storedCapture) estimatedSerializedBytes() int {
	reqBytes := len(e.reqData)
	if !e.reqIsText {
		reqBytes = base64.StdEncoding.EncodedLen(reqBytes)
	}
	respBytes := len(e.respData)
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
		epoch:    nextEpoch(0),
		maxItems: maxItems,
		maxBytes: maxBytes,
	}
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
		meta:        c,
		reqData:     reqBody.data,
		reqIsText:   reqBody.isText,
		respData:    respBody.data,
		respIsText:  respBody.isText,
		respIsMedia: respBody.isMedia,
		metaBytes:   estimateMetaBytes(&c),
		bodyBytes:   cap(reqBody.data) + cap(respBody.data),
	}

	s.items = append(s.items, entry)
	s.totalBytes += entry.totalBytes()
	s.enforceBudgetLocked()
}

func (s *captureStore) enforceBudgetLocked() {
	if s.maxItems > 0 && len(s.items) > s.maxItems {
		excess := len(s.items) - s.maxItems
		for i := 0; i < excess; i++ {
			s.totalBytes -= s.items[i].totalBytes()
		}
		s.dropped += int64(excess)
		trimmed := make([]storedCapture, s.maxItems)
		copy(trimmed, s.items[excess:])
		s.items = trimmed
	}

	if s.maxBytes <= 0 || s.totalBytes <= s.maxBytes {
		return
	}

	// Pass 1: evict oldest binary/media response bodies while preserving full metadata.
	for i := 0; i < len(s.items)-1 && s.totalBytes > s.maxBytes; i++ {
		if len(s.items[i].respData) > 0 && (s.items[i].respIsMedia || !s.items[i].respIsText) {
			s.evictRespBodyLocked(i)
		}
	}

	// Pass 2: evict oldest text/request bodies from oldest entries while keeping metadata.
	for i := 0; i < len(s.items)-1 && s.totalBytes > s.maxBytes; i++ {
		if len(s.items[i].respData) > 0 {
			s.evictRespBodyLocked(i)
		}
		if s.totalBytes > s.maxBytes && len(s.items[i].reqData) > 0 {
			s.evictReqBodyLocked(i)
		}
	}

	// Pass 3: if metadata alone still exceeds maxBytes, drop oldest whole entries.
	dropCount := 0
	for dropCount < len(s.items)-1 && s.totalBytes > s.maxBytes {
		s.totalBytes -= s.items[dropCount].totalBytes()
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
}

func (s *captureStore) evictRespBodyLocked(idx int) {
	e := &s.items[idx]
	freed := cap(e.respData)
	e.respData = nil
	e.respIsText = false
	e.bodyBytes -= freed
	s.totalBytes -= freed
	e.meta.RespBodyEncoding = ""
	e.meta.RespBodyState = bodyStateEvicted
}

func (s *captureStore) evictReqBodyLocked(idx int) {
	e := &s.items[idx]
	freed := cap(e.reqData)
	e.reqData = nil
	e.reqIsText = false
	e.bodyBytes -= freed
	s.totalBytes -= freed
	e.meta.ReqBodyEncoding = ""
	e.meta.ReqBodyState = bodyStateEvicted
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
		out = append(out, s.items[i].materialize())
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
		resp.Items = append(resp.Items, s.items[idx].materialize())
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
	s.items = nil
	s.next = 0
	s.dropped = 0
	s.totalBytes = 0
	s.epoch = nextEpoch(s.epoch)
	s.mu.Unlock()
}

func (s *captureStore) resetEpoch() {
	s.mu.Lock()
	s.items = nil
	s.next = 0
	s.dropped = 0
	s.totalBytes = 0
	s.epoch = nextEpoch(s.epoch)
	s.mu.Unlock()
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

func captureLimitForHeaders(h http.Header) int {
	mime := mimeTypeFromHeaders(h)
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
