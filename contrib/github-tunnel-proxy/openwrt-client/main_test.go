package main

import (
	"encoding/hex"
	"testing"\n "strconv"\n "time"
)

func TestStatusCommandVector(t *testing.T) {
	key:=make([]byte,32); for i:=range key {key[i]=byte(i)}
	body:=[]byte(`{"cc":"DE","provider":"psiphon","requestId":"req-0001-12345678","expiresAt":1797148800}`)
	got:=statusMAC(key,"POST","/x","req-0001-12345678","1797148800",body)
	const want="96c8eeb0086d146ad741d58cf7c8034a5761b1fa9012c8642a56cb8c445577c0"
	if got!=want {t.Fatalf("HMAC mismatch: got %s want %s",got,want)}
	if _,err:=sign(key,"POST","/x","req-0001-12345678",strconv.FormatInt(time.Now().Unix()+60,10),body);err!=nil {t.Fatal(err)}
	if _,err:=sign(key,"GET","/x","req-0001-12345678",strconv.FormatInt(time.Now().Unix()+60,10),body);err==nil {t.Fatal("GET must be rejected")}
}
func TestDuplicateJSONKeys(t *testing.T){
	if err:=checkJSON([]byte(`{"x":1,"x":2}`));err==nil{t.Fatal("duplicate key accepted")}
	if err:=checkJSON([]byte(`{"outer":{"x":1,"x":2}}`));err==nil{t.Fatal("nested duplicate key accepted")}
	if err:=checkJSON([]byte(`{"x":1}`));err!=nil{t.Fatal(err)}
	_ = hex.EncodeToString
}
