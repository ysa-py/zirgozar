package main

import (
	"bytes"
	"crypto/aes"
	"crypto/cipher"
	"crypto/ecdh"
	"crypto/ed25519"
	"crypto/rand"
	"encoding/base64"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"io"
	"strings"
	"strconv"
	"testing"
	"time"
)

func TestStatusCommandVector(t *testing.T) {
	key := make([]byte, 32)
	for i := range key {
		key[i] = byte(i)
	}
	body := []byte(`{"cc":"DE","provider":"psiphon","requestId":"req-0001-12345678","expiresAt":1797148800}`)
	got := statusMAC(key, "POST", "/x", "req-0001-12345678", "1797148800", body)
	const want = "96c8eeb0086d146ad741d58cf7c8034a5761b1fa9012c8642a56cb8c445577c0"
	if got != want {
		t.Fatalf("HMAC mismatch: got %s want %s", got, want)
	}
	if _, err := sign(key, "POST", "/x", "req-0001-12345678", strconv.FormatInt(time.Now().Unix()+60, 10), body); err != nil {
		t.Fatal(err)
	}
	if _, err := sign(key, "GET", "/x", "req-0001-12345678", strconv.FormatInt(time.Now().Unix()+60, 10), body); err == nil {
		t.Fatal("GET must be rejected")
	}
}

func TestDuplicateJSONKeys(t *testing.T) {
	if err := checkJSON([]byte(`{"x":1,"x":2}`)); err == nil {
		t.Fatal("duplicate key accepted")
	}
	if err := checkJSON([]byte(`{"outer":{"x":1,"x":2}}`)); err == nil {
		t.Fatal("nested duplicate key accepted")
	}
	if err := checkJSON([]byte(`{"x":1}`)); err != nil {
		t.Fatal(err)
	}
}


func TestEnvelopeRejectsDuplicateFields(t *testing.T) {
	client, err := ecdh.X25519().GenerateKey(rand.Reader)
	if err != nil { t.Fatal(err) }
	eph, err := ecdh.X25519().GenerateKey(rand.Reader)
	if err != nil { t.Fatal(err) }
	shared, err := eph.ECDH(client.PublicKey())
	if err != nil { t.Fatal(err) }
	salt := append(append([]byte{}, eph.PublicKey().Bytes()...), client.PublicKey().Bytes()...)
	key := hkdfSHA256(shared, salt, []byte(info), 32)
	block, err := aes.NewCipher(key)
	if err != nil { t.Fatal(err) }
	gcm, err := cipher.NewGCM(block)
	if err != nil { t.Fatal(err) }
	sid := "session_123"
	plain := []byte(`{"statusCommandKey":"AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA"}`)
	iv := make([]byte, 12)
	if _, err = rand.Read(iv); err != nil { t.Fatal(err) }
	ct := gcm.Seal(nil, iv, plain, []byte(info+"|"+sid))
	env := envelope{V:2, Alg:"x25519-hkdf-sha256-aes256gcm", SID:sid,
		EPK:base64.RawURLEncoding.EncodeToString(eph.PublicKey().Bytes()),
		IV:base64.RawURLEncoding.EncodeToString(iv), CT:base64.RawURLEncoding.EncodeToString(ct)}
	raw, err := json.Marshal(env)
	if err != nil { t.Fatal(err) }
	duplicate := bytes.Replace(raw, []byte(`{"v":2`), []byte(`{"v":2,"v":2`), 1)
	if _, err := openEnvelope(client.Bytes(), sid, duplicate, nil); err == nil {
		t.Fatal("duplicate envelope field accepted")
	}
}

func TestSessionPayloadRejectsUnknownAndTrailingFields(t *testing.T) {
	valid := `{"statusCommandKey":"AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA","endsAt":1797148800000}`
	if _, err := decodeSession([]byte(valid)); err != nil {
		t.Fatalf("valid session rejected: %v", err)
	}
	unknown := `{"statusCommandKey":"AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA","endsAt":1797148800000,"unexpected":true}`
	if _, err := decodeSession([]byte(unknown)); err == nil {
		t.Fatal("unknown session field accepted")
	}
	trailing := valid + ` {}`
	if _, err := decodeSession([]byte(trailing)); err == nil {
		t.Fatal("trailing session JSON accepted")
	}
	duplicate := `{"statusCommandKey":"AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA","endsAt":1797148800000,"endsAt":1797148800000}`
	if _, err := decodeSession([]byte(duplicate)); err == nil {
		t.Fatal("duplicate session field accepted")
	}
}

