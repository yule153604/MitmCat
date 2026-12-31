package main

import (
	"bytes"
	"compress/flate"
	"compress/gzip"
	"compress/zlib"
	"encoding/base64"
	"encoding/json"
	"io"
	"net/http"
	"net/http/httptest"
	"net/url"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"
)

func TestProxyHTTPMethodsAndIncrementalCaptures(t *testing.T) {
	captures.clear()

	upstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/get":
			w.Header().Set("Content-Type", "application/json")
			_, _ = w.Write([]byte(`{"ok":true}`))
		case "/post":
			body, _ := io.ReadAll(r.Body)
			w.Header().Set("Content-Type", "application/json")
			w.WriteHeader(http.StatusCreated)
			_, _ = w.Write(body)
		case "/nocontent":
			w.WriteHeader(http.StatusNoContent)
		case "/stream":
			w.Header().Set("Content-Type", "text/event-stream")
			w.WriteHeader(http.StatusOK)
			flusher, _ := w.(http.Flusher)
			for i := 0; i < 3; i++ {
				_, _ = w.Write([]byte("data: chunk\n\n"))
				if flusher != nil {
					flusher.Flush()
				}
			}
		default:
			w.WriteHeader(http.StatusNotFound)
		}
	}))
	defer upstream.Close()

	const testPort = 18453
	if err := startMitm(testPort); err != nil {
		t.Fatalf("startMitm: %v", err)
	}
	defer stopMitm()

	proxyURL, _ := url.Parse("http://127.0.0.1:18453")
	client := &http.Client{
		Timeout: 10 * time.Second,
		Transport: &http.Transport{
			Proxy: http.ProxyURL(proxyURL),
		},
	}

	// 1. GET
	r1, err := client.Get(upstream.URL + "/get")
	if err != nil {
		t.Fatalf("GET: %v", err)
	}
	b1, _ := io.ReadAll(r1.Body)
	r1.Body.Close()
	if r1.StatusCode != 200 || string(b1) != `{"ok":true}` {
		t.Fatalf("unexpected GET response: %d %q", r1.StatusCode, string(b1))
	}

	// 2. POST with Content-Length
	payload := `{"msg":"hello post"}`
	r2, err := client.Post(upstream.URL+"/post", "application/json", strings.NewReader(payload))
	if err != nil {
		t.Fatalf("POST CL: %v", err)
	}
	b2, _ := io.ReadAll(r2.Body)
	r2.Body.Close()
	if r2.StatusCode != 201 || string(b2) != payload {
		t.Fatalf("unexpected POST CL response: %d %q", r2.StatusCode, string(b2))
	}

	// 3. POST with chunked Transfer-Encoding and Expect header
	pr, pw := io.Pipe()
	go func() {
		_, _ = pw.Write([]byte(`{"chunked":123}`))
		_ = pw.Close()
	}()
	req3, _ := http.NewRequest(http.MethodPost, upstream.URL+"/post", pr)
	req3.Header.Set("Content-Type", "application/json")
	req3.Header.Set("Expect", "100-continue")
	r3, err := client.Do(req3)
	if err != nil {
		t.Fatalf("POST chunked: %v", err)
	}
	b3, _ := io.ReadAll(r3.Body)
	r3.Body.Close()
	if r3.StatusCode != 201 || string(b3) != `{"chunked":123}` {
		t.Fatalf("unexpected POST chunked response: %d %q", r3.StatusCode, string(b3))
	}

	// 4. 204 No Content followed by another POST on the same keep-alive connection
	r4, err := client.Get(upstream.URL + "/nocontent")
	if err != nil {
		t.Fatalf("GET 204: %v", err)
	}
	_, _ = io.ReadAll(r4.Body)
	r4.Body.Close()
	if r4.StatusCode != 204 {
		t.Fatalf("expected 204, got %d", r4.StatusCode)
	}

	r5, err := client.Post(upstream.URL+"/stream", "application/json", strings.NewReader(`{"stream":true}`))
	if err != nil {
		t.Fatalf("POST stream: %v", err)
	}
	b5, _ := io.ReadAll(r5.Body)
	r5.Body.Close()
	if r5.StatusCode != 200 || !strings.Contains(string(b5), "data: chunk") {
		t.Fatalf("unexpected stream response: %d %q", r5.StatusCode, string(b5))
	}

	// Verify incremental capture fetching
	all := captures.snapshot()
	if len(all) != 5 {
		t.Fatalf("expected 5 captures, got %d", len(all))
	}
	midID := all[2].ID // 3rd newest -> 2 captures are newer
	rawSince := capturesSinceJSON(midID)
	var since []Capture
	if err := json.Unmarshal([]byte(rawSince), &since); err != nil {
		t.Fatalf("unmarshal since: %v", err)
	}
	if len(since) != 2 {
		t.Fatalf("expected 2 incremental captures after id %d, got %d", midID, len(since))
	}
	if capturesSinceJSON(all[0].ID) != "[]" {
		t.Fatalf("expected empty incremental array, got %s", capturesSinceJSON(all[0].ID))
	}
}

