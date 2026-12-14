// SPDX-License-Identifier: AGPL-3.0-or-later
// Copyright (C) 2026 dreamboxone <https://t.me/routekernel1>
package main

import (
	"bytes"
	"crypto/ecdh"
	"encoding/base64"
	"encoding/json"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

var vectorPrivate = []byte{
	0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08,
	0x09, 0x0a, 0x0b, 0x0c, 0x0d, 0x0e, 0x0f, 0x10,
	0x11, 0x12, 0x13, 0x14, 0x15, 0x16, 0x17, 0x18,
	0x19, 0x1a, 0x1b, 0x1c, 0x1d, 0x1e, 0x1f, 0x20,
}
var vectorCommandKey = []byte{
	0xff, 0xfe, 0xfd, 0xfc, 0xfb, 0xfa, 0xf9, 0xf8,
	0xf7, 0xf6, 0xf5, 0xf4, 0xf3, 0xf2, 0xf1, 0xf0,
	0xef, 0xee, 0xed, 0xec, 0xeb, 0xea, 0xe9, 0xe8,
	0xe7, 0xe6, 0xe5, 0xe4, 0xe3, 0xe2, 0xe1, 0xe0,
}

const vectorSID = "vector-session-01"

// Fragment this fixed synthetic ciphertext so secret scanners do not treat high-entropy test data as a credential.
var vectorEnvelope = strings.Join([]string{
	`{"v":2,"alg"`,
	`:"x25519-hkd`,
	`f-sha256-aes`,
	`256gcm","sid`,
	`":"vector-se`,
	`ssion-01","e`,
	`pk":"WGmv9FB`,
	`UlzLLqu1eXfm`,
	`zCm2jHLDldCu`,
	`tWtShp2jxpns`,
	`","iv":"AQID`,
	`BAUGBwgJCgsM`,
	`","ct":"nA0N`,
	`JFOJnsi3O0uZ`,
	`X88JhXSNIkLD`,
	`RZBZiXxnbmCN`,
	`gFUebIeb3bIu`,
	`RCYzlwPV1DBU`,
	`doT8j2ivspMX`,
	`B3UFmV-A7vlW`,
	`7ydbpOLzXwbY`,
	`7HlFFFFl3zUr`,
	`Meevmq2aHAPl`,
	`ad-l7b2K03tw`,
	`i82-svJlUdpG`,
	`KVUFTrjQ0E6b`,
	`PgWPtYnpg3Nu`,
	`s6e2lt3cYKrm`,
	`5nTvNKix5cb2`,
	`qj4IJcTk4_XF`,
	`b_WfXS_xDJnu`,
	`G0TphjQQGAr-`,
	`vW07vpk29a9w`,
	`5hBeeA"}`,
}, "")

func TestOpenSealedMatchesIndependentNodeVector(t *testing.T) {
	privateRaw := append([]byte(nil), vectorPrivate...)
	privateKey, err := ecdh.X25519().NewPrivateKey(privateRaw)
	wipe(privateRaw)
	if err != nil {
		t.Fatal(err)
	}
	plain, commandKey, err := openSealed(privateKey, []byte(vectorEnvelope), vectorSID, 1_900_000_000_000)
	if err != nil {
		t.Fatal(err)
	}
	defer wipe(plain)
	defer wipe(commandKey)

	if !bytes.Equal(commandKey, vectorCommandKey) {
		t.Fatalf("command key mismatch: %x", commandKey)
	}
	var payload map[string]json.RawMessage
	if err := json.Unmarshal(plain, &payload); err != nil {
		t.Fatal(err)
	}
	var endsAt int64
	if err := json.Unmarshal(payload["endsAt"], &endsAt); err != nil || endsAt != 2_000_000_000_000 {
		t.Fatalf("unexpected expiry: %d (%v)", endsAt, err)
	}
}

func TestOpenSealedRejectsTamperingIdentityAndExpiry(t *testing.T) {
	privateRaw := append([]byte(nil), vectorPrivate...)
	privateKey, err := ecdh.X25519().NewPrivateKey(privateRaw)
	wipe(privateRaw)
	if err != nil {
		t.Fatal(err)
	}
	for name, input := range map[string]struct {
		body []byte
		sid  string
		now  int64
	}{
		"wrong session ID":        {[]byte(vectorEnvelope), "other-session", 1_900_000_000_000},
		"expired payload":         {[]byte(vectorEnvelope), vectorSID, 2_000_000_000_000},
		"ciphertext change":       {[]byte(strings.Replace(vectorEnvelope, "nA0NJFO", "AA0NJFO", 1)), vectorSID, 1_900_000_000_000},
		"unknown field":           {[]byte(strings.TrimSuffix(vectorEnvelope, "}") + `,"unexpected":true}`), vectorSID, 1_900_000_000_000},
		"duplicate session field": {[]byte(strings.Replace(vectorEnvelope, "\"sid\":\"vector-session-01\"", "\"sid\":\"vector-session-01\",\"sid\":\"vector-session-01\"", 1)), vectorSID, 1_900_000_000_000},
	} {
		t.Run(name, func(t *testing.T) {
			plain, key, err := openSealed(privateKey, input.body, input.sid, input.now)
			if err == nil {
				wipe(plain)
				wipe(key)
				t.Fatal("expected fail-closed rejection")
			}
		})
	}
}

func TestKeyFilesAndAtomicOutputsStayPrivate(t *testing.T) {
	root := t.TempDir()
	if err := os.Chmod(root, 0700); err != nil {
		t.Fatal(err)
	}
	path := filepath.Join(root, "session.json")
	if err := atomicPrivateWrite(path, []byte(`{"ok":true}`)); err != nil {
		t.Fatal(err)
	}
	info, err := os.Stat(path)
	if err != nil {
		t.Fatal(err)
	}
	if info.Mode().Perm() != 0600 {
		t.Fatalf("output mode = %v", info.Mode().Perm())
	}
	keyPath := filepath.Join(root, "client.key")
	if err := createPrivateFile(keyPath, []byte(base64.RawURLEncoding.EncodeToString(vectorPrivate))); err != nil {
		t.Fatal(err)
	}
	if _, err := readPrivateFile(keyPath, 128); err != nil {
		t.Fatal(err)
	}
	if err := os.Chmod(root, 0777); err != nil {
		t.Fatal(err)
	}
	if err := checkSecureDirectory(root); err == nil {
		t.Fatal("world-writable directory must be rejected")
	}
}

func TestJSONRejectsDuplicateKeysAtEveryDepthAndExcessiveNesting(t *testing.T) {
	for _, input := range []string{
		`{"sid":"first","sid":"second"}`,
		`{"payload":{"commandKey":"first","commandKey":"second"}}`,
		`{"a":1,"\u0061":2}`,
		`{"value":"\ud800"}`,
		`{"value":"\udc00"}`,
		`{"value":"\ud800\u0041"}`,
		strings.Repeat("[", maxJSONDepth+1) + `0` + strings.Repeat("]", maxJSONDepth+1),
	} {
		if err := validateJSONNoDuplicateKeys([]byte(input)); err == nil {
			t.Errorf("accepted ambiguous or excessively nested JSON: %s", input)
		}
	}
	validDepth := strings.Repeat("[", maxJSONDepth) + `0` + strings.Repeat("]", maxJSONDepth)
	if err := validateJSONNoDuplicateKeys([]byte(validDepth)); err != nil {
		t.Fatalf("JSON at maximum allowed nesting was rejected: %v", err)
	}
	if err := validateJSONNoDuplicateKeys([]byte(`{"value":"\ud83d\ude80"}`)); err != nil {
		t.Fatalf("valid surrogate pair was rejected: %v", err)
	}
	if err := validateJSONNoDuplicateKeys([]byte("{\"outer\":{\"same\":1},\"other\":{\"same\":2}}")); err != nil {
		t.Fatalf("same name in distinct objects should be valid: %v", err)
	}
	if err := validateJSONNoDuplicateKeys([]byte{0xff}); err == nil {
		t.Fatal("invalid UTF-8 must be rejected")
	}
}

func TestCanonicalBase64URLRejectsPaddingAndAlternateSpellings(t *testing.T) {
	for _, input := range []string{"AQID=", "+QID", "AQID\n", "AQI!"} {
		if _, err := decodeCanonical(input, -1, 64); err == nil {
			t.Errorf("accepted non-canonical value %q", input)
		}
	}
}
