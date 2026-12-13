// SPDX-License-Identifier: AGPL-3.0-or-later
// OpenWrt-side cryptographic companion for the experimental GitHub Tunnel protocol.
// Uses only the Go standard library; build with CGO_ENABLED=0 for a static ARMv7 binary.
package main

import (
	"bytes"
	"crypto/aes"
	"crypto/cipher"
	"crypto/ecdh"
	"crypto/ed25519"
	"crypto/hmac"
	"crypto/rand"
	"crypto/sha256"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"os"
	"regexp"
	"strconv"
	"strings"
	"time"
	"unicode/utf8"
)

const info = "vip-gt-session-v2"
const maxEnvelope = 1 << 20

type envelope struct {
	V int `json:"v"`
	Alg string `json:"alg"`
	SID string `json:"sid"`
	EPK string `json:"epk"`
	IV string `json:"iv"`
	CT string `json:"ct"`
	Signature string `json:"sig"`
}
type session struct {
	StatusCommandKey string `json:"statusCommandKey"`
	EndsAt int64 `json:"endsAt"`
}

func decodeSession(plain []byte) (session, error) {
	var s session
	if err := checkJSON(plain); err != nil { return s, err }
	d := json.NewDecoder(bytes.NewReader(plain))
	d.DisallowUnknownFields()
	if err := d.Decode(&s); err != nil { return s, err }
	if err := d.Decode(new(any)); err != io.EOF { return s, errors.New("trailing session JSON") }
	return s, nil
}

func validateSessionExpiry(endsAt int64, now time.Time) error {
	if endsAt <= now.UnixMilli() {
		return errors.New("session envelope is expired or has no valid endsAt")
	}
	return nil
}

func writeNewFile(path string, data []byte, mode os.FileMode) error {
	f,err:=os.OpenFile(path,os.O_WRONLY|os.O_CREATE|os.O_EXCL,mode)
	if err!=nil{return err}
	ok:=false
	defer func(){_ = f.Close(); if !ok {_ = os.Remove(path)}}()
	if _,err=f.Write(data);err!=nil{return err}
	if err=f.Sync();err!=nil{return err}
	if err=f.Close();err!=nil{return err}
	ok=true
	return nil
}
func readSecret(path string) ([]byte,error) {
	st,err:=os.Stat(path);if err!=nil{return nil,err}
	if st.Mode().Perm() & 0077 != 0 {return nil,errors.New("secret file permissions must be 0600 or stricter")}
	return os.ReadFile(path)
}
func readPinnedPublicKey(path string) ([]byte,error) {
	st,err:=os.Stat(path); if err!=nil{return nil,err}
	if st.Mode().Perm() & 0022 != 0 {return nil,errors.New("publisher public key must not be group/world writable")}
	return os.ReadFile(path)
}
func b64(s string) ([]byte,error) {
	b,err:=base64.RawURLEncoding.DecodeString(s)
	if err!=nil || base64.RawURLEncoding.EncodeToString(b)!=s { return nil, errors.New("non-canonical base64url") }
	return b,nil
}
func hkdfSHA256(ikm,salt,infoBytes []byte,n int) []byte {
	extract:=hmac.New(sha256.New,salt); _,_=extract.Write(ikm); prk:=extract.Sum(nil)
	out:=make([]byte,0,n); var prev []byte
	for counter:=byte(1);len(out)<n;counter++ {
		h:=hmac.New(sha256.New,prk); _,_=h.Write(prev); _,_=h.Write(infoBytes); _,_=h.Write([]byte{counter})
		prev=h.Sum(nil); out=append(out,prev...)
	}
	return out[:n]
}
func envelopeSigningMessage(e envelope) []byte {
	return []byte("vip-gt-envelope-v1\n" + strconv.Itoa(e.V) + "\n" + e.Alg + "\n" + e.SID + "\n" + e.EPK + "\n" + e.IV + "\n" + e.CT)
}