func TestControlEndpointAuthAndMixedTLSBypass(t *testing.T) {
	captures.clear()
	setControlToken("0123456789abcdef0123456789abcdef")
	defer setControlToken("")

	const testPort = 18454
	if err := startMitm(testPort); err != nil {
		t.Fatalf("startMitm: %v", err)
	}
	defer stopMitm()

	directClient := &http.Client{
		Timeout:   5 * time.Second,
		Transport: &http.Transport{Proxy: nil},
	}

	// Missing token must be rejected with 403 and not captured.
	resp, err := directClient.Get("http://127.0.0.1:18454/__mitmcat__/captures?after=0")
	if err != nil {
		t.Fatalf("unauthorized control req: %v", err)
	}
	resp.Body.Close()
	if resp.StatusCode != http.StatusForbidden {
		t.Fatalf("expected 403 without token, got %d", resp.StatusCode)
	}

	// Valid token returns JSON captures and ping ok.
	req, _ := http.NewRequest(http.MethodGet, "http://127.0.0.1:18454/__mitmcat__/ping", nil)
	req.Header.Set("X-MitmCat-Token", "0123456789abcdef0123456789abcdef")
	resp, err = directClient.Do(req)
	if err != nil {
		t.Fatalf("authorized ping: %v", err)
	}
	body, _ := io.ReadAll(resp.Body)
	resp.Body.Close()
	if resp.StatusCode != http.StatusOK || string(body) != "ok" {
		t.Fatalf("expected 200 ok, got %d %q", resp.StatusCode, string(body))
	}

	// Verify mixed-TLS host auto-bypasses after 3 hard rejections even if it worked once.
	p, err := newProxy()
	if err != nil {
		t.Fatalf("newProxy: %v", err)
	}
	p.markMITMWorked("edith.xiaohongshu.com", "443")
	if p.recordTLSRejection("edith.xiaohongshu.com", "443", true) {
		t.Fatal("should not bypass on 1st rejection after working")
	}
	if p.recordTLSRejection("edith.xiaohongshu.com", "443", true) {
		t.Fatal("should not bypass on 2nd rejection after working")
	}
	if !p.recordTLSRejection("edith.xiaohongshu.com", "443", true) {
		t.Fatal("should auto-bypass on 3rd hard rejection even after working")
	}
	if !p.shouldBypass("edith.xiaohongshu.com", "443") {
		t.Fatal("expected host to be bypassed")
	}
	// Concurrent in-flight success must not clear an active bypass.
	p.markMITMWorked("edith.xiaohongshu.com", "443")
	if !p.shouldBypass("edith.xiaohongshu.com", "443") {
		t.Fatal("markMITMWorked must not clear active bypass")
	}
}

