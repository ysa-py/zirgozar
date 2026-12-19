// SPDX-License-Identifier: AGPL-3.0-or-later
// Copyright (C) 2026 dreamboxone <https://t.me/routekernel1>
//
// Small, self-contained X25519/HKDF/AES-GCM envelope opener for OpenWrt.
// The envelope opener has no network functionality and never prints private
// keys or the command key. The separate GitHub subcommand handles OAuth and
// provisioning; it never prints tokens or secrets.
package main

import (
	"bytes"
	"crypto/aes"
	"crypto/cipher"
	"crypto/ecdh"
	"crypto/hmac"
	"crypto/rand"
	"crypto/sha256"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"regexp"
	"strconv"
	"strings"
	"syscall"
	"time"
	"unicode/utf8"
)

const (
	protocolInfo    = "vip-gt-session-v2"
	protocolAlg     = "x25519-hkdf-sha256-aes256gcm"
	maxEnvelopeSize = 352 * 1024
	maxPayloadSize  = 256 * 1024
)

var sessionIDPattern = regexp.MustCompile(`^[A-Za-z0-9_-]{6,64}$`)

func main() {
	if filepath.Base(os.Args[0]) == "zgz-gt-provision" {
		if len(os.Args) < 2 {
			fmt.Fprintln(os.Stderr, "usage: zgz-gt-provision <provision|device-start|device-poll|refresh|connectivity|version>")
			os.Exit(2)
		}
		if err := legacyProvisionCommand(os.Args[1:]); err != nil {
			fmt.Fprintf(os.Stderr, "zgz-gt-provision: %s\n", err)
			os.Exit(2)
		}
		return
	}
	if len(os.Args) < 2 {
		usage()
	}
	var err error
	switch os.Args[1] {
	case "keygen":
		if len(os.Args) != 3 {
			usage()
		}
		err = keygen(os.Args[2])
	case "open":
		if len(os.Args) != 7 {
			usage()
		}
		err = openCommand(os.Args[2], os.Args[3], os.Args[4], os.Args[5], os.Args[6])
	case "github":
		err = githubCommand(os.Args[2:])
	default:
		usage()
	}
	if err != nil {
		fmt.Fprintf(os.Stderr, "zgz-gt-crypto: %s\n", err)
		os.Exit(2)
	}
}

func usage() {
	fmt.Fprintln(os.Stderr, "usage: zgz-gt-crypto keygen PRIVATE_KEY_FILE")
	fmt.Fprintln(os.Stderr, "       zgz-gt-crypto open PRIVATE_KEY_FILE EXPECTED_SESSION_ID ENVELOPE_FILE PAYLOAD_FILE COMMAND_KEY_FILE")
	githubUsage()
	os.Exit(2)
}

func keygen(path string) error {
	if err := checkSecureDirectory(filepath.Dir(path)); err != nil {
		return fmt.Errorf("private-key directory is not secure: %w", err)
	}
	curve := ecdh.X25519()
	privateKey, err := curve.GenerateKey(rand.Reader)
	if err != nil {
		return errors.New("X25519 key generation failed")
	}
	encodedPrivate := base64.RawURLEncoding.EncodeToString(privateKey.Bytes())
	if err := createPrivateFile(path, []byte(encodedPrivate)); err != nil {
		return fmt.Errorf("cannot create private key: %w", err)
	}
	// The public key is the only key material intentionally written to stdout.
	fmt.Println(base64.RawURLEncoding.EncodeToString(privateKey.PublicKey().Bytes()))
	return nil
}