func openEnvelope(privRaw []byte, sid string, raw, publisherPub []byte) ([]byte,error) {
	if len(raw)==0 || len(raw)>maxEnvelope || !utf8.Valid(raw) { return nil,errors.New("invalid envelope size or UTF-8") }
	// Validate the envelope itself before struct decoding: encoding/json otherwise
	// accepts duplicate fields and silently keeps the last value.
	if err := checkJSON(raw); err != nil { return nil, fmt.Errorf("invalid envelope JSON: %w", err) }
	var e envelope
	d:=json.NewDecoder(bytes.NewReader(raw)); d.DisallowUnknownFields()
	if err:=d.Decode(&e); err!=nil { return nil,err }
	if err:=d.Decode(new(any)); err!=io.EOF { return nil,errors.New("trailing envelope JSON") }
	if e.V!=2 || e.Alg!="x25519-hkdf-sha256-aes256gcm" || e.SID!=sid { return nil,errors.New("unsupported or mismatched session envelope") }
	if len(publisherPub)!=ed25519.PublicKeySize { return nil,errors.New("trusted publisher Ed25519 public key is required") }
	sig,err:=b64(e.Signature); if err!=nil || len(sig)!=ed25519.SignatureSize || !ed25519.Verify(ed25519.PublicKey(publisherPub), envelopeSigningMessage(e), sig) { return nil,errors.New("publisher signature verification failed") }
	priv,err:=ecdh.X25519().NewPrivateKey(privRaw); if err!=nil{return nil,err}
	epkRaw,err:=b64(e.EPK); if err!=nil || len(epkRaw)!=32{return nil,errors.New("invalid ephemeral public key")}
	epk,err:=ecdh.X25519().NewPublicKey(epkRaw); if err!=nil{return nil,err}
	clientPub:=priv.PublicKey().Bytes()
	shared,err:=priv.ECDH(epk); if err!=nil{return nil,err}
	salt:=append(append([]byte{},epkRaw...),clientPub...)
	key:=hkdfSHA256(shared,salt,[]byte(info),32)
	iv,err:=b64(e.IV); if err!=nil || len(iv)!=12{return nil,errors.New("invalid envelope nonce")}
	ct,err:=b64(e.CT); if err!=nil || len(ct)<16{return nil,errors.New("invalid envelope ciphertext")}
	block,err:=aes.NewCipher(key); if err!=nil{return nil,err}
	gcm,err:=cipher.NewGCM(block); if err!=nil{return nil,err}
	plain,err:=gcm.Open(nil,iv,ct,[]byte(info+"|"+sid)); if err!=nil{return nil,errors.New("session envelope authentication failed")}
	return plain,nil
}