func TestDecompressionAndContentCapture(t *testing.T) {
	captures.clear()

	jsonText := `{"hello":"世界","items":[1,2,3],"url":"https://a.example/x?a=1&b=2"}`
	var gzBuf bytes.Buffer
	gzw := gzip.NewWriter(&gzBuf)
	_, _ = gzw.Write([]byte(jsonText))
	_ = gzw.Close()

	var zlibBuf bytes.Buffer
	zw := zlib.NewWriter(&zlibBuf)
	_, _ = zw.Write([]byte(jsonText))
	_ = zw.Close()

	var rawFlateBuf bytes.Buffer
	fw, _ := flate.NewWriter(&rawFlateBuf, flate.DefaultCompression)
	_, _ = fw.Write([]byte(jsonText))
	_ = fw.Close()

	fakeBrotli := []byte{0x1b, 0x05, 0x00, 0x00, 0x24, 0x42, 0x6f}
	gbkBytes := []byte{0xc4, 0xe3, 0xba, 0xc3} // "你好" in GBK (invalid UTF-8)
	pngBytes := append([]byte{0x89, 'P', 'N', 'G', 0x0d, 0x0a, 0x1a, 0x0a, 0x00}, bytes.Repeat([]byte{0xab}, 128)...)

	upstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/gzip":
			w.Header().Set("Content-Type", "application/json; charset=utf-8")
			w.Header().Set("Content-Encoding", "gzip")
			_, _ = w.Write(gzBuf.Bytes())
		case "/deflate-zlib":
			w.Header().Set("Content-Type", "application/json")
			w.Header().Set("Content-Encoding", "deflate")
			_, _ = w.Write(zlibBuf.Bytes())
		case "/deflate-raw":
			w.Header().Set("Content-Type", "application/json")
			w.Header().Set("Content-Encoding", "deflate")
			_, _ = w.Write(rawFlateBuf.Bytes())
		case "/br":
			w.Header().Set("Content-Type", "application/json")
			w.Header().Set("Content-Encoding", "br")
			_, _ = w.Write(fakeBrotli)
		case "/gbk":
			w.Header().Set("Content-Type", "text/plain; charset=gbk")
			_, _ = w.Write(gbkBytes)
		case "/img.png":
			w.Header().Set("Content-Type", "image/png")
			_, _ = w.Write(pngBytes)
		default:
			w.WriteHeader(http.StatusNotFound)
		}
	}))
	defer upstream.Close()

	const testPort = 18455
	if err := startMitm(testPort); err != nil {
		t.Fatalf("startMitm: %v", err)
	}
	defer stopMitm()

	proxyURL, _ := url.Parse("http://127.0.0.1:18455")
	client := &http.Client{
		Timeout: 10 * time.Second,
		Transport: &http.Transport{
			Proxy:              http.ProxyURL(proxyURL),
			DisableCompression: true,
		},
	}

	paths := []string{"/gzip", "/deflate-zlib", "/deflate-raw", "/br", "/gbk", "/img.png"}
	for _, p := range paths {
		req, _ := http.NewRequest(http.MethodGet, upstream.URL+p, nil)
		req.Header.Set("Accept-Encoding", "gzip, deflate, br")
		resp, err := client.Do(req)
		if err != nil {
			t.Fatalf("GET %s: %v", p, err)
		}
		_, _ = io.ReadAll(resp.Body)
		resp.Body.Close()
	}

	rawPage := capturesPageJSONBytes(0, 0, defaultPageMaxBytes)
	var page CapturePageResponse
	if err := json.Unmarshal(rawPage, &page); err != nil {
		t.Fatalf("unmarshal page: %v", err)
	}
	if len(page.Items) != len(paths) {
		t.Fatalf("expected %d captures, got %d", len(paths), len(page.Items))
	}
	// Verify SetEscapeHTML(false) kept & unescaped.
	if strings.Contains(string(rawPage), `\u0026`) {
		t.Fatalf("JSON unexpectedly escaped HTML ampersand")
	}

	// Verify ascending ID order & preserved custom port on Host.
	u, _ := url.Parse(upstream.URL)
	for i, item := range page.Items {
		if i > 0 && item.ID <= page.Items[i-1].ID {
			t.Fatalf("expected ascending IDs, got %d after %d", item.ID, page.Items[i-1].ID)
		}
		if item.Host != u.Host {
			t.Fatalf("expected host with port %q, got %q", u.Host, item.Host)
		}
		if len(item.ReqHeaders["Host"]) == 0 {
			t.Fatalf("expected Host header restored for %s", item.Path)
		}
		if item.SchemaVersion != currentSchemaVersion {
			t.Fatalf("expected schemaVersion %d, got %d", currentSchemaVersion, item.SchemaVersion)
		}
		if item.WaitMS == nil {
			t.Fatalf("expected non-nil waitMs for %s", item.Path)
		}
		if item.HTTPVersion == "" || item.StatusText == "" {
			t.Fatalf("expected httpVersion and statusText populated for %s", item.Path)
		}
	}

	// 0: gzip
	if page.Items[0].RespPreview != jsonText || page.Items[0].RespBodyState != bodyStateComplete {
		t.Fatalf("gzip mismatch: state=%q preview=%q", page.Items[0].RespBodyState, page.Items[0].RespPreview)
	}
	if page.Items[0].RespDecodedSize == nil || *page.Items[0].RespDecodedSize != int64(len(jsonText)) {
		t.Fatalf("gzip decoded size mismatch: %v", page.Items[0].RespDecodedSize)
	}
	// 1: deflate-zlib
	if page.Items[1].RespPreview != jsonText || page.Items[1].RespBodyState != bodyStateComplete {
		t.Fatalf("zlib deflate mismatch: state=%q preview=%q", page.Items[1].RespBodyState, page.Items[1].RespPreview)
	}
	// 2: deflate-raw
	if page.Items[2].RespPreview != jsonText || page.Items[2].RespBodyState != bodyStateComplete {
		t.Fatalf("raw deflate mismatch: state=%q preview=%q", page.Items[2].RespBodyState, page.Items[2].RespPreview)
	}
	// 3: br -> handed off as br-base64
	if page.Items[3].RespBodyEncoding != bodyEncodingBrBase64 {
		t.Fatalf("expected br-base64 encoding, got %q", page.Items[3].RespBodyEncoding)
	}
	if decodedBr, err := base64.StdEncoding.DecodeString(page.Items[3].RespBodyBase64); err != nil || !bytes.Equal(decodedBr, fakeBrotli) {
		t.Fatalf("br base64 payload mismatch: %v", err)
	}
	// 4: GBK preserved as lossless base64 (not corrupted with U+FFFD)
	if page.Items[4].RespBodyEncoding != bodyEncodingBase64 || page.Items[4].RespPreview != "" {
		t.Fatalf("expected GBK to be base64 without preview corruption, got enc=%q preview=%q", page.Items[4].RespBodyEncoding, page.Items[4].RespPreview)
	}
	if decodedGBK, err := base64.StdEncoding.DecodeString(page.Items[4].RespBodyBase64); err != nil || !bytes.Equal(decodedGBK, gbkBytes) {
		t.Fatalf("GBK raw bytes mismatch")
	}
	// 5: PNG image stored as base64
	if page.Items[5].RespBodyEncoding != bodyEncodingBase64 {
		t.Fatalf("expected image/png base64, got %q", page.Items[5].RespBodyEncoding)
	}
}