func openCommand(privatePath, expectedSID, envelopePath, payloadPath, commandKeyPath string) error {
	if !sessionIDPattern.MatchString(expectedSID) {
		return errors.New("invalid expected session identifier")
	}
	paths := []string{privatePath, envelopePath, payloadPath, commandKeyPath}
	seen := make(map[string]bool, len(paths))
	for _, path := range paths {
		absolute, err := filepath.Abs(path)
		if err != nil || seen[absolute] {
			return errors.New("private key, envelope, payload and command-key paths must be distinct")
		}
		seen[absolute] = true
	}
	privateText, err := readPrivateFile(privatePath, 128)
	if err != nil {
		return fmt.Errorf("cannot read private key: %w", err)
	}
	defer wipe(privateText)
	privateRaw, err := decodeCanonical(string(privateText), 32, 64)
	if err != nil {
		return errors.New("invalid private-key encoding")
	}
	privateKey, err := ecdh.X25519().NewPrivateKey(privateRaw)
	wipe(privateRaw)
	if err != nil {
		return errors.New("invalid X25519 private key")
	}

	if err := checkSecureDirectory(filepath.Dir(payloadPath)); err != nil {
		return fmt.Errorf("payload directory is not secure: %w", err)
	}
	if err := checkSecureDirectory(filepath.Dir(commandKeyPath)); err != nil {
		return fmt.Errorf("command-key directory is not secure: %w", err)
	}
	envelope, err := readBoundedFile(envelopePath, maxEnvelopeSize)
	if err != nil {
		return fmt.Errorf("cannot read session envelope: %w", err)
	}
	payload, commandKey, err := openSealed(privateKey, envelope, expectedSID, time.Now().UnixMilli())
	if err != nil {
		return err
	}
	defer wipe(commandKey)
	defer wipe(payload)

	// Do not include the command HMAC secret in the published session state file.
	var fields map[string]json.RawMessage
	if err := json.Unmarshal(payload, &fields); err != nil {
		return errors.New("session payload is invalid JSON")
	}
	delete(fields, "commandKey")
	publicPayload, err := json.Marshal(fields)
	if err != nil || len(publicPayload) > maxPayloadSize {
		return errors.New("session payload cannot be serialized safely")
	}
	if err := atomicPrivateWrite(payloadPath, publicPayload); err != nil {
		return fmt.Errorf("cannot store session payload: %w", err)
	}
	if err := atomicPrivateWrite(commandKeyPath, []byte(base64.RawURLEncoding.EncodeToString(commandKey))); err != nil {
		// Do not leave a payload that appears usable when its signer key did not persist.
		_ = removePrivateFile(payloadPath)
		return fmt.Errorf("cannot store command key: %w", err)
	}
	// Only non-secret metadata is reported. The caller can consume the 0600 payload file.
	var metadata struct {
		SID     string `json:"sid"`
		EndsAt  int64  `json:"endsAt"`
		Version int    `json:"v"`
	}
	metadata.SID = expectedSID
	var payloadMetadata map[string]json.RawMessage
	_ = json.Unmarshal(publicPayload, &payloadMetadata)
	_ = json.Unmarshal(payloadMetadata["endsAt"], &metadata.EndsAt)
	metadata.Version = 2
	result, _ := json.Marshal(metadata)
	fmt.Println(string(result))
	return nil
}

