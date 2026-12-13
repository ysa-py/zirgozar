package main

import (
	"encoding/hex"
	"testing"
)

func TestStatusCommandVector(t *testing.T) {
	key:=make([]byte,32); for i:=range key {key[i]=byte(i)}
	body:=[]byte(`{"cc":"DE","provider":"psiphon","requestId":"req-0001","expiresAt":1797148800}`)
	got,err:=sign(key,"POST","/x","req-0001","1797148800",body)
	if err!=nil {t.Fatal(err)}
	const want="5a670ba0f417c24f3616230c45a73d54ed497eb9b0ab13b482f3ca3fd91c9359"
	if got!=want {t.Fatalf("HMAC mismatch: got %s want %s",got,want)}
	_,err=sign(key,"POST","/x/stop","req-0001","1797148800",body)
	if err!=nil {t.Fatal(err)}
	if _,err=sign(key,"GET","/x","req-0001","1797148800",body);err==nil {t.Fatal("GET must be rejected")}
}
func TestDuplicateJSONKeys(t *testing.T){
	if err:=checkJSON([]byte(`{"x":1,"x":2}`));err==nil{t.Fatal("duplicate key accepted")}
	if err:=checkJSON([]byte(`{"outer":{"x":1,"x":2}}`));err==nil{t.Fatal("nested duplicate key accepted")}
	if err:=checkJSON([]byte(`{"x":1}`));err!=nil{t.Fatal(err)}
	_ = hex.EncodeToString
}