// checkJSON rejects duplicate keys recursively before unmarshalling security-sensitive data.
func checkJSON(raw []byte) error {
	if !utf8.Valid(raw) { return errors.New("invalid UTF-8") }; d:=json.NewDecoder(bytes.NewReader(raw)); d.UseNumber()
	var value func(int) error
	value=func(depth int) error {
		if depth>64{return errors.New("JSON nesting limit exceeded")}
		t,err:=d.Token(); if err!=nil{return err}
		switch x:=t.(type) {
		case json.Delim:
			switch x {
			case '{':
				seen:=map[string]bool{}
				for d.More() { k,err:=d.Token(); if err!=nil{return err}; key,ok:=k.(string); if !ok{return errors.New("invalid object key")}; if seen[key]{return errors.New("duplicate JSON key")}; seen[key]=true; if err=value(depth+1);err!=nil{return err} }
				end,err:=d.Token(); if err!=nil || end!=json.Delim('}') {return errors.New("invalid JSON object")}
			case '[':
				for d.More(){if err=value(depth+1);err!=nil{return err}}
				end,err:=d.Token(); if err!=nil || end!=json.Delim(']'){return errors.New("invalid JSON array")}
			default:return errors.New("unexpected JSON delimiter")
			}
		}
		return nil
	}
	if err:=value(0);err!=nil{return err}
	if _,err:=d.Token();err!=io.EOF{return errors.New("trailing JSON data")}
	return nil
}
func statusMAC(key []byte, method,path,requestID,expires string,body []byte) string {
	sum:=sha256.Sum256(body)
	canonical:=strings.ToUpper(method)+"\n"+path+"\n"+requestID+"\n"+expires+"\n"+hex.EncodeToString(sum[:])
	mac:=hmac.New(sha256.New,key); _,_=mac.Write([]byte(canonical))
	return hex.EncodeToString(mac.Sum(nil))
}
func sign(key []byte, method,path,requestID,expires string,body []byte)(string,error){
	if len(key)!=32 || method!="POST" || (path!="/x" && path!="/x/stop") || len(body)>4096 {return "",errors.New("invalid key, command target, or body size")}
	if len(requestID)<16 || len(requestID)>64 || strings.Trim(requestID,"abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_-")!="" {return "",errors.New("invalid request ID")}
	if expires=="" || len(expires)>12 {return "",errors.New("invalid expiry")}
	for _,c:=range expires {if c<'0'||c>'9'{return "",errors.New("invalid expiry")}}
	unix,err:=strconv.ParseInt(expires,10,64); if err!=nil{return "",errors.New("invalid expiry")}
	now:=time.Now().Unix()
	if strconv.FormatInt(unix,10)!=expires { return "",errors.New("non-canonical expiry") }; if unix < now-30 || unix > now+120 { return "",errors.New("expiry outside allowed time window") }
	sum:=sha256.Sum256(body)
	canonical:=method+"\n"+path+"\n"+requestID+"\n"+expires+"\n"+hex.EncodeToString(sum[:])
	mac:=hmac.New(sha256.New,key); _,_=mac.Write([]byte(canonical))
	return hex.EncodeToString(mac.Sum(nil)),nil
}
func fetchSessionEnvelope(client *http.Client, owner, repository, sid string) ([]byte, error) {
	validRepoPart := func(s string) bool { return len(s) > 0 && len(s) <= 100 && regexp.MustCompile(`^[A-Za-z0-9_.-]+$`).MatchString(s) && s != "." && s != ".." }
	if client == nil || !validRepoPart(owner) || !validRepoPart(repository) || !regexp.MustCompile(`^[A-Za-z0-9_-]{6,64}$`).MatchString(sid) {
		return nil, errors.New("invalid GitHub API client, repository, or session ID")
	}
	endpoint := "https://api.github.com/repos/" + owner + "/" + repository + "/contents/sessions/" + url.PathEscape(sid) + ".json"
	req, err := http.NewRequest(http.MethodGet, endpoint, nil)
	if err != nil { return nil, err }
	req.Header.Set("Accept", "application/vnd.github+json")
	req.Header.Set("X-GitHub-Api-Version", "2022-11-28")
	req.Header.Set("User-Agent", "zirgozar-openwrt-session-client")
	resp, err := client.Do(req)
	if err != nil { return nil, err }
	defer resp.Body.Close()
	raw, err := io.ReadAll(io.LimitReader(resp.Body, 512*1024+1))
	if err != nil { return nil, err }
	if len(raw) > 512*1024 { return nil, errors.New("GitHub API response exceeds 512 KiB limit") }
	if resp.StatusCode != http.StatusOK { return nil, fmt.Errorf("GitHub contents API returned HTTP %d", resp.StatusCode) }
	var result struct { Content string `json:"content"`; Encoding string `json:"encoding"`; Type string `json:"type"` }
	if err := checkJSON(raw); err != nil { return nil, err }; d := json.NewDecoder(bytes.NewReader(raw))
	if err := d.Decode(&result); err != nil { return nil, err }
	if err := d.Decode(new(any)); err != io.EOF { return nil, errors.New("trailing GitHub API JSON") }
	if result.Type != "file" || result.Encoding != "base64" || result.Content == "" { return nil, errors.New("GitHub API response is not a base64 file") }
	decoded, err := base64.StdEncoding.DecodeString(strings.Join(strings.Fields(result.Content), ""))
	if err != nil || len(decoded) == 0 || len(decoded) > 256*1024 { return nil, errors.New("invalid or oversized session envelope content") }
	return decoded, nil
}

func sendSignedRequest(client *http.Client, endpoint, path, requestID, expires string, key, body []byte) ([]byte, int, error) {
	if client == nil { return nil, 0, errors.New("HTTP client is required") }
	u, err := url.Parse(endpoint)
	if err != nil || u.Scheme != "https" || u.Host == "" || u.User != nil || u.RawQuery != "" || u.Fragment != "" || (u.Path != "" && u.Path != "/") {
		return nil, 0, errors.New("endpoint must be an HTTPS origin without credentials, path, query, or fragment")
	}
	if path != "/x" && path != "/x/stop" { return nil, 0, errors.New("unsupported command path") }
	mac, err := sign(key, "POST", path, requestID, expires, body)
	if err != nil { return nil, 0, err }
	u.Path = path
	req, err := http.NewRequest(http.MethodPost, u.String(), bytes.NewReader(body))
	if err != nil { return nil, 0, err }
	req.Header.Set("Content-Type", "application/json")
	req.Header.Set("X-GT-Request-ID", requestID)
	req.Header.Set("X-GT-Expires", expires)
	req.Header.Set("X-GT-Auth", mac)
	resp, err := client.Do(req)
	if err != nil { return nil, 0, err }
	defer resp.Body.Close()
	response, err := io.ReadAll(io.LimitReader(resp.Body, 64*1024+1))
	if err != nil { return nil, resp.StatusCode, err }
	if len(response) > 64*1024 { return nil, resp.StatusCode, errors.New("response exceeds 64 KiB limit") }
	if resp.StatusCode < 200 || resp.StatusCode >= 300 { return response, resp.StatusCode, fmt.Errorf("command endpoint returned HTTP %d", resp.StatusCode) }
	return response, resp.StatusCode, nil
}