func TestGzipBombTruncatedAndChainedDecompression(t *testing.T) {
	// 1. Gzip bomb > 1 MiB should cap cleanly at maxDecompressedBytes with decompress_limit.
	var bomb bytes.Buffer
	gzw := gzip.NewWriter(&bomb)
	_, _ = gzw.Write(bytes.Repeat([]byte("A"), maxDecompressedBytes+64*1024))
	_ = gzw.Close()

	h := http.Header{"Content-Type": {"text/plain"}, "Content-Encoding": {"gzip"}}
	res := buildCapturedBody(bomb.Bytes(), int64(bomb.Len()), false, h)
	if res.state != bodyStateDecompressLimit || len(res.data) != maxDecompressedBytes {
		t.Fatalf("expected decompress_limit of %d bytes, got state=%q len=%d", maxDecompressedBytes, res.state, len(res.data))
	}

	// 2. Truncated gzip input should salvage partial text and mark truncated.
	var bigGz bytes.Buffer
	gzw2 := gzip.NewWriter(&bigGz)
	_, _ = gzw2.Write(bytes.Repeat([]byte("hello-world-"), 5000))
	_ = gzw2.Close()
	trunc := bigGz.Bytes()[:len(bigGz.Bytes())/2]
	res2 := buildCapturedBody(trunc, int64(bigGz.Len()), true, h)
	if res2.state != bodyStateTruncated || len(res2.data) == 0 || !res2.isText {
		t.Fatalf("expected salvaged truncated gzip text, got state=%q len=%d isText=%v", res2.state, len(res2.data), res2.isText)
	}

	// 3. Corrupted gzip returns decompress_failed and keeps original raw bytes.
	bad := []byte{0x1f, 0x8b, 0x08, 0x00, 0xff, 0xff, 0xff}
	res3 := buildCapturedBody(bad, int64(len(bad)), false, h)
	if res3.state != bodyStateDecompressFailed || res3.encoding != bodyEncodingBase64 || !bytes.Equal(res3.data, bad) {
		t.Fatalf("expected decompress_failed with raw fallback, got state=%q enc=%q", res3.state, res3.encoding)
	}

	// 4. Truncated UTF-8 multi-byte rune at tail gets trimmed cleanly instead of falling back to base64.
	utf8Str := "测试中文数据"
	rawCut := []byte(utf8Str)[:len(utf8Str)-1] // cut inside last 3-byte Chinese rune
	res4 := buildCapturedBody(rawCut, int64(len(utf8Str)), true, http.Header{"Content-Type": {"text/plain"}})
	if !res4.isText || res4.state != bodyStateTruncated || string(res4.data) != "测试中文数" {
		t.Fatalf("expected trimmed valid UTF-8, got isText=%v state=%q data=%q", res4.isText, res4.state, string(res4.data))
	}
}