func TestSessionExpiry(t *testing.T) {
	if err := validateSessionExpiry(time.Now().Add(time.Minute).UnixMilli(), time.Now()); err != nil {
		t.Fatalf("future session rejected: %v", err)
	}
	if err := validateSessionExpiry(time.Now().Add(-time.Second).UnixMilli(), time.Now()); err == nil {
		t.Fatal("expired session accepted")
	}
	if err := validateSessionExpiry(0, time.Now()); err == nil {
		t.Fatal("missing session expiry accepted")
	}
}

func TestEnvelopeInteroperability(t *testing.T) {
	client, err := ecdh.X25519().GenerateKey(rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	eph, err := ecdh.X25519().GenerateKey(rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	shared, err := eph.ECDH(client.PublicKey())
	if err != nil {
		t.Fatal(err)
	}
	salt := append(append([]byte{}, eph.PublicKey().Bytes()...), client.PublicKey().Bytes()...)
	key := hkdfSHA256(shared, salt, []byte(info), 32)
	block, err := aes.NewCipher(key)
	if err != nil {
		t.Fatal(err)
	}
	gcm, err := cipher.NewGCM(block)
	if err != nil {
		t.Fatal(err)
	}
	sid := "session_123"
	plain, err := json.Marshal(session{StatusCommandKey: "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA", EndsAt: time.Now().Add(time.Hour).UnixMilli()})
	if err != nil { t.Fatal(err) }
	iv := make([]byte, 12)
	if _, err = rand.Read(iv); err != nil {
		t.Fatal(err)
	}
	ct := gcm.Seal(nil, iv, plain, []byte(info+"|"+sid))
	env := envelope{
		V: 2, Alg: "x25519-hkdf-sha256-aes256gcm", SID: sid,
		EPK: base64.RawURLEncoding.EncodeToString(eph.PublicKey().Bytes()),
		IV: base64.RawURLEncoding.EncodeToString(iv),
		CT: base64.RawURLEncoding.EncodeToString(ct),
	}
	publisherPub, publisherPriv, err := ed25519.GenerateKey(rand.Reader)
	if err != nil { t.Fatal(err) }
	env.Signature = base64.RawURLEncoding.EncodeToString(ed25519.Sign(publisherPriv, envelopeSigningMessage(env)))
	raw, err := json.Marshal(env)
	if err != nil {
		t.Fatal(err)
	}
	got, err := openEnvelope(client.Bytes(), sid, raw, publisherPub)
	if err != nil {
		t.Fatal(err)
	}
	if string(got) != string(plain) {
		t.Fatal("plaintext mismatch")
	}
	wrongPub, _, err := ed25519.GenerateKey(rand.Reader)
	if err != nil { t.Fatal(err) }
	if _, err = openEnvelope(client.Bytes(), sid, raw, wrongPub); err == nil { t.Fatal("wrong publisher key accepted") }
	unsigned := env; unsigned.Signature = ""
	unsignedRaw, _ := json.Marshal(unsigned)
	if _, err = openEnvelope(client.Bytes(), sid, unsignedRaw, publisherPub); err == nil { t.Fatal("unsigned envelope accepted") }
	tampered := env; replacement := "A"; if tampered.CT[:1] == "A" { replacement = "B" }; tampered.CT = replacement + tampered.CT[1:]
	tamperedRaw, _ := json.Marshal(tampered)
	if _, err = openEnvelope(client.Bytes(), sid, tamperedRaw, publisherPub); err == nil { t.Fatal("tampered envelope accepted") }
	env.SID = "other_session"
	raw, _ = json.Marshal(env)
	if _, err = openEnvelope(client.Bytes(), sid, raw, publisherPub); err == nil {
		t.Fatal("wrong session accepted")
	}
}


func TestSignedHTTPSCommandTransport(t *testing.T) {
	key := bytes.Repeat([]byte{0x42}, 32)
	body := []byte(`{"command":"status"}`)
	rid := "request-1234567890"
	expires := strconv.FormatInt(time.Now().Unix()+60, 10)
	server := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Method != http.MethodPost || r.URL.Path != "/x" { t.Errorf("unexpected request target: %s %s", r.Method, r.URL.Path) }
		gotBody := new(bytes.Buffer)
		_, _ = gotBody.ReadFrom(r.Body)
		if !bytes.Equal(gotBody.Bytes(), body) { t.Errorf("request body changed: %q", gotBody.Bytes()) }
		if r.Header.Get("X-GT-Request-ID") != rid || r.Header.Get("X-GT-Expires") != expires { t.Errorf("missing request metadata headers") }
		wantMAC, err := sign(key, "POST", "/x", rid, expires, body)
		if err != nil { t.Fatal(err) }
		if r.Header.Get("X-GT-Auth") != wantMAC { t.Errorf("incorrect request MAC") }
		w.WriteHeader(http.StatusAccepted)
		_, _ = w.Write([]byte("accepted"))
	}))
	defer server.Close()
	response, status, err := sendSignedRequest(server.Client(), server.URL, "/x", rid, expires, key, body)
	if err != nil { t.Fatal(err) }
	if status != http.StatusAccepted || string(response) != "accepted" { t.Fatalf("unexpected response: status=%d body=%q", status, response) }
	if _, _, err := sendSignedRequest(server.Client(), strings.Replace(server.URL, "https://", "http://", 1), "/x", rid, expires, key, body); err == nil {
		t.Fatal("plain HTTP endpoint accepted")
	}
	if _, _, err := sendSignedRequest(server.Client(), server.URL+"/unsafe", "/x", rid, expires, key, body); err == nil {
		t.Fatal("endpoint with a path prefix accepted")
	}
}