func fail(format string,args ...any){fmt.Fprintf(os.Stderr,format+"\n",args...);os.Exit(2)}
func main(){
	if len(os.Args)<2 {fail("usage: zgz-gt keygen | fetch | open | sign | request")}
	switch os.Args[1] {
	case "keygen":
		f:=flag.NewFlagSet("keygen",flag.ExitOnError); privOut:=f.String("private-out","","private key output file (created mode 0600)"); pubOut:=f.String("public-out","","public key output file"); _=f.Parse(os.Args[2:])
		if *privOut=="" || *pubOut=="" {fail("keygen requires --private-out and --public-out")}
		k,err:=ecdh.X25519().GenerateKey(rand.Reader);if err!=nil{fail("keygen: %v",err)}
		if err=writeNewFile(*privOut,[]byte(base64.RawURLEncoding.EncodeToString(k.Bytes())+"\n"),0600);err!=nil{fail("write private key: %v",err)}
		if err=writeNewFile(*pubOut,[]byte(base64.RawURLEncoding.EncodeToString(k.PublicKey().Bytes())+"\n"),0644);err!=nil{_ = os.Remove(*privOut);fail("write public key: %v",err)}
		fmt.Println("X25519 keypair created; private key file mode 0600")
	case "open":
		f:=flag.NewFlagSet("open",flag.ExitOnError); privFile:=f.String("private-key-file","","private key file"); publisherFile:=f.String("signing-public-key-file","","pinned Ed25519 publisher public key file"); sid:=f.String("session-id","","session ID"); file:=f.String("envelope","","envelope JSON file"); keyOut:=f.String("key-out","","status key output file (created mode 0600)"); _=f.Parse(os.Args[2:])
		if *privFile=="" || *keyOut=="" || *publisherFile=="" {fail("open requires --private-key-file, --signing-public-key-file and --key-out")}
		privText,err:=readSecret(*privFile);if err!=nil{fail("read private key: %v",err)}
		priv,err:=b64(strings.TrimSpace(string(privText)));if err!=nil||len(priv)!=32{fail("invalid private key")}
		pubText,err:=readPinnedPublicKey(*publisherFile);if err!=nil{fail("read publisher public key: %v",err)}
		publisherPub,err:=b64(strings.TrimSpace(string(pubText)));if err!=nil || len(publisherPub)!=ed25519.PublicKeySize {fail("invalid pinned Ed25519 publisher public key")}
		raw,err:=os.ReadFile(*file);if err!=nil{fail("read envelope: %v",err)}
		plain,err:=openEnvelope(priv,*sid,raw,publisherPub);if err!=nil{fail("open envelope: %v",err)}
		s, err := decodeSession(plain); if err != nil { fail("decode session: %v", err) }
		key,err:=b64(s.StatusCommandKey);if err!=nil||len(key)!=32{fail("session has no valid statusCommandKey")}
		if err=validateSessionExpiry(s.EndsAt,time.Now());err!=nil{fail("session expiry: %v",err)}
		if err=writeNewFile(*keyOut,[]byte(s.StatusCommandKey+"\n"),0600);err!=nil{fail("write status key: %v",err)}
		if err=writeNewFile(*keyOut+".expires",[]byte(strconv.FormatInt(s.EndsAt,10)+"\n"),0600);err!=nil{_ = os.Remove(*keyOut);fail("write session expiry: %v",err)}
		fmt.Println("Publisher signature verified; session envelope decrypted; status key and expiry stored mode 0600")
	case "validate":
		f:=flag.NewFlagSet("validate",flag.ExitOnError); keyFile:=f.String("key-file","","status key file"); _=f.Parse(os.Args[2:])
		if *keyFile=="" {fail("validate requires --key-file")}
		if _,err:=readSecret(*keyFile);err!=nil{fail("read status key: %v",err)}
		expiryText,err:=readSecret(*keyFile+".expires");if err!=nil{fail("read session expiry: %v",err)}
		endsAt,err:=strconv.ParseInt(strings.TrimSpace(string(expiryText)),10,64);if err!=nil{fail("invalid stored session expiry")}
		if err=validateSessionExpiry(endsAt,time.Now());err!=nil{fail("session expired: %v",err)}
		fmt.Println("session-valid")
	case "fetch":
		f:=flag.NewFlagSet("fetch",flag.ExitOnError)
		owner:=f.String("owner","","GitHub repository owner")
		repository:=f.String("repo","","GitHub repository name")
		sid:=f.String("session-id","","session identifier")
		_=f.Parse(os.Args[2:])
		if *owner=="" || *repository=="" || *sid=="" { fail("fetch requires --owner, --repo and --session-id") }
		client:=&http.Client{Timeout:15*time.Second, CheckRedirect:func(_ *http.Request,_ []*http.Request) error { return http.ErrUseLastResponse }}
		envelope,err:=fetchSessionEnvelope(client,*owner,*repository,*sid)
		if err!=nil { fail("fetch session envelope: %v",err) }
		if _,err=os.Stdout.Write(envelope); err!=nil { fail("write fetched envelope: %v",err) }
	case "request":
		f:=flag.NewFlagSet("request",flag.ExitOnError)
		keyFile:=f.String("key-file","","status key file")
		endpoint:=f.String("endpoint","","HTTPS origin of the independently operated command service")
		path:=f.String("path","/x","command path: /x or /x/stop")
		rid:=f.String("request-id","","unique request ID")
		expiry:=f.String("expires","","Unix seconds")
		bodyFile:=f.String("body-file","","exact raw JSON request body")
		_=f.Parse(os.Args[2:])
		if *keyFile=="" || *endpoint=="" || *bodyFile=="" { fail("request requires --key-file, --endpoint and --body-file") }
		keyText,err:=readSecret(*keyFile); if err!=nil { fail("read status key: %v",err) }
		key,err:=b64(strings.TrimSpace(string(keyText))); if err!=nil || len(key)!=32 { fail("invalid status key") }
		expiryText,err:=readSecret(*keyFile+".expires"); if err!=nil { fail("read session expiry: %v",err) }
		endsAt,err:=strconv.ParseInt(strings.TrimSpace(string(expiryText)),10,64); if err!=nil { fail("invalid stored session expiry") }
		if err=validateSessionExpiry(endsAt,time.Now()); err!=nil { fail("session expired: %v",err) }
		body,err:=os.ReadFile(*bodyFile); if err!=nil { fail("read body: %v",err) }
		client:=&http.Client{Timeout:10*time.Second, CheckRedirect:func(_ *http.Request,_ []*http.Request) error { return http.ErrUseLastResponse }}
		response,status,err:=sendSignedRequest(client,*endpoint,*path,*rid,*expiry,key,body)
		if err!=nil { if len(response)>0 { fmt.Fprintln(os.Stderr,string(response)) }; fail("HTTPS command request: %v",err) }
		fmt.Printf("HTTP %d\\n%s",status,response)
	case "sign":
		f:=flag.NewFlagSet("sign",flag.ExitOnError); keyFile:=f.String("key-file","","status key file"); method:=f.String("method","POST","HTTP method"); path:=f.String("path","/x","exact request path"); rid:=f.String("request-id","","unique request ID"); expiry:=f.String("expires","","Unix seconds"); bodyFile:=f.String("body-file","","exact raw request body file"); _=f.Parse(os.Args[2:])
		if *keyFile=="" {fail("sign requires --key-file")}; keyText,err:=readSecret(*keyFile);if err!=nil{fail("read status key: %v",err)}; key,err:=b64(strings.TrimSpace(string(keyText)));if err!=nil{fail("invalid status key")}
		expiryText,err:=readSecret(*keyFile+".expires");if err!=nil{fail("read session expiry: %v",err)}
		endsAt,err:=strconv.ParseInt(strings.TrimSpace(string(expiryText)),10,64);if err!=nil{fail("invalid stored session expiry")}
		if err=validateSessionExpiry(endsAt,time.Now());err!=nil{fail("session expired: %v",err)}
		body,err:=os.ReadFile(*bodyFile);if err!=nil{fail("read body: %v",err)};if len(body)>4096{fail("body too large")}
		mac,err:=sign(key,*method,*path,*rid,*expiry,body);if err!=nil{fail("sign: %v",err)}
		fmt.Println(mac)
	default:fail("unknown command")
	}
}