func TestStoreBudgetEvictionPaginationAndEpoch(t *testing.T) {
	store := newCaptureStore(50, 200*1024) // 200 KiB budget

	// Add 10 captures with 32 KiB bodies (total > 200 KiB).
	for i := 0; i < 10; i++ {
		body := bytes.Repeat([]byte{'a' + byte(i)}, 32*1024)
		isMedia := i%2 == 0
		store.addWithBodies(
			Capture{Method: "GET", Scheme: "https", Host: "api.example.com", Path: "/item", Status: 200, RespSize: int64(len(body))},
			capturedBody{state: bodyStateEmpty},
			capturedBody{data: body, isText: !isMedia, encoding: bodyEncodingText, state: bodyStateComplete, isMedia: isMedia},
		)
	}

	if store.totalBytes > 200*1024 {
		t.Fatalf("store exceeded memory budget: %d > %d", store.totalBytes, 200*1024)
	}
	if len(store.items) != 10 {
		t.Fatalf("expected metadata of all 10 entries preserved via body eviction, got %d", len(store.items))
	}

	// Verify pagination returns all 10 items across pages in ascending ID order.
	var collected []Capture
	var afterID int64
	var epoch int64
	pages := 0
	for {
		p := store.snapshotPage(epoch, afterID, minPageMaxBytes)
		pages++
		epoch = p.Epoch
		collected = append(collected, p.Items...)
		afterID = p.NextAfter
		if !p.HasMore || pages > 20 {
			break
		}
	}
	if len(collected) != 10 {
		t.Fatalf("expected 10 paginated captures, got %d", len(collected))
	}
	if pages < 2 {
		t.Fatalf("expected multiple pages under 64 KiB page cap, got %d", pages)
	}
	evictedCount := 0
	for _, c := range collected {
		if c.RespBodyState == bodyStateEvicted {
			evictedCount++
		}
	}
	if evictedCount == 0 {
		t.Fatal("expected oldest bodies to be marked evicted under memory pressure")
	}

	// Verify epoch change resets stale cursor automatically.
	oldEpoch := epoch
	store.clear()
	store.add(Capture{Method: "GET", Scheme: "https", Host: "new.example.com", Path: "/after-reset", Status: 200})
	p := store.snapshotPage(oldEpoch, 999, defaultPageMaxBytes)
	if p.Epoch == oldEpoch {
		t.Fatal("expected epoch to change on clear")
	}
	if len(p.Items) != 1 || p.Items[0].Path != "/after-reset" {
		t.Fatalf("expected stale cursor reset on epoch change, got %+v", p.Items)
	}
}

// addRespBody is a test helper that stores one capture whose response body is
// the given bytes, classified per the supplied method/text/media/static flags.
func addRespBody(store *captureStore, method, path string, body []byte, isText, isMedia, isStatic bool, mime string) {
	enc := bodyEncodingBase64
	if isText {
		enc = bodyEncodingText
	}
	store.addWithBodies(
		Capture{Method: method, Scheme: "https", Host: "api.example.com", Path: path, Status: 200, RespSize: int64(len(body))},
		capturedBody{state: bodyStateEmpty},
		capturedBody{data: append([]byte(nil), body...), isText: isText, encoding: enc, state: bodyStateComplete, isMedia: isMedia, isStatic: isStatic, mime: mime},
	)
}