func openSealed(privateKey *ecdh.PrivateKey, envelopeJSON []byte, expectedSID string, nowMS int64) (payload, commandKey []byte, err error) {
	if privateKey == nil || !sessionIDPattern.MatchString(expectedSID) || nowMS < 0 {
		return nil, nil, errors.New("invalid session opener inputs")
	}
	if len(envelopeJSON) == 0 || len(envelopeJSON) > maxEnvelopeSize {
		return nil, nil, errors.New("session envelope size is invalid")
	}
	if err := validateJSONNoDuplicateKeys(envelopeJSON); err != nil {
		return nil, nil, errors.New("malformed session envelope")
	}
	var envelope map[string]json.RawMessage
	if err := json.Unmarshal(envelopeJSON, &envelope); err != nil || len(envelope) != 6 {
		return nil, nil, errors.New("malformed session envelope")
	}
	for _, name := range []string{"v", "alg", "sid", "epk", "iv", "ct"} {
		if _, ok := envelope[name]; !ok {
			return nil, nil, errors.New("malformed session envelope")
		}
	}
	var version int
	var algorithm, sid, epkText, ivText, packedText string
	if json.Unmarshal(envelope["v"], &version) != nil || json.Unmarshal(envelope["alg"], &algorithm) != nil ||
		json.Unmarshal(envelope["sid"], &sid) != nil || json.Unmarshal(envelope["epk"], &epkText) != nil ||
		json.Unmarshal(envelope["iv"], &ivText) != nil || json.Unmarshal(envelope["ct"], &packedText) != nil ||
		version != 2 || algorithm != protocolAlg || sid != expectedSID {
		return nil, nil, errors.New("session envelope identity or protocol mismatch")
	}
	epkRaw, err := decodeCanonical(epkText, 32, 64)
	if err != nil {
		return nil, nil, errors.New("invalid ephemeral public key encoding")
	}
	iv, err := decodeCanonical(ivText, 12, 32)
	if err != nil {
		return nil, nil, errors.New("invalid session IV encoding")
	}
	packed, err := decodeCanonical(packedText, -1, (maxPayloadSize+16+2)/3*4)
	if err != nil || len(packed) < 16 {
		return nil, nil, errors.New("invalid session ciphertext encoding")
	}
	ephemeralPublic, err := ecdh.X25519().NewPublicKey(epkRaw)
	if err != nil {
		wipe(epkRaw)
		return nil, nil, errors.New("invalid ephemeral X25519 key")
	}
	defer wipe(epkRaw)
	shared, err := privateKey.ECDH(ephemeralPublic)
	if err != nil {
		return nil, nil, errors.New("X25519 key agreement failed")
	}
	defer wipe(shared)
	clientPublic := privateKey.PublicKey().Bytes()
	salt := make([]byte, 0, 64)
	salt = append(salt, epkRaw...)
	salt = append(salt, clientPublic...)
	key := hkdfSHA256(shared, salt, []byte(protocolInfo), 32)
	wipe(salt)
	defer wipe(key)

	block, err := aes.NewCipher(key)
	if err != nil {
		return nil, nil, errors.New("AES-256 setup failed")
	}
	gcm, err := cipher.NewGCM(block)
	if err != nil || len(iv) != gcm.NonceSize() {
		return nil, nil, errors.New("AES-GCM parameters are invalid")
	}
	associated := []byte(protocolInfo + "|" + expectedSID)
	plain, err := gcm.Open(nil, iv, packed, associated)
	wipe(iv)
	wipe(packed)
	if err != nil {
		return nil, nil, errors.New("session envelope authentication failed")
	}
	defer func() {
		if err != nil {
			wipe(plain)
		}
	}()
	if len(plain) == 0 || len(plain) > maxPayloadSize || !json.Valid(plain) || validateJSONNoDuplicateKeys(plain) != nil {
		wipe(plain)
		return nil, nil, errors.New("session payload is invalid")
	}
	var fields map[string]json.RawMessage
	if json.Unmarshal(plain, &fields) != nil || fields == nil || len(fields) == 0 {
		wipe(plain)
		return nil, nil, errors.New("session payload must be a JSON object")
	}
	var endsAt int64
	var keyText string
	if json.Unmarshal(fields["endsAt"], &endsAt) != nil || endsAt <= nowMS || endsAt > (1<<53)-1 ||
		json.Unmarshal(fields["commandKey"], &keyText) != nil {
		wipe(plain)
		return nil, nil, errors.New("session payload is expired or lacks a valid command key")
	}
	commandKey, err = decodeCanonical(keyText, 32, 64)
	if err != nil {
		wipe(plain)
		return nil, nil, errors.New("session command key is invalid")
	}
	return plain, commandKey, nil
}

const maxJSONDepth = 64