type roundTripFunc func(*http.Request) (*http.Response, error)
func (fn roundTripFunc) RoundTrip(req *http.Request) (*http.Response, error) { return fn(req) }

func TestFetchSessionEnvelopeFromGitHubAPI(t *testing.T) {
	want := []byte(`{"v":2,"alg":"test"}`)
	apiBody, err := json.Marshal(map[string]any{
		"type":"file", "encoding":"base64", "content":base64.StdEncoding.EncodeToString(want),
		"name":"session.json", "path":"sessions/session_123.json", "sha":"abc123",
	})
	if err != nil { t.Fatal(err) }
	client := &http.Client{Transport: roundTripFunc(func(req *http.Request) (*http.Response, error) {
		if req.Method != http.MethodGet || req.URL.Host != "api.github.com" || req.URL.Path != "/repos/example/project/contents/sessions/session_123.json" {
			t.Fatalf("unexpected GitHub API request: %s %s", req.Method, req.URL.String())
		}
		if req.Header.Get("Accept") != "application/vnd.github+json" { t.Fatal("missing GitHub API Accept header") }
		return &http.Response{StatusCode:http.StatusOK, Header:make(http.Header), Body:io.NopCloser(bytes.NewReader(apiBody)), Request:req}, nil
	})}
	got, err := fetchSessionEnvelope(client, "example", "project", "session_123")
	if err != nil { t.Fatal(err) }
	if !bytes.Equal(got, want) { t.Fatalf("fetched envelope mismatch: %q", got) }
}

func TestFetchSessionEnvelopeRejectsInvalidResponses(t *testing.T) {
	client := &http.Client{Transport: roundTripFunc(func(req *http.Request) (*http.Response, error) {
		return &http.Response{StatusCode:http.StatusNotFound, Header:make(http.Header), Body:io.NopCloser(strings.NewReader("not found")), Request:req}, nil
	})}
	if _, err := fetchSessionEnvelope(client, "example", "project", "session_123"); err == nil { t.Fatal("404 response accepted") }
	if _, err := fetchSessionEnvelope(client, "../bad", "project", "session_123"); err == nil { t.Fatal("invalid repository owner accepted") }
}