func collectAllPages(store *captureStore) []Capture {
	var collected []Capture
	var afterID int64
	var epoch int64
	for pages := 0; pages < 10000; pages++ {
		p := store.snapshotPage(epoch, afterID, maxPageMaxBytes)
		epoch = p.Epoch
		collected = append(collected, p.Items...)
		afterID = p.NextAfter
		if !p.HasMore {
			break
		}
	}
	return collected
}

func TestDiskSpoolSpilloverReadbackAndCleanup(t *testing.T) {
	store := newCaptureStore(storeMaxItems, storeMaxMemoryBytes) // 4 MiB RAM, 96 MiB spool
	dir := t.TempDir()
	store.setSpoolDir(dir)

	const count = 40
	const bodyLen = 300 * 1024 // 40 * 300 KiB = ~11.7 MiB, far over the 4 MiB RAM budget
	originals := make([][]byte, count)
	for i := 0; i < count; i++ {
		body := bytes.Repeat([]byte{byte('A' + i)}, bodyLen)
		originals[i] = body
		// Binary body so it round-trips as base64 without text coercion.
		addRespBody(store, "GET", "/blob", body, false, false, false, "application/octet-stream")
	}

	store.mu.Lock()
	ramBytes := store.totalBytes
	spoolBytes := store.spoolBytes
	spoolPath := store.spoolPath
	store.mu.Unlock()

	if ramBytes > storeMaxMemoryBytes {
		t.Fatalf("RAM budget exceeded: totalBytes=%d > %d", ramBytes, storeMaxMemoryBytes)
	}
	if spoolBytes == 0 || spoolPath == "" {
		t.Fatalf("expected bodies spilled to a spool file, spoolBytes=%d path=%q", spoolBytes, spoolPath)
	}
	if _, err := os.Stat(spoolPath); err != nil {
		t.Fatalf("spool file should exist: %v", err)
	}

	collected := collectAllPages(store)
	if len(collected) != count {
		t.Fatalf("expected %d captures, got %d", count, len(collected))
	}
	byID := make(map[int64]Capture, len(collected))
	for _, c := range collected {
		if c.RespBodyState == bodyStateEvicted {
			t.Fatalf("no body should be evicted when spool has capacity, id=%d", c.ID)
		}
		byID[c.ID] = c
	}
	// Full lossless readback from the spool file.
	for i := 0; i < count; i++ {
		c, ok := byID[int64(i+1)]
		if !ok {
			t.Fatalf("missing capture id %d", i+1)
		}
		got, err := base64.StdEncoding.DecodeString(c.RespBodyBase64)
		if err != nil || !bytes.Equal(got, originals[i]) {
			t.Fatalf("spooled body %d did not round-trip (err=%v, lenGot=%d)", i+1, err, len(got))
		}
	}

	// clear() must delete the old spool file and open a fresh empty one.
	store.clear()
	if _, err := os.Stat(spoolPath); !os.IsNotExist(err) {
		t.Fatalf("old spool file should be removed after clear(), stat err=%v", err)
	}

	// closeSpool() removes the active file, leaving nothing behind.
	store.closeSpool()
	store.mu.Lock()
	cur := store.spoolPath
	file := store.spoolFile
	store.mu.Unlock()
	if cur != "" || file != nil {
		t.Fatalf("expected spool closed, path=%q file=%v", cur, file)
	}
	matches, _ := filepath.Glob(filepath.Join(dir, "mitmcat-spool-*.bin"))
	if len(matches) != 0 {
		t.Fatalf("expected no spool files left, found %d: %v", len(matches), matches)
	}
}