// encoding/json intentionally accepts duplicate object names and keeps the last
// value. Reject them recursively before decoding protocol fields so different
// implementations cannot disagree about which authenticated field is active.
func validateJSONNoDuplicateKeys(data []byte) error {
	if !utf8.Valid(data) {
		return errors.New("JSON is not valid UTF-8")
	}
	if err := validateJSONUnicodeScalars(data); err != nil {
		return err
	}
	decoder := json.NewDecoder(bytes.NewReader(data))
	if err := scanJSONValue(decoder, 0); err != nil {
		return err
	}
	if _, err := decoder.Token(); err != io.EOF {
		return errors.New("trailing JSON data")
	}
	return nil
}

// encoding/json replaces unpaired UTF-16 surrogate escapes with U+FFFD. Reject
// those escapes before tokenization so the Go and JavaScript protocol parsers
// accept the same scalar-Unicode JSON language.
func validateJSONUnicodeScalars(data []byte) error {
	for i := 0; i < len(data); {
		if data[i] != '"' {
			i++
			continue
		}
		i++
		for i < len(data) && data[i] != '"' {
			if data[i] != '\\' {
				i++
				continue
			}
			i++
			if i >= len(data) {
				return errors.New("incomplete JSON escape")
			}
			if data[i] != 'u' {
				i++
				continue
			}
			if i+5 > len(data) {
				return errors.New("incomplete Unicode escape")
			}
			code, err := strconv.ParseUint(string(data[i+1:i+5]), 16, 16)
			if err != nil {
				return errors.New("invalid Unicode escape")
			}
			i += 5
			if code >= 0xdc00 && code <= 0xdfff {
				return errors.New("unpaired Unicode surrogate")
			}
			if code >= 0xd800 && code <= 0xdbff {
				if i+6 > len(data) || data[i] != '\\' || data[i+1] != 'u' {
					return errors.New("unpaired Unicode surrogate")
				}
				low, err := strconv.ParseUint(string(data[i+2:i+6]), 16, 16)
				if err != nil || low < 0xdc00 || low > 0xdfff {
					return errors.New("unpaired Unicode surrogate")
				}
				i += 6
			}
		}
		if i >= len(data) {
			return errors.New("unterminated JSON string")
		}
		i++
	}
	return nil
}

func scanJSONValue(decoder *json.Decoder, depth int) error {
	token, err := decoder.Token()
	if err != nil {
		return err
	}
	delimiter, isDelimiter := token.(json.Delim)
	if !isDelimiter {
		return nil
	}
	if depth >= maxJSONDepth {
		return errors.New("JSON nesting exceeds limit")
	}
	switch delimiter {
	case '{':
		seen := make(map[string]struct{})
		for decoder.More() {
			keyToken, err := decoder.Token()
			if err != nil {
				return err
			}
			key, ok := keyToken.(string)
			if !ok {
				return errors.New("JSON object key is not a string")
			}
			if _, duplicate := seen[key]; duplicate {
				return errors.New("duplicate JSON object key")
			}
			seen[key] = struct{}{}
			if err := scanJSONValue(decoder, depth+1); err != nil {
				return err
			}
		}
		closing, err := decoder.Token()
		if err != nil || closing != json.Delim('}') {
			return errors.New("malformed JSON object")
		}
	case '[':
		for decoder.More() {
			if err := scanJSONValue(decoder, depth+1); err != nil {
				return err
			}
		}
		closing, err := decoder.Token()
		if err != nil || closing != json.Delim(']') {
			return errors.New("malformed JSON array")
		}
	default:
		return errors.New("unexpected JSON delimiter")
	}
	return nil
}

