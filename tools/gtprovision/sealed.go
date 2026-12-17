// SPDX-License-Identifier: AGPL-3.0-or-later
package main

import (
	"crypto/rand"
	"encoding/base64"
	"fmt"

	"golang.org/x/crypto/blake2b"
	"golang.org/x/crypto/nacl/box"
)

// sealSecret builds the libsodium crypto_box_seal ciphertext required by the
// GitHub Actions secrets API: ephemeral public key (32 bytes) followed by
// XSalsa20-Poly1305(ephemeral secret, recipient public key, nonce) where the
// nonce is the first 24 bytes of BLAKE2b(ephemeral public key || recipient key).
func sealSecret(recipientPublicKey []byte, message []byte) ([]byte, error) {
	if len(recipientPublicKey) != 32 {
		return nil, fmt.Errorf("public key must be 32 bytes")
	}
	var recipient [32]byte
	copy(recipient[:], recipientPublicKey)
	ephemeralPublic, ephemeralSecret, err := box.GenerateKey(rand.Reader)
	if err != nil {
		return nil, fmt.Errorf("cannot generate ephemeral key: %w", err)
	}
	hash, err := blake2b.New(24, nil)
	if err != nil {
		return nil, fmt.Errorf("cannot compute nonce: %w", err)
	}
	_, _ = hash.Write(ephemeralPublic[:])
	_, _ = hash.Write(recipient[:])
	var nonce [24]byte
	copy(nonce[:], hash.Sum(nil))
	out := make([]byte, 0, 32+len(message)+box.Overhead)
	out = append(out, ephemeralPublic[:]...)
	out = box.Seal(out, message, &nonce, &recipient, ephemeralSecret)
	return out, nil
}

func encodePublicKey(key string) ([]byte, error) {
	raw, err := base64.StdEncoding.DecodeString(key)
	if err != nil {
		return nil, fmt.Errorf("public key is not valid base64")
	}
	if len(raw) != 32 {
		return nil, fmt.Errorf("public key must decode to 32 bytes")
	}
	return raw, nil
}