func TestEvictionPriorityProtectsSmallAPIBody(t *testing.T) {
	// The precious record: the earliest 3 KiB POST login response.
	const loginBody = "login-ok-"
	runScenario := func(t *testing.T, spoolDir string, maxSpool int) {
		store := newCaptureStore(storeMaxItems, storeMaxMemoryBytes)
		if spoolDir != "" {
			store.maxSpoolBytes = maxSpool
			store.setSpoolDir(spoolDir)
			// Release the spool file so t.TempDir() can clean up on Windows.
			defer store.closeSpool()
		}

		small := bytes.Repeat([]byte(loginBody), (3*1024)/len(loginBody))
		addRespBody(store, "POST", "/mobileService/onLine.htm", small, true, false, false, "text/html")

		// Bulky media that must go first.
		for i := 0; i < 40; i++ {
			addRespBody(store, "GET", "/img.png", bytes.Repeat([]byte{0xAB}, 64*1024), false, true, false, "image/png")
		}
		// Static JS/CSS next.
		for i := 0; i < 24; i++ {
			addRespBody(store, "GET", "/app.js", bytes.Repeat([]byte("j"), 200*1024), true, false, true, "application/javascript")
		}
		// Large business POST responses (> 32 KiB, never static) in the large tier.
		for i := 0; i < 10; i++ {
			addRespBody(store, "POST", "/api/report", bytes.Repeat([]byte("B"), 100*1024), true, false, false, "application/json")
		}

		store.mu.Lock()
		ram := store.totalBytes
		store.mu.Unlock()
		if store.spoolFile == nil && ram > storeMaxMemoryBytes {
			t.Fatalf("RAM budget not enforced without spool: %d", ram)
		}

		collected := collectAllPages(store)
		var login *Capture
		mediaEvicted, mediaTotal := 0, 0
		staticEvicted, staticTotal := 0, 0
		for i := range collected {
			c := collected[i]
			switch c.Path {
			case "/mobileService/onLine.htm":
				login = &collected[i]
			case "/img.png":
				mediaTotal++
				if c.RespBodyState == bodyStateEvicted {
					mediaEvicted++
				}
			case "/app.js":
				staticTotal++
				if c.RespBodyState == bodyStateEvicted {
					staticEvicted++
				}
			}
		}
		if login == nil {
			t.Fatal("login capture missing")
		}
		if login.RespBodyState == bodyStateEvicted {
			t.Fatalf("the earliest 3 KiB POST login body must never be evicted (spool=%v)", spoolDir != "")
		}
		if login.RespPreview != string(small) {
			t.Fatalf("login body corrupted: got %d bytes", len(login.RespPreview))
		}
		// Media and static assets should bear the brunt of reclamation.
		if mediaEvicted == 0 {
			t.Fatalf("expected media bodies to be evicted first (evicted=%d/%d)", mediaEvicted, mediaTotal)
		}
		if mediaEvicted < staticEvicted && staticEvicted > 0 {
			// Media must be fully drained before static is touched.
			if mediaEvicted != mediaTotal {
				t.Fatalf("static evicted (%d) before media drained (%d/%d)", staticEvicted, mediaEvicted, mediaTotal)
			}
		}
	}

	t.Run("NoSpool", func(t *testing.T) { runScenario(t, "", 0) })
	t.Run("SmallSpool", func(t *testing.T) { runScenario(t, t.TempDir(), 1<<20) })
}

func TestSpoolCompactionAndConcurrentAccess(t *testing.T) {
	store := newCaptureStore(storeMaxItems, 1<<20) // 1 MiB RAM forces aggressive spilling
	store.maxSpoolBytes = 512 * 1024               // small spool budget
	store.spoolCompactSlack = 256 * 1024           // small slack so compaction can trigger
	dir := t.TempDir()
	store.setSpoolDir(dir)

	var wg sync.WaitGroup
	// Writers.
	for w := 0; w < 4; w++ {
		wg.Add(1)
		go func() {
			defer wg.Done()
			for i := 0; i < 120; i++ {
				addRespBody(store, "GET", "/p", bytes.Repeat([]byte("z"), 24*1024), true, false, false, "text/plain")
			}
		}()
	}
	// Readers paging through, forcing on-demand spool reads.
	for r := 0; r < 3; r++ {
		wg.Add(1)
		go func() {
			defer wg.Done()
			var after int64
			for i := 0; i < 200; i++ {
				p := store.snapshotPage(0, after, defaultPageMaxBytes)
				if len(p.Items) > 0 {
					after = p.NextAfter
				} else {
					after = 0
				}
			}
		}()
	}
	// Periodic clear/compaction churn.
	wg.Add(1)
	go func() {
		defer wg.Done()
		for i := 0; i < 15; i++ {
			store.clear()
			time.Sleep(time.Millisecond)
		}
	}()
	wg.Wait()

	store.closeSpool()
	matches, _ := filepath.Glob(filepath.Join(dir, "mitmcat-spool-*.bin"))
	if len(matches) != 0 {
		t.Fatalf("expected no spool files left after close, found %d: %v", len(matches), matches)
	}
}