func decodeCanonical(s string, expectedLength, maxLength int) ([]byte, error) {
	if len(s) == 0 || len(s) > maxLength || strings.ContainsAny(s, "=+/\\ \r\n\t") {
		return nil, errors.New("non-canonical base64url")
	}
	decoded, err := base64.RawURLEncoding.Strict().DecodeString(s)
	if err != nil || base64.RawURLEncoding.EncodeToString(decoded) != s ||
		(expectedLength >= 0 && len(decoded) != expectedLength) {
		wipe(decoded)
		return nil, errors.New("non-canonical base64url")
	}
	return decoded, nil
}

func hkdfSHA256(secret, salt, info []byte, size int) []byte {
	if len(salt) == 0 {
		salt = make([]byte, sha256.Size)
	}
	extract := hmac.New(sha256.New, salt)
	_, _ = extract.Write(secret)
	prk := extract.Sum(nil)
	defer wipe(prk)
	out := make([]byte, 0, size)
	var previous []byte
	for counter := byte(1); len(out) < size; counter++ {
		expand := hmac.New(sha256.New, prk)
		_, _ = expand.Write(previous)
		_, _ = expand.Write(info)
		_, _ = expand.Write([]byte{counter})
		previous = expand.Sum(previous[:0])
		out = append(out, previous...)
	}
	wipe(previous)
	return out[:size]
}

func readPrivateFile(path string, maxSize int64) ([]byte, error) {
	if err := checkSecureDirectory(filepath.Dir(path)); err != nil {
		return nil, err
	}
	fd, err := syscall.Open(path, syscall.O_RDONLY|syscall.O_CLOEXEC|syscall.O_NOFOLLOW, 0)
	if err != nil {
		return nil, err
	}
	file := os.NewFile(uintptr(fd), path)
	defer file.Close()
	info, err := file.Stat()
	if err != nil {
		return nil, errors.New("file metadata is unavailable")
	}
	owner, ownerOK := fileOwner(info)
	if !ownerOK || owner != uint32(os.Geteuid()) || !info.Mode().IsRegular() || info.Size() < 1 || info.Size() > maxSize ||
		info.Mode().Perm()&0077 != 0 || info.Mode().Perm()&0100 != 0 || info.Mode().Perm()&0400 == 0 {
		return nil, errors.New("file is not a private regular file")
	}
	return io.ReadAll(io.LimitReader(file, maxSize+1))
}

func readBoundedFile(path string, maxSize int64) ([]byte, error) {
	fd, err := syscall.Open(path, syscall.O_RDONLY|syscall.O_CLOEXEC|syscall.O_NOFOLLOW, 0)
	if err != nil {
		return nil, err
	}
	file := os.NewFile(uintptr(fd), path)
	defer file.Close()
	info, err := file.Stat()
	if err != nil || !info.Mode().IsRegular() || info.Size() <= 0 || info.Size() > maxSize {
		return nil, errors.New("file is not a bounded regular file")
	}
	data, err := io.ReadAll(io.LimitReader(file, maxSize+1))
	if err != nil || int64(len(data)) > maxSize {
		wipe(data)
		return nil, errors.New("file is too large or unreadable")
	}
	return data, nil
}

func checkSecureDirectory(path string) error {
	if path == "" {
		path = "."
	}
	absolute, err := filepath.Abs(path)
	if err != nil {
		return errors.New("directory path is invalid")
	}
	resolved, err := filepath.EvalSymlinks(absolute)
	if err != nil || resolved != absolute {
		return errors.New("directory path must exist and contain no symlinks")
	}
	current := string(filepath.Separator)
	for _, component := range strings.Split(strings.TrimPrefix(absolute, current), current) {
		if component == "" {
			continue
		}
		current = filepath.Join(current, component)
		if current == absolute {
			break
		}
		ancestor, err := os.Lstat(current)
		if err != nil || !ancestor.IsDir() || ancestor.Mode()&os.ModeSymlink != 0 || (ancestor.Mode().Perm()&0022 != 0 && ancestor.Mode()&os.ModeSticky == 0) {
			return errors.New("directory ancestor is unsafe")
		}
	}
	info, err := os.Stat(absolute)
	if err != nil || !info.IsDir() || info.Mode().Perm()&0022 != 0 {
		return errors.New("directory is not a non-writable directory")
	}
	owner, ownerOK := fileOwner(info)
	if !ownerOK || owner != uint32(os.Geteuid()) {
		return errors.New("directory is not owned by the effective user")
	}
	return nil
}