func TestFullSpoolReclaimsAncientMediaBeforeEvictingFreshAPI(t *testing.T) {
	dir := t.TempDir()
	// 64 KiB hot RAM, 192 KiB spool cap.
	store := newCaptureStore(200, 64*1024)
	store.maxSpoolBytes = 192 * 1024
	store.setSpoolDir(dir)
	defer store.closeSpool()

	// Fill spool completely with ancient media/images (5 * 48 KiB = 240 KiB > 64 KiB RAM, fills spool to ~192 KiB).
	for i := 0; i < 5; i++ {
		addRespBody(store, "GET", "/img.png", bytes.Repeat([]byte{0x89, 0x50}, 24*1024), false, true, false, "image/png")
	}

	// Now add 3 fresh 32 KiB POST API responses (exceeds 64 KiB RAM -> must spill into spool by reclaiming ancient spooled images!).
	apiPayloads := []string{
		`{"login":"ok","seq":1,"pad":"` + strings.Repeat("a", 30*1024) + `"}`,
		`{"login":"ok","seq":2,"pad":"` + strings.Repeat("b", 30*1024) + `"}`,
		`{"login":"ok","seq":3,"pad":"` + strings.Repeat("c", 30*1024) + `"}`,
	}
	for _, body := range apiPayloads {
		addRespBody(store, "POST", "/mobileService/onLine.htm", []byte(body), true, false, false, "application/json")
	}

	page := store.snapshotPage(0, 0, maxPageMaxBytes)
	apiIdx := 0
	evictedMedia := 0
	for _, item := range page.Items {
		if item.Path == "/img.png" && item.RespBodyState == bodyStateEvicted {
			evictedMedia++
		}
		if item.Path == "/mobileService/onLine.htm" {
			if item.RespBodyState != bodyStateComplete || item.RespPreview != apiPayloads[apiIdx] {
				t.Fatalf("fresh POST API #%d must survive when ancient spooled media exists; got state=%q len=%d",
					apiIdx+1, item.RespBodyState, len(item.RespPreview))
			}
			apiIdx++
		}
	}
	if apiIdx != len(apiPayloads) {
		t.Fatalf("expected %d API captures, got %d", len(apiPayloads), apiIdx)
	}
	if evictedMedia == 0 {
		t.Fatal("expected ancient spooled media to be reclaimed to make room for fresh API bodies")
	}
}

func TestFormatDisplayHostAndInFlightBudgetRace(t *testing.T) {
	cases := [][3]string{
		{"example.com:443", "https", "example.com"},
		{"example.com:8443", "https", "example.com:8443"},
		{"example.com:80", "http", "example.com"},
		{"example.com:8080", "http", "example.com:8080"},
		{"[::1]:8080", "http", "[::1]:8080"},
		{"[::1]:443", "https", "[::1]"},
		{"2001:db8::1", "https", "[2001:db8::1]"},
	}
	for _, tc := range cases {
		if got := formatDisplayHost(tc[0], tc[1]); got != tc[2] {
			t.Fatalf("formatDisplayHost(%q, %q) = %q, want %q", tc[0], tc[1], got, tc[2])
		}
	}

	budget := newByteBudget(64 * 1024)
	var wg sync.WaitGroup
	for i := 0; i < 8; i++ {
		wg.Add(1)
		go func() {
			defer wg.Done()
			lb := newLimitedBuffer(32*1024, budget)
			defer lb.release()
			chunk := bytes.Repeat([]byte("x"), 4096)
			for j := 0; j < 10; j++ {
				_, _ = lb.Write(chunk)
				_, _, _ = lb.snapshot()
			}
		}()
	}
	wg.Wait()
	if budget.used != 0 {
		t.Fatalf("expected in-flight budget fully released, still used=%d", budget.used)
	}
}