func fileOwner(info os.FileInfo) (uint32, bool) {
	if info == nil {
		return 0, false
	}
	stat, ok := info.Sys().(*syscall.Stat_t)
	if !ok {
		return 0, false
	}
	return stat.Uid, true
}

func createPrivateFile(path string, contents []byte) error {
	dir := filepath.Dir(path)
	if err := checkSecureDirectory(dir); err != nil {
		return err
	}
	file, err := os.CreateTemp(dir, ".zgz-gt-key-*.tmp")
	if err != nil {
		return err
	}
	tmpPath := file.Name()
	defer os.Remove(tmpPath)
	if err := file.Chmod(0600); err != nil {
		file.Close()
		return err
	}
	if _, err := file.Write(contents); err != nil {
		file.Close()
		return err
	}
	if err := file.Sync(); err != nil {
		file.Close()
		return err
	}
	if err := file.Close(); err != nil {
		return err
	}
	// A hard-link create is atomic and fails rather than replacing an existing
	// key path, including a symlink created concurrently by another process.
	if err := os.Link(tmpPath, path); err != nil {
		return err
	}
	directory, err := os.Open(dir)
	if err != nil {
		_ = os.Remove(path)
		return err
	}
	err = directory.Sync()
	closeErr := directory.Close()
	if err != nil || closeErr != nil {
		_ = os.Remove(path)
		if err != nil {
			return err
		}
		return closeErr
	}
	return nil
}

func atomicPrivateWrite(path string, contents []byte) error {
	dir := filepath.Dir(path)
	if err := checkSecureDirectory(dir); err != nil {
		return err
	}
	if existing, err := os.Lstat(path); err == nil {
		if !existing.Mode().IsRegular() || existing.Mode().Perm()&0077 != 0 {
			return errors.New("existing output is not a private regular file")
		}
	} else if !os.IsNotExist(err) {
		return err
	}
	tmp, err := os.CreateTemp(dir, ".zgz-gt-*.tmp")
	if err != nil {
		return err
	}
	tmpPath := tmp.Name()
	defer os.Remove(tmpPath)
	if err := tmp.Chmod(0600); err != nil {
		tmp.Close()
		return err
	}
	if _, err := tmp.Write(contents); err != nil {
		tmp.Close()
		return err
	}
	if err := tmp.Sync(); err != nil {
		tmp.Close()
		return err
	}
	if err := tmp.Close(); err != nil {
		return err
	}
	if err := os.Rename(tmpPath, path); err != nil {
		return err
	}
	directory, err := os.Open(dir)
	if err != nil {
		return err
	}
	err = directory.Sync()
	closeErr := directory.Close()
	if err != nil {
		return err
	}
	return closeErr
}

func checkPrivateRemoval(path string) (bool, error) {
	info, err := os.Lstat(path)
	if os.IsNotExist(err) {
		return false, nil
	}
	if err != nil {
		return false, err
	}
	if err := checkSecureDirectory(filepath.Dir(path)); err != nil {
		return false, err
	}
	if !info.Mode().IsRegular() || info.Mode().Perm()&0077 != 0 {
		return false, errors.New("refusing to remove an unsafe output")
	}
	return true, nil
}

func removePrivateFile(path string) error {
	exists, err := checkPrivateRemoval(path)
	if err != nil {
		return err
	}
	if !exists {
		return os.ErrNotExist
	}
	return os.Remove(path)
}

func wipe(data []byte) {
	for i := range data {
		data[i] = 0
	}
}
